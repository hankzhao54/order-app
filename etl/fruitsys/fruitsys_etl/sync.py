"""Daily incremental, backfill, watermark-bootstrap, and retry-unclosed orchestrator for FruitSys ETL.

Aligned 100% with real deployed `012_sync_ops_and_analytics.sql` and live-verified FruitSys wire protocols.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass, field, replace
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Any

from fruitsys_etl.alerts import AlertDispatcher
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.db import (
    SCD2Stats,
    StoredStockDocMeta,
    StoreProtocol,
)
from fruitsys_etl.dq import (
    DQIssue,
    check_consumption_variance,
    check_daily_stock_snapshot,
    check_receipt_total_deviation,
    check_stock_doc_line,
    format_dq_flag,
)
from fruitsys_etl.endpoints import EndpointRegistry, EndpointSpec
from fruitsys_etl.exceptions import AuthRetryExhaustedError, ParseError
from fruitsys_etl.parsers import (
    BUDAPEST_TZ,
    DailyStockSnapshotRecord,
    RecipeLineRecord,
    StockDocHeaderRecord,
    StockDocLineRecord,
    WorkdayRecord,
    extract_kendo_datasource_data,
    extract_keszlet_griddata,
    parse_daily_stock_snapshot,
    parse_hu_decimal,
    parse_int,
    parse_receipt,
    parse_recipe_line,
    parse_stock_doc_header,
    parse_stock_doc_line,
    parse_workday,
    terminal_prefix_of,
    unwrap_kendo_rows,
)

logger = logging.getLogger(__name__)

SOURCE_NAME = "fruitsys"


def iter_year_months(start_date: date, end_date: date) -> list[tuple[int, int]]:
    """Return every `(year, month)` from `start_date` through `end_date` inclusive."""
    if end_date < start_date:
        return [(start_date.year, start_date.month)]
    months: list[tuple[int, int]] = []
    y, m = start_date.year, start_date.month
    while (y, m) <= (end_date.year, end_date.month):
        months.append((y, m))
        if m == 12:
            y += 1
            m = 1
        else:
            m += 1
    return months


@dataclass(frozen=True, slots=True)
class SyncOptions:
    run_date: date
    backfill_from: date | None = None
    backfill_to: date | None = None
    refresh_snapshot_dates: tuple[date, ...] = ()
    retry_unclosed: bool = False
    dry_run: bool = False
    only_stages: frozenset[str] | None = None
    refresh_analytics: bool = False

    @property
    def is_historical_snapshot_refresh_only(self) -> bool:
        return bool(self.refresh_snapshot_dates) and all(
            d < self.run_date for d in self.refresh_snapshot_dates
        )

    @property
    def run_kind(self) -> str:
        if self.retry_unclosed:
            return "retry_unclosed"
        if self.refresh_snapshot_dates:
            return "snapshot_refresh"
        if self.backfill_from is not None:
            return "backfill"
        return "incremental"

    @property
    def job_type(self) -> str:
        if self.dry_run:
            return "dry_run"
        if self.retry_unclosed:
            return "retry_unclosed"
        if self.refresh_snapshot_dates:
            return "snapshot_refresh"
        if self.backfill_from is not None:
            return "backfill"
        return "daily_incremental"

    def stage_enabled(self, stage: str) -> bool:
        if self.only_stages is None:
            return True
        return stage in self.only_stages


@dataclass(slots=True)
class SyncRunSummary:
    run_id: int | None = None
    status: str = "succeeded"
    rows_fetched: int = 0
    rows_upserted: int = 0
    rows_skipped: int = 0
    rows_failed: int = 0
    stock_docs_delta_ids: list[int] = field(default_factory=list)
    dq_issues: list[DQIssue] = field(default_factory=list)
    unclosed_workdays: list[WorkdayRecord] = field(default_factory=list)
    steps_completed: list[str] = field(default_factory=list)
    error_summary: str | None = None


def detect_changed_stock_docs(
    incoming_headers: list[StockDocHeaderRecord],
    existing_map: dict[int, StoredStockDocMeta],
) -> tuple[list[StockDocHeaderRecord], int]:
    """Identify new or modified stock doc headers (including 110-day backdated changes)."""
    changed: list[StockDocHeaderRecord] = []
    skipped = 0

    for header in incoming_headers:
        existing = existing_map.get(header.fs_doc_id)
        if existing is None:
            changed.append(header)
            continue

        hash_differs = (
            existing.payload_hash is not None
            and existing.payload_hash != header.payload_hash
        )
        is_modified = (
            hash_differs
            or not existing.has_lines
            or existing.closed != header.closed
            or existing.doc_date != header.doc_date
            or existing.net_total != header.net_total
            or existing.gross_total != header.gross_total
            or (existing.doc_type is not None and existing.doc_type != header.doc_type)
            or (existing.invoice_no is not None and existing.invoice_no != header.invoice_no)
        )
        if is_modified:
            changed.append(header)
        else:
            skipped += 1

    return changed, skipped


class FruitSysSyncRunner:
    """Orchestrates FruitSys daily incremental, backfill, and unclosed-workday retry runs."""

    def __init__(
        self,
        *,
        settings: Settings,
        client: FruitSysClient,
        store: StoreProtocol | None,
        registry: EndpointRegistry | None = None,
        alerts: AlertDispatcher | None = None,
    ) -> None:
        self.settings = settings
        self.client = client
        self.store = store
        self.registry = registry or EndpointRegistry()
        if registry is None:
            self.registry.apply_overrides(
                override_json=settings.endpoints_override_json,
                override_file=settings.endpoints_override_file,
            )
        self.alerts = alerts or AlertDispatcher(
            webhook_url=settings.alert_webhook_url,
            slack_webhook_url=settings.alert_slack_webhook_url,
            telegram_bot_token=settings.telegram_bot_token,
            telegram_chat_id=settings.telegram_chat_id,
        )

    def run(self, options: SyncOptions | None = None) -> SyncRunSummary:
        if options is None:
            today = datetime.now(self.settings.tzinfo).date()
            options = SyncOptions(run_date=today)

        summary = SyncRunSummary()
        run_id: int | None = None
        if not options.dry_run and self.store is not None:
            run_id = self.store.start_sync_run(
                kind=options.run_kind,
                note=f"job={options.job_type} run_date={options.run_date.isoformat()}",
                detail={
                    "job_type": options.job_type,
                    "run_date": options.run_date.isoformat(),
                    "backfill_from": options.backfill_from.isoformat() if options.backfill_from else None,
                    "backfill_to": options.backfill_to.isoformat() if options.backfill_to else None,
                    "refresh_snapshot_dates": [d.isoformat() for d in options.refresh_snapshot_dates],
                },
            )
            summary.run_id = run_id

        try:
            if options.retry_unclosed:
                self._sync_workday_slices(run_id, options, summary)
            else:
                if (
                    not options.dry_run
                    and self.store is not None
                    and (options.stage_enabled("snapshots") or options.stage_enabled("stock_docs"))
                    and not options.is_historical_snapshot_refresh_only
                ):
                    self.store.clear_etl_dq_flags()
                if options.stage_enabled("master"):
                    self._sync_master_endpoints(run_id, options, summary)
                if options.stage_enabled("recipes"):
                    self._sync_recipes(run_id, options, summary)
                if options.stage_enabled("snapshots"):
                    self._sync_snapshots(run_id, options, summary)
                if options.stage_enabled("stock_docs"):
                    self._sync_stock_docs(run_id, options, summary)
                if options.stage_enabled("slices"):
                    self._sync_workday_slices(run_id, options, summary)

            if not options.dry_run and self.store is not None:
                refresh_sql = self.settings.analytics_refresh_sql
                if options.refresh_analytics and not refresh_sql:
                    refresh_sql = "SELECT analytics.refresh_all();"
                if refresh_sql:
                    self.store.run_analytics_refresh(refresh_sql)

            if options.dry_run:
                summary.status = "dry_run"
            elif summary.rows_failed > 0:
                summary.status = "partial"
            else:
                summary.status = "succeeded"

            if run_id is not None and self.store is not None:
                note = (
                    f"job={options.job_type} fetched={summary.rows_fetched} "
                    f"upserted={summary.rows_upserted} skipped={summary.rows_skipped} "
                    f"failed={summary.rows_failed}"
                )
                self.store.finish_sync_run(
                    run_id,
                    status="succeeded",
                    rows_in=summary.rows_fetched,
                    rows_out=summary.rows_upserted,
                    note=note,
                    detail={
                        "job_type": options.job_type,
                        "rows_fetched": summary.rows_fetched,
                        "rows_upserted": summary.rows_upserted,
                        "rows_skipped": summary.rows_skipped,
                        "rows_failed": summary.rows_failed,
                        "steps_completed": summary.steps_completed,
                    },
                )
            return summary

        except AuthRetryExhaustedError as exc:
            summary.status = "failed"
            summary.error_summary = str(exc)
            if run_id is not None and self.store is not None:
                self.store.finish_sync_run(
                    run_id,
                    status="failed",
                    rows_in=summary.rows_fetched,
                    rows_out=summary.rows_upserted,
                    note=str(exc),
                )
            raise
        except Exception as exc:
            summary.status = "failed"
            summary.error_summary = str(exc)
            if run_id is not None and self.store is not None:
                self.store.finish_sync_run(
                    run_id,
                    status="failed",
                    rows_in=summary.rows_fetched,
                    rows_out=summary.rows_upserted,
                    note=str(exc),
                )
            self.alerts.emit_job_failure(
                message=f"FruitSys ETL run failed: {exc}",
                run_id=run_id,
                details={"job_type": options.job_type, "run_date": options.run_date.isoformat()},
            )
            raise

    def _start_step(self, run_id: int | None, step_name: str) -> int | None:
        if run_id is None or self.store is None:
            return None
        return self.store.start_sync_step(run_id=run_id, step=step_name)

    def _finish_step(
        self,
        step_id: int | None,
        *,
        status: str,
        rows_read: int,
        rows_written: int,
        detail: str | None = None,
    ) -> None:
        if step_id is None or self.store is None:
            return
        note = f"read={rows_read} written={rows_written}" + (f" {detail}" if detail else "")
        self.store.finish_sync_step(step_id, status=status, rows=rows_written, note=note)

    def _record_dead_letter(
        self,
        *,
        run_id: int | None,
        entity: str,
        source_pk: str | None,
        message: str,
        payload: Any,
    ) -> None:
        if self.store is None:
            return
        self.store.record_sync_error(
            run_id=run_id,
            source=SOURCE_NAME,
            entity=entity,
            ref=source_pk,
            message=message,
            payload=payload,
        )

    def _emit_dq_issues(
        self,
        issues: list[DQIssue],
        summary: SyncRunSummary,
        *,
        run_date: date | None = None,
        restaurant_id: int | None = None,
        persist_dq_flags: bool = True,
        emit_alerts: bool = True,
    ) -> None:
        for issue in issues:
            summary.dq_issues.append(issue)
            if persist_dq_flags and self.store is not None:
                self.store.record_dq_flag(
                    severity=issue.severity if issue.severity in {"P0", "P1", "P2"} else "P2",
                    kind=issue.code,
                    entity_type=issue.entity_name,
                    entity_ref=issue.external_id,
                    warehouse_id=issue.fs_warehouse_id,
                    restaurant_id=restaurant_id,
                    business_date=run_date,
                    label=issue.message[:200],
                    detail=issue.details,
                )
            if emit_alerts and issue.severity == "P0":
                self.alerts.emit_dq_p0_anomaly(
                    code=issue.code,
                    entity_name=issue.entity_name,
                    external_id=issue.external_id,
                    message=issue.message,
                    details=issue.details,
                )

    def _fetch_rows_for_spec(
        self, spec: EndpointSpec, *, params: dict[str, Any] | None = None
    ) -> list[dict[str, Any]]:
        """Fetch rows from either JSON Kendo endpoints or HTML pages embedding Kendo `dataSource.data`."""
        assert spec.path is not None
        if spec.response_format == "html_kendo_datasource":
            body = self.client.get_html(spec.path, params=params or None)
            return extract_kendo_datasource_data(body)
        return unwrap_kendo_rows(self.client.get_json(spec.path, params=params or None))

    # ------------------------------------------------------------------
    # 1. Master Endpoints (14 verified -> fruitsys_raw.pages + 14 fruitsys.* tables)
    # ------------------------------------------------------------------
    def _sync_master_endpoints(
        self,
        run_id: int | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        run_ts = datetime(
            options.run_date.year, options.run_date.month, options.run_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
        )
        for spec in self.registry.by_category("master"):
            if not spec.is_configured or not spec.path:
                continue
            scopes: list[tuple[str, dict[str, Any], int | None]] = []
            if spec.per_restaurant:
                for rid in self.settings.restaurant_ids:
                    params = dict(spec.default_params)
                    params["etterem"] = rid
                    scopes.append((f"etterem={rid}", params, rid))
            else:
                scopes.append(("global", dict(spec.default_params), None))

            for scope_key, params, rid in scopes:
                step_id = self._start_step(run_id, f"master:{spec.name}:{scope_key}")
                fetched = upserted = skipped = failed = 0
                try:
                    rows = self._fetch_rows_for_spec(spec, params=params or None)
                    fetched = len(rows)

                    if not options.dry_run and self.store is not None and run_id is not None:
                        page_changed = self.store.upsert_raw_page(
                            source=spec.name,
                            params=params,
                            rows=rows,
                        )
                        valid_rows: list[dict[str, Any]] = []
                        for idx, row in enumerate(rows):
                            if not isinstance(row, dict):
                                failed += 1
                                self._record_dead_letter(
                                    run_id=run_id,
                                    entity=spec.name,
                                    source_pk=f"{scope_key}:{idx}",
                                    message="Master row is not a dict",
                                    payload=row,
                                )
                                continue
                            valid_rows.append(row)
                        stats = self.store.upsert_master_rows(
                            endpoint_name=spec.name,
                            scope_key=scope_key,
                            rows=valid_rows,
                            fs_restaurant_id=rid,
                            changed_raw_page=page_changed,
                        )
                        upserted = stats.upserted
                        skipped = stats.skipped
                        self.store.upsert_watermark(
                            source=SOURCE_NAME,
                            entity=f"{spec.name}:{scope_key}",
                            watermark=run_ts,
                            last_id=fetched,
                        )

                    summary.rows_fetched += fetched
                    summary.rows_upserted += upserted
                    summary.rows_skipped += skipped
                    summary.rows_failed += failed
                    summary.steps_completed.append(f"{spec.name}:{scope_key}")
                    self._finish_step(
                        step_id,
                        status="succeeded",
                        rows_read=fetched,
                        rows_written=upserted,
                        detail=f"skipped={skipped} failed={failed}",
                    )
                except AuthRetryExhaustedError:
                    self._finish_step(
                        step_id,
                        status="failed",
                        rows_read=fetched,
                        rows_written=upserted,
                        detail="AuthRetryExhaustedError",
                    )
                    raise
                except Exception as exc:
                    failed += 1
                    summary.rows_failed += 1
                    self._finish_step(
                        step_id,
                        status="failed",
                        rows_read=fetched,
                        rows_written=upserted,
                        detail=str(exc),
                    )
                    self._record_dead_letter(
                        run_id=run_id,
                        entity=spec.name,
                        source_pk=scope_key,
                        message=f"{type(exc).__name__}: {exc}",
                        payload=None,
                    )

    # ------------------------------------------------------------------
    # 2. Recipes (1-based positive pagination pageIndex=1..N, size=5000!)
    # ------------------------------------------------------------------
    def _sync_recipes(
        self,
        run_id: int | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        spec = self.registry.get("recepturatetelek_query")
        if not spec.is_configured or not spec.path:
            return

        run_ts = datetime(
            options.run_date.year, options.run_date.month, options.run_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
        )
        page_size = max(1, int(spec.default_params.get("size", 5000)))

        for rid in self.settings.restaurant_ids:
            scope_key = f"etterem={rid}"
            step_id = self._start_step(run_id, f"recipes:{scope_key}")
            fetched = upserted = skipped = failed = 0
            try:
                rows: list[dict[str, Any]] = []
                page_idx = 1
                while page_idx <= 50:
                    params = dict(spec.default_params)
                    params.update({"etterem": rid, "pageIndex": page_idx, "size": page_size})
                    payload = self.client.get_json(spec.path, params=params)
                    batch = unwrap_kendo_rows(payload)
                    rows.extend(batch)
                    total = parse_int(payload.get("total")) if isinstance(payload, dict) else None
                    if not batch or len(batch) < page_size:
                        break
                    if total is not None and len(rows) >= total:
                        break
                    page_idx += 1

                fetched = len(rows)

                valid_records: list[RecipeLineRecord] = []
                for idx, row in enumerate(rows):
                    try:
                        valid_records.append(parse_recipe_line(row, fs_restaurant_id=rid))
                    except ParseError as exc:
                        failed += 1
                        ext_id = str(row.get("termekid") or row.get("id") or f"idx:{idx}")
                        self._record_dead_letter(
                            run_id=run_id,
                            entity="recipes",
                            source_pk=f"{rid}:{ext_id}",
                            message=f"RECIPE_PARSE_ERROR: {exc}",
                            payload=row,
                        )

                if not options.dry_run and self.store is not None and run_id is not None:
                    self.store.upsert_raw_page(
                        source=spec.name,
                        params={"etterem": rid},
                        rows=rows,
                    )
                    scd2_stats: SCD2Stats = self.store.apply_recipe_scd2(
                        fs_restaurant_id=rid,
                        run_date=options.run_date,
                        incoming=valid_records,
                    )
                    upserted = scd2_stats.inserted + scd2_stats.closed + scd2_stats.updated_same_day
                    skipped = scd2_stats.skipped
                    self.store.upsert_watermark(
                        source=SOURCE_NAME,
                        entity=f"recipes:{scope_key}",
                        watermark=run_ts,
                        last_id=len(valid_records),
                    )

                summary.rows_fetched += fetched
                summary.rows_upserted += upserted
                summary.rows_skipped += skipped
                summary.rows_failed += failed
                summary.steps_completed.append(f"{spec.name}:{scope_key}")
                self._finish_step(
                    step_id,
                    status="succeeded",
                    rows_read=fetched,
                    rows_written=upserted,
                    detail=f"skipped={skipped} failed={failed}",
                )
            except AuthRetryExhaustedError:
                self._finish_step(
                    step_id,
                    status="failed",
                    rows_read=fetched,
                    rows_written=upserted,
                    detail="AuthRetryExhaustedError",
                )
                raise
            except Exception as exc:
                failed += 1
                summary.rows_failed += 1
                self._finish_step(
                    step_id,
                    status="failed",
                    rows_read=fetched,
                    rows_written=upserted,
                    detail=str(exc),
                )
                self._record_dead_letter(
                    run_id=run_id,
                    entity="recipes",
                    source_pk=scope_key,
                    message=f"{type(exc).__name__}: {exc}",
                    payload=None,
                )

    # ------------------------------------------------------------------
    # 3. Daily Snapshots (beszerzesiarlista, kalkulacios [non-fatal], keszlet.php POST)
    # ------------------------------------------------------------------
    def _sync_snapshots(
        self,
        run_id: int | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        run_ts = datetime(
            options.run_date.year, options.run_date.month, options.run_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
        )

        # 3a. Purchase prices -> fruitsys.purchase_prices (HTML Kendo dataSource.data)
        # Skipped on purely historical --refresh-snapshot-date runs.
        pp_spec = self.registry.get("beszerzesiarlista")
        if pp_spec.is_configured and pp_spec.path and not options.is_historical_snapshot_refresh_only:
            step_id = self._start_step(run_id, f"snapshot:beszerzesiarlista:{options.run_date.isoformat()}")
            fetched = upserted = skipped = 0
            try:
                rows = self._fetch_rows_for_spec(pp_spec)
                fetched = len(rows)
                if not options.dry_run and self.store is not None and run_id is not None:
                    changed = self.store.upsert_raw_page(
                        source="beszerzesiarlista",
                        params={"date": options.run_date.isoformat()},
                        rows=rows,
                    )
                    stats = self.store.upsert_purchase_prices(rows, changed_raw_page=changed)
                    upserted, skipped = stats.upserted, stats.skipped
                    self.store.upsert_watermark(
                        source=SOURCE_NAME,
                        entity="beszerzesiarlista",
                        watermark=run_ts,
                        last_id=fetched,
                    )
                summary.rows_fetched += fetched
                summary.rows_upserted += upserted
                summary.rows_skipped += skipped
                summary.steps_completed.append(pp_spec.name)
                self._finish_step(step_id, status="succeeded", rows_read=fetched, rows_written=upserted)
            except AuthRetryExhaustedError:
                self._finish_step(
                    step_id, status="failed", rows_read=fetched, rows_written=upserted, detail="AuthRetryExhaustedError"
                )
                raise
            except Exception as exc:
                summary.rows_failed += 1
                self._finish_step(
                    step_id, status="failed", rows_read=fetched, rows_written=upserted, detail=str(exc)
                )
                self._record_dead_letter(
                    run_id=run_id,
                    entity="beszerzesiarlista",
                    source_pk=options.run_date.isoformat(),
                    message=f"{type(exc).__name__}: {exc}",
                    payload=None,
                )

        # 3b. Cost calculation -> fruitsys.cost_calc (NON-FATAL: HTTP 500 logged without blocking run!)
        cc_spec = self.registry.get("kalkulacios_query")
        if cc_spec.is_configured and cc_spec.path and not options.is_historical_snapshot_refresh_only:
            tipus_values = cc_spec.extra_param_grid.get("tipus", ("1",))
            for rid in self.settings.restaurant_ids:
                for tipus in tipus_values:
                    scope_key = f"etterem={rid}:tipus={tipus}"
                    step_id = self._start_step(run_id, f"snapshot:kalkulacios:{scope_key}")
                    fetched = upserted = skipped = 0
                    try:
                        params = {"etterem": rid, "tipus": tipus}
                        rows = unwrap_kendo_rows(self.client.get_json(cc_spec.path, params=params))
                        fetched = len(rows)
                        if not options.dry_run and self.store is not None and run_id is not None:
                            changed = self.store.upsert_raw_page(
                                source="kalkulacios_query",
                                params=params,
                                rows=rows,
                            )
                            stats = self.store.upsert_cost_calc(
                                fs_restaurant_id=rid,
                                kind=int(tipus),
                                rows=rows,
                                changed_raw_page=changed,
                            )
                            upserted, skipped = stats.upserted, stats.skipped
                        summary.rows_fetched += fetched
                        summary.rows_upserted += upserted
                        summary.rows_skipped += skipped
                        summary.steps_completed.append(f"{cc_spec.name}:{scope_key}")
                        self._finish_step(
                            step_id, status="succeeded", rows_read=fetched, rows_written=upserted
                        )
                    except AuthRetryExhaustedError:
                        self._finish_step(
                            step_id, status="failed", rows_read=fetched, rows_written=upserted, detail="AuthRetryExhaustedError"
                        )
                        raise
                    except Exception as exc:
                        logger.warning(
                            "Non-fatal error fetching kalkulacios_query (%s): %s", scope_key, exc
                        )
                        if not cc_spec.non_fatal:
                            summary.rows_failed += 1
                        self._finish_step(
                            step_id,
                            status="warning" if cc_spec.non_fatal else "failed",
                            rows_read=fetched,
                            rows_written=upserted,
                            detail=f"non_fatal={cc_spec.non_fatal} {exc}",
                        )
                        self._record_dead_letter(
                            run_id=run_id,
                            entity="kalkulacios_query",
                            source_pk=scope_key,
                            message=f"{type(exc).__name__}: {exc}",
                            payload=None,
                        )

        # 3c. Daily stock snapshots via live-verified POST /raktar/keszlet.php per warehouse
        # Supports:
        #   - --refresh-snapshot-date YYYY-MM-DD (force re-fetch even if date already exists;
        #     preserves stock_levels and skips sync_ops.dq_flags for historical dates < run_date)
        #   - --backfill-from / --backfill-to (skips dates already present, always refreshes target_end)
        #   - Normal daily run (refreshes run_date, updates stock_levels & fresh fruitsys_etl dq_flags)
        kz_spec = self.registry.get("keszlet")
        if kz_spec.is_configured and kz_spec.path:
            existing_dates: set[date] = set()
            force_refresh_dates: set[date] = set()
            if options.refresh_snapshot_dates:
                snapshot_dates = sorted(set(options.refresh_snapshot_dates))
                force_refresh_dates = set(snapshot_dates)
                target_end = max(snapshot_dates)
            elif options.backfill_from is not None:
                target_end = options.backfill_to or options.run_date
                existing_dates = (
                    self.store.get_existing_snapshot_dates(
                        start_date=options.backfill_from,
                        end_date=target_end,
                    )
                    if self.store is not None
                    else set()
                )
                snapshot_dates = []
                cur_d = options.backfill_from
                while cur_d <= target_end:
                    if cur_d not in existing_dates or cur_d == target_end:
                        snapshot_dates.append(cur_d)
                    cur_d += timedelta(days=1)
            else:
                target_end = options.run_date
                snapshot_dates = [options.run_date]

            kiszt = str(kz_spec.default_params.get("kiszt", "0"))
            raktarankent = str(kz_spec.default_params.get("raktarankent", "1"))
            wh_ids = self.settings.snapshot_warehouse_ids

            for snap_date in snapshot_dates:
                scope_key = snap_date.isoformat()
                snap_ts = datetime(
                    snap_date.year, snap_date.month, snap_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
                )
                is_historical = snap_date < options.run_date
                is_latest_date = (not is_historical) and (snap_date == target_end)
                step_id = self._start_step(run_id, f"snapshots:{scope_key}")
                fetched = upserted = skipped = failed = 0
                try:
                    date_str = f"{scope_key} 23:59"
                    all_raw_rows: list[dict[str, Any]] = []
                    flagged_records: list[DailyStockSnapshotRecord] = []

                    if kz_spec.http_method.upper() == "POST" and wh_ids:
                        for wh_id in wh_ids:
                            html = self.client.post_form_html(
                                kz_spec.path,
                                data={
                                    "storage": str(wh_id),
                                    "date": date_str,
                                    "kiszt": kiszt,
                                    "raktarankent": raktarankent,
                                },
                            )
                            raw_rows = extract_keszlet_griddata(html)
                            fetched += len(raw_rows)
                            all_raw_rows.extend(raw_rows)
                            for idx, row in enumerate(raw_rows):
                                try:
                                    rec = parse_daily_stock_snapshot(
                                        row,
                                        snapshot_date=snap_date,
                                        snapshot_at=snap_ts,
                                        default_warehouse_id=wh_id,
                                    )
                                except ParseError as exc:
                                    failed += 1
                                    ext_id = str(row.get("alapanyag_id") or row.get("alapanyagid") or f"{wh_id}:{idx}")
                                    self._record_dead_letter(
                                        run_id=run_id,
                                        entity="snapshots",
                                        source_pk=ext_id,
                                        message=f"KESZLET_PARSE_ERROR: {exc}",
                                        payload=row,
                                    )
                                    continue
                                issues = check_daily_stock_snapshot(rec)
                                self._emit_dq_issues(
                                    issues,
                                    summary,
                                    run_date=snap_date,
                                    persist_dq_flags=not is_historical,
                                    emit_alerts=not is_historical,
                                )
                                dq_flag = format_dq_flag(issues)
                                if dq_flag:
                                    rec = replace(rec, dq_flag=dq_flag)
                                flagged_records.append(rec)
                    else:
                        html = self.client.get_html(kz_spec.path)
                        raw_rows = extract_keszlet_griddata(html)
                        fetched = len(raw_rows)
                        all_raw_rows = raw_rows
                        for idx, row in enumerate(raw_rows):
                            try:
                                rec = parse_daily_stock_snapshot(
                                    row,
                                    snapshot_date=snap_date,
                                    snapshot_at=snap_ts,
                                )
                            except ParseError as exc:
                                failed += 1
                                ext_id = str(row.get("alapanyag_id") or row.get("alapanyagid") or f"idx:{idx}")
                                self._record_dead_letter(
                                    run_id=run_id,
                                    entity="snapshots",
                                    source_pk=ext_id,
                                    message=f"KESZLET_PARSE_ERROR: {exc}",
                                    payload=row,
                                )
                                continue
                            issues = check_daily_stock_snapshot(rec)
                            self._emit_dq_issues(
                                issues,
                                summary,
                                run_date=snap_date,
                                persist_dq_flags=not is_historical,
                                emit_alerts=not is_historical,
                            )
                            dq_flag = format_dq_flag(issues)
                            if dq_flag:
                                rec = replace(rec, dq_flag=dq_flag)
                            flagged_records.append(rec)

                    if not options.dry_run and self.store is not None and run_id is not None:
                        page_changed = self.store.upsert_raw_page(
                            source="keszlet",
                            params={"at": date_str},
                            rows=all_raw_rows,
                        )
                        needs_snapshot_fill = (
                            snap_date in force_refresh_dates
                            or (options.backfill_from is not None and snap_date not in existing_dates)
                        )
                        if page_changed or needs_snapshot_fill:
                            stats = self.store.upsert_daily_stock_snapshots(
                                flagged_records,
                                update_stock_levels=is_latest_date,
                            )
                            upserted, skipped = stats.upserted, stats.skipped
                        else:
                            skipped = len(flagged_records)
                        if is_latest_date:
                            self.store.upsert_watermark(
                                source=SOURCE_NAME,
                                entity="stock_levels",
                                watermark=snap_ts,
                                last_id=len(flagged_records),
                            )

                    summary.rows_fetched += fetched
                    summary.rows_upserted += upserted
                    summary.rows_skipped += skipped
                    summary.rows_failed += failed
                    summary.steps_completed.append(f"{kz_spec.name}:{scope_key}")
                    self._finish_step(
                        step_id,
                        status="succeeded",
                        rows_read=fetched,
                        rows_written=upserted,
                        detail=f"skipped={skipped} failed={failed}",
                    )
                except AuthRetryExhaustedError:
                    self._finish_step(
                        step_id, status="failed", rows_read=fetched, rows_written=upserted, detail="AuthRetryExhaustedError"
                    )
                    raise
                except Exception as exc:
                    failed += 1
                    summary.rows_failed += 1
                    self._finish_step(
                        step_id, status="failed", rows_read=fetched, rows_written=upserted, detail=str(exc)
                    )
                    self._record_dead_letter(
                        run_id=run_id,
                        entity="snapshots",
                        source_pk=scope_key,
                        message=f"{type(exc).__name__}: {exc}",
                        payload=None,
                    )

    # ------------------------------------------------------------------
    # 4. Stock Docs with 1-based pagination & 110-day backdating delta detection
    # ------------------------------------------------------------------
    def _fetch_all_stock_doc_headers(
        self,
        list_spec: EndpointSpec,
        *,
        lookback_since: date,
        window_end: date,
    ) -> list[dict[str, Any]]:
        """Paginate `tranzakcio_lista.php` using 1-based `pageIndex=1, 2, ...`, `size=2000`
        until all `total` rows are collected (NEVER `pageIndex=-1`!).
        """
        assert list_spec.path is not None
        page_size = max(1, int(list_spec.default_params.get("size", 2000)))
        all_rows: list[dict[str, Any]] = []
        page_idx = 1
        while page_idx <= 100:
            params = {
                "pageIndex": page_idx,
                "size": page_size,
                "tol": lookback_since.isoformat(),
                "ig": window_end.isoformat(),
            }
            payload = self.client.get_json(list_spec.path, params=params)
            batch = unwrap_kendo_rows(payload)
            all_rows.extend(batch)
            total = parse_int(payload.get("total")) if isinstance(payload, dict) else None
            if not batch or len(batch) < page_size:
                break
            if total is not None and len(all_rows) >= total:
                break
            page_idx += 1
        return all_rows

    def _fetch_all_stock_doc_lines(
        self,
        line_spec: EndpointSpec,
        *,
        doc_id: int,
    ) -> list[dict[str, Any]]:
        """Fetch paginated lines from `tranzakcio_tetel.php` (`masterfilter=<id>, pageIndex=1..N, size=500`)."""
        assert line_spec.path is not None
        page_size = max(1, int(line_spec.default_params.get("size", 500)))
        all_rows: list[dict[str, Any]] = []
        page_idx = 1
        while page_idx <= 50:
            params = {
                "masterfilter": doc_id,
                "pageIndex": page_idx,
                "size": page_size,
            }
            payload = self.client.get_json(line_spec.path, params=params)
            batch = unwrap_kendo_rows(payload)
            all_rows.extend(batch)
            total = parse_int(payload.get("total")) if isinstance(payload, dict) else None
            if not batch or len(batch) < page_size:
                break
            if total is not None and len(all_rows) >= total:
                break
            page_idx += 1
        return all_rows

    def _sync_stock_docs(
        self,
        run_id: int | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        list_spec = self.registry.get("tranzakcio_lista")
        line_spec = self.registry.get("tranzakcio_tetel")
        if not list_spec.is_configured or not list_spec.path or not line_spec.path:
            return

        lookback_since = options.run_date - timedelta(days=self.settings.stock_doc_lookback_days)
        if options.backfill_from is not None and options.backfill_from < lookback_since:
            lookback_since = options.backfill_from
        window_end = options.backfill_to or options.run_date

        scope_key = f"{lookback_since.isoformat()}..{window_end.isoformat()}"
        step_id = self._start_step(run_id, f"stock_docs:{scope_key}")
        fetched = upserted = skipped = failed = 0

        try:
            raw_headers = self._fetch_all_stock_doc_headers(
                list_spec,
                lookback_since=lookback_since,
                window_end=window_end,
            )
            fetched = len(raw_headers)

            parsed_headers: list[StockDocHeaderRecord] = []
            for idx, raw_h in enumerate(raw_headers):
                try:
                    header = parse_stock_doc_header(raw_h)
                except ParseError as exc:
                    failed += 1
                    ext_id = str(
                        raw_h.get("tranzakciolistaid")
                        or raw_h.get("id")
                        or raw_h.get("bizonylatid")
                        or f"idx:{idx}"
                    )
                    self._record_dead_letter(
                        run_id=run_id,
                        entity="stock_docs",
                        source_pk=ext_id,
                        message=f"STOCK_DOC_HEADER_PARSE_ERROR: {exc}",
                        payload=raw_h,
                    )
                    continue
                if header.doc_date >= lookback_since and header.doc_date <= window_end:
                    parsed_headers.append(header)

            existing_map: dict[int, StoredStockDocMeta] = {}
            if self.store is not None:
                existing_map = self.store.get_existing_stock_doc_headers(since_date=lookback_since)

            changed_headers, unchanged_count = detect_changed_stock_docs(
                parsed_headers, existing_map
            )
            skipped += unchanged_count
            summary.stock_docs_delta_ids.extend(h.fs_doc_id for h in changed_headers)

            for header in changed_headers:
                raw_lines = self._fetch_all_stock_doc_lines(line_spec, doc_id=header.fs_doc_id)
                fetched += len(raw_lines)

                parsed_lines: list[StockDocLineRecord] = []
                for idx, raw_line in enumerate(raw_lines, start=1):
                    try:
                        line = parse_stock_doc_line(
                            raw_line,
                            fs_doc_id=header.fs_doc_id,
                            default_line_no=idx,
                            default_doc_date=header.doc_date,
                            default_warehouse_id=header.fs_warehouse_id,
                        )
                    except ParseError as exc:
                        failed += 1
                        self._record_dead_letter(
                            run_id=run_id,
                            entity="stock_doc_lines",
                            source_pk=f"{header.fs_doc_id}:{idx}",
                            message=f"STOCK_DOC_LINE_PARSE_ERROR: {exc}",
                            payload=raw_line,
                        )
                        continue

                    issues = check_stock_doc_line(line)
                    self._emit_dq_issues(issues, summary, run_date=header.doc_date)
                    dq_flag = format_dq_flag(issues)
                    if dq_flag:
                        line = replace(line, dq_flag=dq_flag)
                    parsed_lines.append(line)

                if not options.dry_run and self.store is not None and run_id is not None:
                    self.store.upsert_raw_page(
                        source="tranzakcio_tetel",
                        params={"doc_id": header.fs_doc_id},
                        rows=raw_lines,
                    )
                    if self.store.upsert_stock_doc(header):
                        upserted += 1
                    else:
                        skipped += 1
                    # Line-wipe safety: NEVER delete previously valid stock_doc_lines
                    # when raw_lines were returned but 0 parsed cleanly!
                    if len(raw_lines) > 0 and len(parsed_lines) == 0:
                        logger.warning(
                            "Skipping replace_stock_doc_lines for doc_id=%s: %d raw lines yielded 0 parsed lines",
                            header.fs_doc_id,
                            len(raw_lines),
                        )
                    else:
                        line_stats = self.store.replace_stock_doc_lines(
                            fs_doc_id=header.fs_doc_id,
                            lines=parsed_lines,
                        )
                        upserted += line_stats.upserted
                        skipped += line_stats.skipped

            if not options.dry_run and self.store is not None and run_id is not None:
                max_doc_id = max((h.fs_doc_id for h in parsed_headers), default=None)
                max_at = max((h.at for h in parsed_headers), default=None) or datetime(
                    window_end.year, window_end.month, window_end.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
                )
                self.store.upsert_watermark(
                    source=SOURCE_NAME,
                    entity="stock_docs",
                    watermark=max_at,
                    last_id=max_doc_id,
                )

            summary.rows_fetched += fetched
            summary.rows_upserted += upserted
            summary.rows_skipped += skipped
            summary.rows_failed += failed
            summary.steps_completed.append(list_spec.name)
            self._finish_step(
                step_id,
                status="succeeded",
                rows_read=fetched,
                rows_written=upserted,
                detail=f"skipped={skipped} failed={failed}",
            )
        except AuthRetryExhaustedError:
            self._finish_step(
                step_id, status="failed", rows_read=fetched, rows_written=upserted, detail="AuthRetryExhaustedError"
            )
            raise
        except Exception as exc:
            failed += 1
            summary.rows_failed += 1
            self._finish_step(
                step_id, status="failed", rows_read=fetched, rows_written=upserted, detail=str(exc)
            )
            self._record_dead_letter(
                run_id=run_id,
                entity="stock_docs",
                source_pk=scope_key,
                message=f"{type(exc).__name__}: {exc}",
                payload=None,
            )

    # ------------------------------------------------------------------
    # 5. Workdays (`irany=0`) & Receipts (`szamlalista20_master.php`, storno=0|1)
    # ------------------------------------------------------------------
    def _compute_restaurant_window(
        self,
        *,
        fs_restaurant_id: int,
        options: SyncOptions,
    ) -> tuple[date, date]:
        if options.backfill_from is not None:
            return options.backfill_from, (options.backfill_to or options.run_date)

        window_end = options.run_date
        wm = (
            self.store.get_watermark(
                source=SOURCE_NAME,
                entity=f"workdays:etterem={fs_restaurant_id}",
            )
            if self.store is not None
            else None
        )
        if wm and wm.last_business_date is not None:
            window_start = wm.last_business_date - timedelta(days=self.settings.lookback_days)
        else:
            window_start = window_end - timedelta(days=self.settings.lookback_days)
        return window_start, window_end

    def _fetch_workdays_for_restaurant(
        self,
        wd_spec: EndpointSpec,
        *,
        rid: int,
        window_start: date,
        window_end: date,
    ) -> list[dict[str, Any]]:
        """Fetch workdays via live-verified POST `/raktar/munkanapvalasztas_munkanapfeltolt.php`
        with `irany=0` iterating every `(year, month)` from `window_start` through `window_end`
        (or custom GET override endpoint).
        """
        assert wd_spec.path is not None
        if wd_spec.http_method.upper() == "POST" and "munkanapvalasztas" in wd_spec.path:
            rows: list[dict[str, Any]] = []
            seen_ids: set[int] = set()
            for year, month in iter_year_months(window_start, window_end):
                resp = self.client.post_form_json(
                    wd_spec.path,
                    data={"etteid": rid, "irany": 0, "ev": year, "honap": month},
                )
                if not isinstance(resp, dict):
                    continue
                for item in resp.get("munkanapok") or []:
                    if isinstance(item, dict):
                        wid = parse_int(item.get("munkanapid"))
                        if wid is not None and wid not in seen_ids:
                            seen_ids.add(wid)
                            rows.append(item)
            return rows

        return unwrap_kendo_rows(
            self.client.get_json(
                wd_spec.path,
                params={
                    "etterem": rid,
                    "tol": window_start.isoformat(),
                    "ig": window_end.isoformat(),
                },
            )
        )

    def _fetch_receipts_for_workday(
        self,
        receipts_spec: EndpointSpec,
        *,
        rid: int,
        wd: WorkdayRecord,
    ) -> list[tuple[dict[str, Any], bool]]:
        """Fetch paginated receipts from live-verified `/raktar/szamlalista20_master.php`
        with `tipus=1, valtas=0, size=500`, fetching BOTH `storno=0` AND `storno=1`.
        Returns list of `(raw_dict, fetched_as_storno)` tuples.
        """
        assert receipts_spec.path is not None
        if "szamlalista20_master" in receipts_spec.path:
            all_rows: list[tuple[dict[str, Any], bool]] = []
            opened_str = (
                wd.opened_at.astimezone(BUDAPEST_TZ).strftime("%Y-%m-%d %H:%M:%S")
                if wd.opened_at
                else f"{wd.business_date.isoformat()} 00:00:00"
            )
            closed_str = (
                wd.closed_at.astimezone(BUDAPEST_TZ).strftime("%Y-%m-%d %H:%M:%S")
                if wd.closed_at
                else datetime.now(BUDAPEST_TZ).strftime("%Y-%m-%d %H:%M:%S")
            )
            page_size = max(1, int(receipts_spec.default_params.get("size", 500)))
            for storno_flag in (0, 1):
                page_idx = 1
                collected_for_flag = 0
                while page_idx <= 200:
                    params = dict(receipts_spec.default_params)
                    params.update(
                        {
                            "tipus": int(receipts_spec.default_params.get("tipus", 1)),
                            "valtas": int(receipts_spec.default_params.get("valtas", 0)),
                            "etterem": rid,
                            "idoszak": f"-1,{wd.fs_workday_id}",
                            "munkakezd": opened_str,
                            "munkaveg": closed_str,
                            "pageIndex": page_idx,
                            "size": page_size,
                            "storno": storno_flag,
                        }
                    )
                    payload = self.client.get_json(receipts_spec.path, params=params)
                    batch = unwrap_kendo_rows(payload)
                    for r in batch:
                        all_rows.append((r, storno_flag == 1))
                    collected_for_flag += len(batch)
                    total = parse_int(payload.get("total")) if isinstance(payload, dict) else None
                    if not batch:
                        break
                    if total is not None and collected_for_flag >= total:
                        break
                    if total is None and len(batch) < page_size:
                        break
                    page_idx += 1
            return all_rows

        rows = unwrap_kendo_rows(
            self.client.get_json(
                receipts_spec.path,
                params={"etterem": rid, "munkanapid": wd.fs_workday_id},
            )
        )
        return [(r, False) for r in rows]

    def _sync_workday_slices(
        self,
        run_id: int | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        wd_spec = self.registry.get("workdays")
        if not wd_spec.is_configured or not wd_spec.path:
            logger.info("Endpoint `workdays` not configured; skipping slice runner.")
            return

        receipts_spec = self.registry.get("receipts")
        closing_spec = self.registry.get("daily_closing_payments")
        usage_spec = self.registry.get("stock_movements_usage")
        extra_slice_specs: tuple[EndpointSpec, ...] = (
            self.registry.get("product_modifier_sales"),
            self.registry.get("channel_delivery_sales"),
        )

        retry_targets_by_rest: dict[int, set[int]] | None = None
        if options.retry_unclosed:
            retry_targets_by_rest = {}
            since = options.run_date - timedelta(days=max(self.settings.lookback_days, 3))
            if self.store is not None:
                for wd in self.store.get_unclosed_workdays(since_date=since):
                    retry_targets_by_rest.setdefault(wd.fs_restaurant_id, set()).add(
                        wd.fs_workday_id
                    )
            if not retry_targets_by_rest:
                logger.info("No unclosed workdays pending retry since %s", since.isoformat())
                return

        restaurant_ids = (
            tuple(sorted(retry_targets_by_rest.keys()))
            if retry_targets_by_rest is not None
            else self.settings.restaurant_ids
        )

        for rid in restaurant_ids:
            scope_key = f"etterem={rid}"
            step_id = self._start_step(run_id, f"slices:{scope_key}")
            fetched = upserted = skipped = failed = 0
            window_start, window_end = self._compute_restaurant_window(
                fs_restaurant_id=rid, options=options
            )

            try:
                raw_wds = self._fetch_workdays_for_restaurant(
                    wd_spec,
                    rid=rid,
                    window_start=window_start,
                    window_end=window_end,
                )
                fetched += len(raw_wds)

                workdays: list[WorkdayRecord] = []
                for idx, raw_wd in enumerate(raw_wds):
                    try:
                        wd = parse_workday(raw_wd, fs_restaurant_id=rid)
                    except ParseError as exc:
                        failed += 1
                        self._record_dead_letter(
                            run_id=run_id,
                            entity="workdays",
                            source_pk=f"{rid}:{raw_wd.get('munkanapid') or idx}",
                            message=f"WORKDAY_PARSE_ERROR: {exc}",
                            payload=raw_wd,
                        )
                        continue
                    if wd.business_date < window_start or wd.business_date > window_end:
                        continue
                    if retry_targets_by_rest is not None:
                        target_ids = retry_targets_by_rest.get(rid, set())
                        if target_ids and 0 not in target_ids and wd.fs_workday_id not in target_ids:
                            continue
                    workdays.append(wd)

                if not options.dry_run and self.store is not None and workdays:
                    wd_stats = self.store.upsert_workdays(workdays)
                    upserted += wd_stats.upserted
                    skipped += wd_stats.skipped

                latest_closed_at: datetime | None = None
                latest_closed_wd_id: int | None = None
                latest_receipt_dt: datetime | None = None
                latest_receipt_id: int | None = None
                per_prefix_receipt: dict[str, tuple[datetime | None, int]] = {}

                for wd in workdays:
                    has_ext_pos = self.settings.has_external_pos(
                        fs_warehouse_id=wd.fs_warehouse_id,
                        fs_restaurant_id=wd.fs_restaurant_id,
                        location_name=wd.location_name,
                    )

                    if not wd.is_closed:
                        summary.unclosed_workdays.append(wd)
                        if options.retry_unclosed or wd.business_date < options.run_date:
                            self.alerts.emit_unclosed_workday(
                                fs_restaurant_id=wd.fs_restaurant_id,
                                fs_workday_id=wd.fs_workday_id,
                                business_date=wd.business_date.isoformat(),
                                fs_warehouse_id=wd.fs_warehouse_id,
                                has_external_pos=has_ext_pos,
                            )
                        continue

                    wd_closed_ts = wd.closed_at or wd.opened_at or datetime(
                        wd.business_date.year, wd.business_date.month, wd.business_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
                    )
                    if latest_closed_at is None or wd_closed_ts >= latest_closed_at:
                        latest_closed_at = wd_closed_ts
                        latest_closed_wd_id = wd.fs_workday_id

                    slice_params = {"etterem": rid, "munkanapid": wd.fs_workday_id}
                    receipt_gross_sum = Decimal("0")
                    receipt_count = 0

                    if receipts_spec.is_configured and receipts_spec.path:
                        raw_receipts = self._fetch_receipts_for_workday(
                            receipts_spec, rid=rid, wd=wd
                        )
                        fetched += len(raw_receipts)
                        for r_idx, (raw_r, fetched_as_storno) in enumerate(raw_receipts):
                            try:
                                receipt = parse_receipt(
                                    raw_r,
                                    fs_restaurant_id=rid,
                                    fs_workday_id=wd.fs_workday_id,
                                    business_date=wd.business_date,
                                    default_warehouse_id=wd.fs_warehouse_id,
                                    default_storno=fetched_as_storno,
                                )
                            except ParseError as exc:
                                failed += 1
                                self._record_dead_letter(
                                    run_id=run_id,
                                    entity="receipts",
                                    source_pk=f"{rid}:{wd.fs_workday_id}:{r_idx}",
                                    message=f"RECEIPT_PARSE_ERROR: {exc}",
                                    payload=raw_r,
                                )
                                continue

                            receipt_count += 1
                            r_dt_tz = (
                                receipt.datum.replace(tzinfo=BUDAPEST_TZ)
                                if receipt.datum is not None
                                else wd_closed_ts
                            )
                            pref = terminal_prefix_of(receipt.fs_receipt_id)
                            prev_pref = per_prefix_receipt.get(pref)
                            if prev_pref is None or receipt.fs_receipt_id > prev_pref[1]:
                                per_prefix_receipt[pref] = (r_dt_tz, receipt.fs_receipt_id)
                            if latest_receipt_dt is None or (r_dt_tz, receipt.fs_receipt_id) > (
                                latest_receipt_dt,
                                latest_receipt_id or 0,
                            ):
                                latest_receipt_dt = r_dt_tz
                                latest_receipt_id = receipt.fs_receipt_id

                            if receipt.gross_total is not None and not receipt.is_storno:
                                receipt_gross_sum += receipt.gross_total

                            if not options.dry_run and self.store is not None and run_id is not None:
                                changed = self.store.upsert_receipt(receipt)
                                if changed:
                                    upserted += 1
                                    if receipt.parsed_lines:
                                        l_stats = self.store.replace_receipt_lines(
                                            fs_restaurant_id=rid,
                                            fs_receipt_id=receipt.fs_receipt_id,
                                            lines=receipt.parsed_lines,
                                        )
                                        upserted += l_stats.upserted
                                else:
                                    skipped += 1

                        if receipt_count == 0:
                            self.alerts.emit_zero_receipts(
                                fs_restaurant_id=rid,
                                fs_workday_id=wd.fs_workday_id,
                                business_date=wd.business_date.isoformat(),
                                fs_warehouse_id=wd.fs_warehouse_id,
                                has_external_pos=has_ext_pos,
                            )

                    closing_total = wd.closing_total_gross
                    if closing_spec.is_configured and closing_spec.path:
                        raw_payments = unwrap_kendo_rows(
                            self.client.get_json(closing_spec.path, params=slice_params)
                        )
                        fetched += len(raw_payments)
                        if raw_payments:
                            pay_sum = Decimal("0")
                            for p_row in raw_payments:
                                amt = parse_hu_decimal(
                                    p_row.get("amount_gross")
                                    or p_row.get("gross_amount")
                                    or p_row.get("osszeg")
                                    or p_row.get("brutto")
                                )
                                if amt is not None:
                                    pay_sum += amt
                            closing_total = pay_sum
                        if not options.dry_run and self.store is not None and run_id is not None and raw_payments:
                            changed = self.store.upsert_raw_page(
                                source=closing_spec.name,
                                params=slice_params,
                                rows=raw_payments,
                            )
                            if changed:
                                upserted += len(raw_payments)
                            else:
                                skipped += len(raw_payments)

                    if (
                        receipts_spec.is_configured
                        and closing_total is not None
                        and (receipt_count > 0 or closing_total > 0)
                    ):
                        dev_issue = check_receipt_total_deviation(
                            receipt_total=receipt_gross_sum,
                            closing_total=closing_total,
                            fs_restaurant_id=rid,
                            fs_workday_id=wd.fs_workday_id,
                            fs_warehouse_id=wd.fs_warehouse_id,
                            has_external_pos=has_ext_pos,
                        )
                        if dev_issue is not None:
                            summary.dq_issues.append(dev_issue)
                            if self.store is not None:
                                self.store.record_dq_flag(
                                    severity="P2" if has_ext_pos else dev_issue.severity,
                                    kind=dev_issue.code,
                                    entity_type="receipt",
                                    entity_ref=dev_issue.external_id,
                                    warehouse_id=wd.fs_warehouse_id,
                                    restaurant_id=rid,
                                    business_date=wd.business_date,
                                    label=dev_issue.message[:200],
                                    detail=dev_issue.details,
                                )
                            self.alerts.emit_receipt_total_deviation(
                                message=dev_issue.message,
                                has_external_pos=has_ext_pos,
                                details=dev_issue.details,
                            )

                    if usage_spec.is_configured and usage_spec.path:
                        raw_usage = unwrap_kendo_rows(
                            self.client.get_json(usage_spec.path, params=slice_params)
                        )
                        fetched += len(raw_usage)
                        for u_idx, u_row in enumerate(raw_usage):
                            wh_id = (
                                parse_int(u_row.get("fs_warehouse_id") or u_row.get("raktarid"))
                                or wd.fs_warehouse_id
                                or 0
                            )
                            row_ext_pos = self.settings.has_external_pos(
                                fs_warehouse_id=wh_id if wh_id else None,
                                fs_restaurant_id=rid,
                                location_name=wd.location_name,
                            )
                            theo = parse_hu_decimal(
                                u_row.get("theoretical_qty") or u_row.get("elmeleti_fogyas")
                            )
                            actual = parse_hu_decimal(
                                u_row.get("actual_qty") or u_row.get("tenyleges_fogyas")
                            )
                            if theo is not None and actual is not None:
                                var_issue = check_consumption_variance(
                                    theoretical_qty=theo,
                                    actual_qty=actual,
                                    fs_warehouse_id=wh_id,
                                    external_id=f"{rid}:{wd.fs_workday_id}:{u_idx}",
                                    has_external_pos=row_ext_pos,
                                )
                                if var_issue is not None:
                                    summary.dq_issues.append(var_issue)
                                    if self.store is not None:
                                        self.store.record_dq_flag(
                                            severity="P2" if row_ext_pos else var_issue.severity,
                                            kind=var_issue.code,
                                            entity_type="stock_level",
                                            entity_ref=var_issue.external_id,
                                            warehouse_id=wh_id,
                                            restaurant_id=rid,
                                            business_date=wd.business_date,
                                            label=var_issue.message[:200],
                                            detail=var_issue.details,
                                        )
                                    self.alerts.emit_consumption_variance(
                                        message=var_issue.message,
                                        fs_warehouse_id=wh_id,
                                        has_external_pos=row_ext_pos,
                                        details=var_issue.details,
                                    )
                        if not options.dry_run and self.store is not None and run_id is not None:
                            self.store.upsert_raw_page(
                                source=usage_spec.name,
                                params=slice_params,
                                rows=raw_usage,
                            )

                    for extra_spec in extra_slice_specs:
                        if not extra_spec.is_configured or not extra_spec.path:
                            continue
                        raw_extra = unwrap_kendo_rows(
                            self.client.get_json(extra_spec.path, params=slice_params)
                        )
                        fetched += len(raw_extra)
                        if not options.dry_run and self.store is not None and run_id is not None:
                            changed = self.store.upsert_raw_page(
                                source=extra_spec.name,
                                params=slice_params,
                                rows=raw_extra,
                            )
                            if changed:
                                upserted += len(raw_extra)
                            else:
                                skipped += len(raw_extra)

                if not options.dry_run and self.store is not None and run_id is not None:
                    if latest_closed_at is not None:
                        self.store.upsert_watermark(
                            source=SOURCE_NAME,
                            entity=f"workdays:etterem={rid}",
                            watermark=latest_closed_at,
                            last_id=latest_closed_wd_id,
                        )
                    if latest_receipt_dt is not None and latest_receipt_id is not None:
                        self.store.upsert_watermark(
                            source=SOURCE_NAME,
                            entity=f"receipts:etterem={rid}",
                            watermark=latest_receipt_dt,
                            last_id=latest_receipt_id,
                        )
                    for pref, (p_dt, p_max_id) in per_prefix_receipt.items():
                        self.store.upsert_watermark(
                            source=SOURCE_NAME,
                            entity=f"receipts:etterem={rid}:prefix={pref}",
                            watermark=p_dt,
                            last_id=p_max_id,
                        )

                summary.rows_fetched += fetched
                summary.rows_upserted += upserted
                summary.rows_skipped += skipped
                summary.rows_failed += failed
                summary.steps_completed.append(f"slices:{scope_key}")
                self._finish_step(
                    step_id,
                    status="succeeded",
                    rows_read=fetched,
                    rows_written=upserted,
                    detail=f"skipped={skipped} failed={failed}",
                )
            except AuthRetryExhaustedError:
                self._finish_step(
                    step_id, status="failed", rows_read=fetched, rows_written=upserted, detail="AuthRetryExhaustedError"
                )
                raise
            except Exception as exc:
                failed += 1
                summary.rows_failed += 1
                self._finish_step(
                    step_id, status="failed", rows_read=fetched, rows_written=upserted, detail=str(exc)
                )
                self._record_dead_letter(
                    run_id=run_id,
                    entity="workdays",
                    source_pk=scope_key,
                    message=f"{type(exc).__name__}: {exc}",
                    payload=None,
                )
