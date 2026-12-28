"""Daily incremental, backfill, watermark-bootstrap, and retry-unclosed orchestrator for FruitSys ETL."""

from __future__ import annotations

import json
import logging
import uuid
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
    extract_honapok_workdays,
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


@dataclass(frozen=True, slots=True)
class SyncOptions:
    run_date: date
    backfill_from: date | None = None
    backfill_to: date | None = None
    retry_unclosed: bool = False
    dry_run: bool = False
    only_stages: frozenset[str] | None = None
    refresh_analytics: bool = False
    historical_keszlet: bool = False

    @property
    def run_kind(self) -> str:
        """Maps cleanly to sync_ops.sync_runs.kind CHECK ('full','incremental','backfill')."""
        if self.backfill_from is not None:
            return "backfill"
        return "incremental"

    @property
    def job_type(self) -> str:
        if self.dry_run:
            return "dry_run"
        if self.retry_unclosed:
            return "retry_unclosed"
        if self.backfill_from is not None:
            return "backfill"
        return "daily_incremental"

    def stage_enabled(self, stage: str) -> bool:
        if self.only_stages is None:
            return True
        return stage in self.only_stages


@dataclass(slots=True)
class SyncRunSummary:
    run_id: uuid.UUID | None = None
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
    """Identify new or modified stock doc headers (including 110-day backdated changes).

    A document requires detail (`tranzakcio_tetel`) fetch if:
    - `fs_doc_id` is new, OR
    - `payload_hash` (when stored) differs, OR
    - `closed` (`lezarva`), `net_total`/`gross_total` (`osszeg`), `doc_date` (`datum`),
      `doc_type`, `invoice_no`, or `note` changed.
    """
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
        run_id: uuid.UUID | None = None
        if not options.dry_run and self.store is not None:
            run_id = self.store.start_sync_run(
                source=SOURCE_NAME,
                kind=options.run_kind,
                note=f"job={options.job_type} run_date={options.run_date.isoformat()}",
            )
            summary.run_id = run_id

        try:
            if options.retry_unclosed:
                self._sync_workday_slices(run_id, options, summary)
            else:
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

            if (
                not options.dry_run
                and self.store is not None
                and (options.refresh_analytics or self.settings.analytics_refresh_sql)
                and self.settings.analytics_refresh_sql
            ):
                self.store.run_analytics_refresh(self.settings.analytics_refresh_sql)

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
                self.store.finish_sync_run(run_id, status="succeeded", note=note)
            return summary

        except AuthRetryExhaustedError as exc:
            summary.status = "failed"
            summary.error_summary = str(exc)
            if run_id is not None and self.store is not None:
                self.store.finish_sync_run(run_id, status="failed", note=str(exc))
            raise
        except Exception as exc:
            summary.status = "failed"
            summary.error_summary = str(exc)
            if run_id is not None and self.store is not None:
                self.store.finish_sync_run(run_id, status="failed", note=str(exc))
            self.alerts.emit_job_failure(
                message=f"FruitSys ETL run failed: {exc}",
                run_id=str(run_id) if run_id is not None else None,
                details={"job_type": options.job_type, "run_date": options.run_date.isoformat()},
            )
            raise

    def _start_step(self, run_id: uuid.UUID | None, step_name: str) -> uuid.UUID | None:
        if run_id is None or self.store is None:
            return None
        return self.store.start_sync_step(run_id=run_id, step=step_name)

    def _finish_step(
        self,
        step_id: uuid.UUID | None,
        *,
        status: str,
        rows_read: int,
        rows_written: int,
        detail: str | None = None,
    ) -> None:
        if step_id is None or self.store is None:
            return
        db_status = status if status in {"running", "succeeded", "failed", "skipped"} else "succeeded"
        self.store.finish_sync_step(
            step_id,
            status=db_status,
            rows_read=rows_read,
            rows_written=rows_written,
            detail=detail,
        )

    def _record_dead_letter(
        self,
        *,
        run_id: uuid.UUID | None,
        entity: str,
        source_pk: str | None,
        message: str,
        payload: Any,
    ) -> None:
        if run_id is None or self.store is None:
            return
        self.store.record_sync_error(
            run_id=run_id,
            entity=entity,
            source_pk=source_pk,
            message=message,
            payload=payload,
        )

    def _emit_dq_issues(
        self,
        issues: list[DQIssue],
        summary: SyncRunSummary,
        *,
        run_id: uuid.UUID | None,
    ) -> None:
        for issue in issues:
            summary.dq_issues.append(issue)
            if run_id is not None and self.store is not None:
                self.store.record_dq_flag(
                    run_id=run_id,
                    severity=issue.severity if issue.severity in {"P0", "P1", "P2"} else "P2",
                    entity=issue.entity_name,
                    ref=issue.external_id,
                    warehouse_id=issue.fs_warehouse_id,
                    code=issue.code,
                    detail=issue.message,
                )
            if issue.severity == "P0":
                self.alerts.emit_dq_p0_anomaly(
                    code=issue.code,
                    entity_name=issue.entity_name,
                    external_id=issue.external_id,
                    message=issue.message,
                    details=issue.details,
                )

    # ------------------------------------------------------------------
    # 1. Master Endpoints (14 verified -> fruitsys_raw.pages + 14 fruitsys.* tables)
    # ------------------------------------------------------------------
    def _sync_master_endpoints(
        self,
        run_id: uuid.UUID | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        for spec in self.registry.by_category("master"):
            if not spec.is_configured or not spec.path:
                continue
            scopes: list[tuple[str, dict[str, Any], int | None]] = []
            if spec.per_restaurant:
                for rid in self.settings.restaurant_ids:
                    params = dict(spec.default_params)
                    params["etterem"] = rid
                    scopes.append((f"etterem:{rid}", params, rid))
            else:
                scopes.append(("global", dict(spec.default_params), None))

            for scope_key, params, rid in scopes:
                step_id = self._start_step(run_id, f"master:{spec.name}:{scope_key}")
                fetched = upserted = skipped = failed = 0
                try:
                    raw_payload = self.client.get_json(spec.path, params=params or None)
                    rows = unwrap_kendo_rows(raw_payload)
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
                            watermark=options.run_date.isoformat(),
                            rows_delta=upserted,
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
    # 2. Recipes (fruitsys.recipe_lines + SCD2 fruitsys.recipe_versions)
    # ------------------------------------------------------------------
    def _sync_recipes(
        self,
        run_id: uuid.UUID | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        spec = self.registry.get("recepturatetelek_query")
        if not spec.is_configured or not spec.path:
            return

        for rid in self.settings.restaurant_ids:
            scope_key = f"etterem:{rid}"
            step_id = self._start_step(run_id, f"recipes:{scope_key}")
            fetched = upserted = skipped = failed = 0
            try:
                params = dict(spec.default_params)
                params["etterem"] = rid
                raw_payload = self.client.get_json(spec.path, params=params)
                rows = unwrap_kendo_rows(raw_payload)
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
                        params=params,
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
                        watermark=options.run_date.isoformat(),
                        rows_delta=upserted,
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
    # 3. Daily Snapshots (purchase_prices, cost_calc, keszlet.php -> stock_levels)
    # ------------------------------------------------------------------
    def _fetch_keszlet_html(
        self,
        spec: EndpointSpec,
        *,
        snapshot_date: date,
        historical: bool,
    ) -> str:
        """Fetch keszlet.php either via default GET or via confirmed historical/per-warehouse POST form."""
        assert spec.path is not None
        if historical:
            storage_csv = ",".join(str(w) for w in self.settings.snapshot_warehouse_ids)
            date_str = f"{snapshot_date.isoformat()} 23:59:00"
            kiszt = str(spec.default_params.get("kiszt", "1"))
            raktarankent = str(spec.default_params.get("raktarankent", "1"))
            return self.client.post_form_html(
                spec.path,
                data={
                    "ido": date_str,
                    "kisztip": kiszt,
                    "storage": storage_csv,
                    "date": date_str,
                    "kiszt": kiszt,
                    "raktarankent": raktarankent,
                },
            )
        return self.client.get_html(spec.path)

    def _sync_snapshots(
        self,
        run_id: uuid.UUID | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        # 3a. Purchase prices -> fruitsys.purchase_prices
        pp_spec = self.registry.get("beszerzesiarlista")
        if pp_spec.is_configured and pp_spec.path:
            step_id = self._start_step(run_id, f"snapshot:beszerzesiarlista:{options.run_date.isoformat()}")
            fetched = upserted = skipped = 0
            try:
                rows = unwrap_kendo_rows(self.client.get_json(pp_spec.path))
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
                        watermark=options.run_date.isoformat(),
                        rows_delta=upserted,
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

        # 3b. Cost calculation -> fruitsys.cost_calc (etterem x tipus)
        cc_spec = self.registry.get("kalkulacios_query")
        if cc_spec.is_configured and cc_spec.path:
            tipus_values = cc_spec.extra_param_grid.get("tipus", ("1",))
            for rid in self.settings.restaurant_ids:
                for tipus in tipus_values:
                    scope_key = f"etterem:{rid}:tipus:{tipus}"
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
                        summary.rows_failed += 1
                        self._finish_step(
                            step_id, status="failed", rows_read=fetched, rows_written=upserted, detail=str(exc)
                        )

        # 3c. Daily stock snapshots (keszlet.php -> fruitsys.stock_levels + optional 012 daily_stock_snapshots)
        kz_spec = self.registry.get("keszlet")
        if kz_spec.is_configured and kz_spec.path:
            scope_key = options.run_date.isoformat()
            step_id = self._start_step(run_id, f"snapshots:{scope_key}")
            fetched = upserted = skipped = failed = 0
            try:
                html = self._fetch_keszlet_html(
                    kz_spec,
                    snapshot_date=options.run_date,
                    historical=options.historical_keszlet,
                )
                raw_rows = extract_keszlet_griddata(html)
                fetched = len(raw_rows)

                flagged_records: list[DailyStockSnapshotRecord] = []
                for idx, row in enumerate(raw_rows):
                    try:
                        rec = parse_daily_stock_snapshot(row, snapshot_date=options.run_date)
                    except ParseError as exc:
                        failed += 1
                        ext_id = str(row.get("alapanyagid") or row.get("id") or f"idx:{idx}")
                        self._record_dead_letter(
                            run_id=run_id,
                            entity="snapshots",
                            source_pk=ext_id,
                            message=f"KESZLET_PARSE_ERROR: {exc}",
                            payload=row,
                        )
                        continue

                    issues = check_daily_stock_snapshot(rec)
                    self._emit_dq_issues(issues, summary, run_id=run_id)
                    dq_flag = format_dq_flag(issues)
                    if dq_flag:
                        rec = replace(rec, dq_flag=dq_flag)
                    flagged_records.append(rec)

                if not options.dry_run and self.store is not None and run_id is not None:
                    page_changed = self.store.upsert_raw_page(
                        source="keszlet",
                        params={"at": f"{options.run_date.isoformat()} 23:59:00"},
                        rows=raw_rows,
                    )
                    if page_changed:
                        stats = self.store.upsert_daily_stock_snapshots(flagged_records)
                        upserted, skipped = stats.upserted, stats.skipped
                    else:
                        skipped = len(flagged_records)
                    self.store.upsert_watermark(
                        source=SOURCE_NAME,
                        entity="snapshots",
                        watermark=json.dumps(
                            {
                                "version": 2,
                                "last_business_date": options.run_date.isoformat(),
                                "max_at": f"{options.run_date.isoformat()}T23:59:00+01:00",
                                "warehouse_count": len({r.fs_warehouse_id for r in flagged_records}),
                            },
                            sort_keys=True,
                        ),
                        rows_delta=upserted,
                    )

                summary.rows_fetched += fetched
                summary.rows_upserted += upserted
                summary.rows_skipped += skipped
                summary.rows_failed += failed
                summary.steps_completed.append(kz_spec.name)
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
    # 4. Stock Docs with 110-day backdating delta detection
    # ------------------------------------------------------------------
    def _sync_stock_docs(
        self,
        run_id: uuid.UUID | None,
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
            raw_headers = unwrap_kendo_rows(
                self.client.get_json(
                    list_spec.path,
                    params={
                        "tol": lookback_since.isoformat(),
                        "ig": window_end.isoformat(),
                    },
                )
            )
            fetched = len(raw_headers)

            parsed_headers: list[StockDocHeaderRecord] = []
            for idx, raw_h in enumerate(raw_headers):
                try:
                    parsed_headers.append(parse_stock_doc_header(raw_h))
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

            existing_map: dict[int, StoredStockDocMeta] = {}
            if self.store is not None:
                existing_map = self.store.get_existing_stock_doc_headers(since_date=lookback_since)

            changed_headers, unchanged_count = detect_changed_stock_docs(
                parsed_headers, existing_map
            )
            skipped += unchanged_count
            summary.stock_docs_delta_ids.extend(h.fs_doc_id for h in changed_headers)

            for header in changed_headers:
                tetel_params = dict(line_spec.default_params)
                tetel_params["masterfilter"] = header.fs_doc_id
                raw_lines_payload = self.client.get_json(line_spec.path, params=tetel_params)
                raw_lines = unwrap_kendo_rows(raw_lines_payload)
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
                    self._emit_dq_issues(issues, summary, run_id=run_id)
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
                    line_stats = self.store.replace_stock_doc_lines(
                        fs_doc_id=header.fs_doc_id,
                        lines=parsed_lines,
                    )
                    upserted += line_stats.upserted
                    skipped += line_stats.skipped

            if not options.dry_run and self.store is not None and run_id is not None:
                max_doc_id = max((h.fs_doc_id for h in parsed_headers), default=None)
                self.store.upsert_watermark(
                    source=SOURCE_NAME,
                    entity="stock_docs",
                    watermark=json.dumps(
                        {
                            "version": 2,
                            "last_business_date": window_end.isoformat(),
                            "max_stock_doc_id": max_doc_id,
                        },
                        sort_keys=True,
                    ),
                    rows_delta=upserted,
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
    # 5. Workdays & Receipts Slice Runner (`etterem x munkanapid`)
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
                entity=f"workdays:etterem:{fs_restaurant_id}",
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
        honapok_cache: dict[int, dict[str, Any]] | None,
    ) -> list[dict[str, Any]]:
        """Fetch workdays using either confirmed `munkanapvalasztas_munkanapfeltolt.php` +
        `var honapok` OR a custom GET Kendo override endpoint.
        """
        assert wd_spec.path is not None
        if wd_spec.http_method.upper() == "POST" and "munkanapvalasztas" in wd_spec.path:
            rows: list[dict[str, Any]] = []
            seen_ids: set[int] = set()

            # 1. Pull initial month from cached `var honapok` (if loaded from szamlalista20.php)
            cur_ev = window_end.year
            cur_honap = window_end.month
            if honapok_cache and rid in honapok_cache:
                entry = honapok_cache[rid]
                cur_ev = parse_int(entry.get("ev")) or cur_ev
                cur_honap = parse_int(entry.get("honap")) or cur_honap
                for item in entry.get("munkanapok") or []:
                    if isinstance(item, dict):
                        wid = parse_int(item.get("munkanapid"))
                        if wid is not None and wid not in seen_ids:
                            seen_ids.add(wid)
                            rows.append(item)

            # 2. Step backward month-by-month via POST munkanapvalasztas_munkanapfeltolt.php until window_start is covered
            months_stepped = 0
            while (cur_ev, cur_honap) > (window_start.year, window_start.month) and months_stepped < 36:
                months_stepped += 1
                resp = self.client.post_form_json(
                    wd_spec.path,
                    data={"etteid": rid, "irany": 1, "ev": cur_ev, "honap": cur_honap},
                )
                if not isinstance(resp, dict):
                    break
                cur_ev = parse_int(resp.get("ev")) or cur_ev
                cur_honap = parse_int(resp.get("honap")) or cur_honap
                for item in resp.get("munkanapok") or []:
                    if isinstance(item, dict):
                        wid = parse_int(item.get("munkanapid"))
                        if wid is not None and wid not in seen_ids:
                            seen_ids.add(wid)
                            rows.append(item)
            return rows

        # Standard GET override endpoint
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
    ) -> list[dict[str, Any]]:
        """Fetch paginated receipts from confirmed `/raktar/szamlalista20_master.php`
        (handling both storno=0 and storno=1) or a custom override endpoint.
        """
        assert receipts_spec.path is not None
        if "szamlalista20_master" in receipts_spec.path:
            all_rows: list[dict[str, Any]] = []
            opened_str = (
                wd.opened_at.astimezone(BUDAPEST_TZ).strftime("%Y-%m-%d %H:%M:%S")
                if wd.opened_at
                else f"{wd.business_date.isoformat()} 00:00:00"
            )
            closed_str = (
                wd.closed_at.astimezone(BUDAPEST_TZ).strftime("%Y-%m-%d %H:%M:%S")
                if wd.closed_at
                else f"{wd.business_date.isoformat()} 23:59:59"
            )
            page_size = int(receipts_spec.default_params.get("size", 50))
            for storno_flag in (0, 1):
                page_idx = 1
                while page_idx <= 200:
                    params = dict(receipts_spec.default_params)
                    params.update(
                        {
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
                        if "storno" not in r and storno_flag == 1:
                            r = {**r, "storno": 1}
                        all_rows.append(r)
                    total = parse_int(payload.get("total")) if isinstance(payload, dict) else None
                    if not batch or len(batch) < page_size:
                        break
                    if total is not None and page_idx * page_size >= total:
                        break
                    page_idx += 1
            return all_rows

        return unwrap_kendo_rows(
            self.client.get_json(
                receipts_spec.path,
                params={"etterem": rid, "munkanapid": wd.fs_workday_id},
            )
        )

    def _sync_workday_slices(
        self,
        run_id: uuid.UUID | None,
        options: SyncOptions,
        summary: SyncRunSummary,
    ) -> None:
        wd_spec = self.registry.get("workdays")
        if not wd_spec.is_configured or not wd_spec.path:
            logger.info("Pending endpoint `workdays` not yet configured; skipping slice runner.")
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

        honapok_cache: dict[int, dict[str, Any]] | None = None
        if wd_spec.http_method.upper() == "POST" and "munkanapvalasztas" in wd_spec.path:
            page_path = str(wd_spec.default_params.get("page_path") or "/raktar/szamlalista20.php")
            try:
                html = self.client.get_html(page_path)
                honapok_cache = extract_honapok_workdays(html)
            except Exception as exc:
                logger.warning("Could not load embedded var honapok from %s: %s", page_path, exc)
                honapok_cache = {}

        for rid in restaurant_ids:
            scope_key = f"etterem:{rid}"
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
                    honapok_cache=honapok_cache,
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

                existing_wm = (
                    self.store.get_watermark(source=SOURCE_NAME, entity=f"workdays:{scope_key}")
                    if self.store is not None
                    else None
                )
                per_term_max_sz = dict(existing_wm.per_terminal_max_szamlakid) if existing_wm else {}
                per_term_max_wd: dict[str, int] = {}
                if existing_wm and existing_wm.parsed_payload():
                    raw_wd_map = existing_wm.parsed_payload().get("per_terminal_max_munkanapid") or {}  # type: ignore[union-attr]
                    per_term_max_wd = {str(k): int(v) for k, v in raw_wd_map.items() if v is not None}

                latest_closed_date: date | None = None
                latest_closed_wd_id: int | None = None
                open_wd_ids: list[int] = []
                latest_datum_seen: datetime | None = None
                latest_by_datum_sz_id: int | None = None

                for wd in workdays:
                    has_ext_pos = self.settings.has_external_pos(
                        fs_warehouse_id=wd.fs_warehouse_id,
                        fs_restaurant_id=wd.fs_restaurant_id,
                        location_name=wd.location_name,
                    )

                    if not wd.is_closed:
                        open_wd_ids.append(wd.fs_workday_id)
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

                    wd_prefix = terminal_prefix_of(wd.fs_workday_id)
                    if wd.fs_workday_id > per_term_max_wd.get(wd_prefix, 0):
                        per_term_max_wd[wd_prefix] = wd.fs_workday_id

                    if latest_closed_date is None or wd.business_date >= latest_closed_date:
                        latest_closed_date = wd.business_date
                        latest_closed_wd_id = wd.fs_workday_id

                    slice_params = {"etterem": rid, "munkanapid": wd.fs_workday_id}
                    receipt_gross_sum = Decimal("0")
                    receipt_count = 0

                    if receipts_spec.is_configured and receipts_spec.path:
                        raw_receipts = self._fetch_receipts_for_workday(
                            receipts_spec, rid=rid, wd=wd
                        )
                        fetched += len(raw_receipts)
                        for r_idx, raw_r in enumerate(raw_receipts):
                            try:
                                receipt = parse_receipt(
                                    raw_r,
                                    fs_restaurant_id=rid,
                                    fs_workday_id=wd.fs_workday_id,
                                    business_date=wd.business_date,
                                    default_warehouse_id=wd.fs_warehouse_id,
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
                            r_prefix = terminal_prefix_of(receipt.fs_receipt_id)
                            if receipt.fs_receipt_id > per_term_max_sz.get(r_prefix, 0):
                                per_term_max_sz[r_prefix] = receipt.fs_receipt_id
                            if receipt.datum is not None and (
                                latest_datum_seen is None or receipt.datum > latest_datum_seen
                            ):
                                latest_datum_seen = receipt.datum
                                latest_by_datum_sz_id = receipt.fs_receipt_id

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
                            if run_id is not None and self.store is not None:
                                self.store.record_dq_flag(
                                    run_id=run_id,
                                    severity="P2" if has_ext_pos else dev_issue.severity,
                                    entity="receipts",
                                    ref=dev_issue.external_id,
                                    warehouse_id=wd.fs_warehouse_id,
                                    code=dev_issue.code,
                                    detail=dev_issue.message,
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
                                    if run_id is not None and self.store is not None:
                                        self.store.record_dq_flag(
                                            run_id=run_id,
                                            severity="P2" if row_ext_pos else var_issue.severity,
                                            entity="snapshots",
                                            ref=var_issue.external_id,
                                            warehouse_id=wh_id,
                                            code=var_issue.code,
                                            detail=var_issue.message,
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

                if (
                    not options.dry_run
                    and self.store is not None
                    and run_id is not None
                    and latest_closed_date is not None
                ):
                    wm_payload = json.dumps(
                        {
                            "version": 2,
                            "restaurant_id": rid,
                            "last_closed_business_date": latest_closed_date.isoformat(),
                            "last_closed_munkanapid": latest_closed_wd_id,
                            "open_munkanapids": sorted(set(open_wd_ids), reverse=True),
                            "max_datum": latest_datum_seen.isoformat() if latest_datum_seen else None,
                            "latest_by_datum_szamlakid": latest_by_datum_sz_id,
                            "per_terminal_max_szamlakid": per_term_max_sz,
                            "per_terminal_max_munkanapid": per_term_max_wd,
                        },
                        ensure_ascii=False,
                        sort_keys=True,
                    )
                    self.store.upsert_watermark(
                        source=SOURCE_NAME,
                        entity=f"workdays:{scope_key}",
                        watermark=wm_payload,
                        rows_delta=upserted,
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
