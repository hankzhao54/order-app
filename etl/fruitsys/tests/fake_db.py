"""In-memory StoreProtocol implementation and SQL-recording psycopg fake aligned to real 012 DDL."""

from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal
from typing import Any

from fruitsys_etl.db import (
    SCD2Stats,
    StoredStockDocMeta,
    UpsertStats,
    Watermark,
    WatermarkBootstrapResult,
    build_bootstrap_watermarks,
    compute_scd2_close_date,
    deduplicate_stock_snapshots,
)
from fruitsys_etl.parsers import (
    BUDAPEST_TZ,
    DailyStockSnapshotRecord,
    ReceiptLineRecord,
    ReceiptRecord,
    RecipeLineRecord,
    StockDocHeaderRecord,
    StockDocLineRecord,
    WorkdayRecord,
    canonical_payload_hash,
    terminal_prefix_of,
)


@dataclass
class RecipeVersionRow:
    fs_restaurant_id: int
    fs_product_id: int
    fs_ingredient_id: int | None
    fs_component_product_id: int | None
    kind: str
    qty: Decimal
    effective_from: date
    effective_to: date | None
    payload_hash: str


class InMemoryStore:
    """Stateful in-memory StoreProtocol mirroring real order-app-db + deployed 012 tables."""

    def __init__(self) -> None:
        self._next_run_id = 1
        self._next_step_id = 1
        self.sync_runs: dict[int, dict[str, Any]] = {}
        self.sync_run_steps: dict[int, dict[str, Any]] = {}
        self.sync_watermarks: dict[tuple[str, str], Watermark] = {}
        self.sync_errors: list[dict[str, Any]] = []
        self.dq_flags: list[dict[str, Any]] = []

        self.raw_pages: dict[tuple[str, str, int], dict[str, Any]] = {}

        self.master_rows: dict[tuple[str, str], list[dict[str, Any]]] = {}
        self.purchase_prices: list[dict[str, Any]] = []
        self.cost_calc: dict[tuple[int, int], list[dict[str, Any]]] = {}

        self.recipe_lines: dict[int, list[RecipeLineRecord]] = {}
        self.recipe_versions: list[RecipeVersionRow] = []

        # Keyed by real 012 PK (snapshot_date, warehouse_id, pk_ingredient_name)
        self.daily_stock_snapshots: dict[tuple[date, int, str], DailyStockSnapshotRecord] = {}
        self.stock_levels: dict[tuple[date, int, str], DailyStockSnapshotRecord] = {}
        self.stock_levels_dates_updated: list[date] = []

        self.stock_docs: dict[int, StockDocHeaderRecord] = {}
        self.stock_doc_lines: dict[int, dict[int, StockDocLineRecord]] = {}

        self.workdays: dict[tuple[int, int], WorkdayRecord] = {}
        self.receipts: dict[tuple[int, int], ReceiptRecord] = {}
        self.receipt_lines: dict[tuple[int, int], list[ReceiptLineRecord]] = {}
        self.analytics_refreshes: list[str] = []

    def start_sync_run(
        self,
        *,
        kind: str,
        note: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> int:
        run_id = self._next_run_id
        self._next_run_id += 1
        self.sync_runs[run_id] = {
            "id": run_id,
            "kind": kind,
            "status": "running",
            "rows_in": None,
            "rows_out": None,
            "note": note,
            "detail": detail or {},
        }
        return run_id

    def finish_sync_run(
        self,
        run_id: int,
        *,
        status: str,
        rows_in: int = 0,
        rows_out: int = 0,
        note: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> None:
        self.sync_runs[run_id].update(
            {
                "status": status,
                "rows_in": rows_in,
                "rows_out": rows_out,
                "note": note,
                "detail": detail or {},
            }
        )

    def start_sync_step(self, *, run_id: int, step: str) -> int:
        step_id = self._next_step_id
        self._next_step_id += 1
        self.sync_run_steps[step_id] = {
            "id": step_id,
            "run_id": run_id,
            "step": step,
            "status": "running",
            "rows": 0,
            "note": None,
        }
        return step_id

    def finish_sync_step(
        self,
        step_id: int,
        *,
        status: str,
        rows: int,
        note: str | None = None,
    ) -> None:
        self.sync_run_steps[step_id].update({"status": status, "rows": rows, "note": note})

    def get_watermark(self, *, source: str, entity: str) -> Watermark | None:
        return self.sync_watermarks.get((source, entity))

    def get_watermarks_by_prefix(self, *, source: str, prefix: str) -> dict[str, Watermark]:
        return {
            ent: wm
            for (src, ent), wm in self.sync_watermarks.items()
            if src == source and ent.startswith(prefix)
        }

    def upsert_watermark(
        self,
        *,
        source: str,
        entity: str,
        watermark: datetime | None,
        last_id: int | None = None,
    ) -> None:
        self.sync_watermarks[(source, entity)] = Watermark(
            source=source,
            entity=entity,
            watermark=watermark,
            last_id=last_id,
        )

    def bootstrap_watermarks_from_db(
        self,
        *,
        source: str = "fruitsys",
        dry_run: bool = False,
    ) -> WatermarkBootstrapResult:
        term_buckets: dict[tuple[int, int], list[ReceiptRecord]] = {}
        latest_by_rest: dict[int, ReceiptRecord] = {}
        for r in self.receipts.values():
            pref = int(terminal_prefix_of(r.fs_receipt_id))
            term_buckets.setdefault((r.fs_restaurant_id, pref), []).append(r)
            if r.datum is not None:
                cur = latest_by_rest.get(r.fs_restaurant_id)
                if cur is None or (cur.datum is not None and (r.datum, r.fs_receipt_id) > (cur.datum, cur.fs_receipt_id)):
                    latest_by_rest[r.fs_restaurant_id] = r

        receipt_terminals = [
            (
                rid,
                pref,
                max(x.fs_receipt_id for x in items),
                max(
                    (x.datum.replace(tzinfo=BUDAPEST_TZ) for x in items if x.datum is not None),
                    default=None,
                ),
                len(items),
            )
            for (rid, pref), items in sorted(term_buckets.items())
        ]
        receipt_latest = [
            (
                rid,
                r.fs_receipt_id,
                r.fs_workday_id,
                r.datum.replace(tzinfo=BUDAPEST_TZ) if r.datum is not None else None,
            )
            for rid, r in sorted(latest_by_rest.items())
        ]

        wd_closed_buckets: dict[tuple[int, int], list[WorkdayRecord]] = {}
        wd_latest_closed: dict[int, WorkdayRecord] = {}
        for wd in self.workdays.values():
            if wd.closed_at is not None:
                pref = int(terminal_prefix_of(wd.fs_workday_id))
                wd_closed_buckets.setdefault((wd.fs_restaurant_id, pref), []).append(wd)
                cur = wd_latest_closed.get(wd.fs_restaurant_id)
                if cur is None or (wd.closed_at, wd.fs_workday_id) > (cur.closed_at, cur.fs_workday_id):  # type: ignore[operator]
                    wd_latest_closed[wd.fs_restaurant_id] = wd

        workdays_closed = [
            (rid, pref, max(x.fs_workday_id for x in items), max(x.closed_at for x in items), len(items))  # type: ignore[type-var]
            for (rid, pref), items in sorted(wd_closed_buckets.items())
        ]
        workdays_latest_closed = [
            (rid, wd.fs_workday_id, wd.opened_at, wd.closed_at)
            for rid, wd in sorted(wd_latest_closed.items())
        ]

        stock_docs_row = None
        if self.stock_docs:
            stock_docs_row = (
                max(self.stock_docs.keys()),
                max(d.at for d in self.stock_docs.values()),
                len(self.stock_docs),
            )

        stock_levels_row = None
        if self.daily_stock_snapshots:
            stock_levels_row = (
                max(s.at for s in self.daily_stock_snapshots.values()),
                len({s.fs_warehouse_id for s in self.daily_stock_snapshots.values()}),
                len(self.daily_stock_snapshots),
            )

        watermarks, counts = build_bootstrap_watermarks(
            receipt_terminals=receipt_terminals,
            receipt_latest=receipt_latest,
            workdays_closed=workdays_closed,
            workdays_latest_closed=workdays_latest_closed,
            stock_docs_row=stock_docs_row,
            stock_levels_row=stock_levels_row,
            source=source,
        )
        if not dry_run:
            for wm in watermarks:
                self.upsert_watermark(
                    source=wm.source,
                    entity=wm.entity,
                    watermark=wm.watermark,
                    last_id=wm.last_id,
                )
        seeded = {
            wm.entity: {
                "watermark": wm.watermark.isoformat() if wm.watermark is not None else None,
                "last_id": wm.last_id,
            }
            for wm in watermarks
        }
        return WatermarkBootstrapResult(seeded=seeded, rows_counted=counts, dry_run=dry_run)

    def record_sync_error(
        self,
        *,
        run_id: int | None,
        source: str,
        entity: str,
        ref: str | None,
        message: str,
        payload: Any,
    ) -> None:
        self.sync_errors.append(
            {
                "run_id": run_id,
                "source": source,
                "entity": entity,
                "ref": ref,
                "message": message,
                "payload": payload,
            }
        )

    def clear_etl_dq_flags(self) -> int:
        before = len(self.dq_flags)
        self.dq_flags = [f for f in self.dq_flags if f.get("source") != "fruitsys_etl"]
        return before - len(self.dq_flags)

    def record_dq_flag(
        self,
        *,
        severity: str,
        kind: str,
        entity_type: str,
        entity_ref: str | None,
        warehouse_id: int | None = None,
        restaurant_id: int | None = None,
        business_date: date | None = None,
        label: str | None = None,
        detail: dict[str, Any] | None = None,
        value: Decimal | None = None,
    ) -> None:
        assert severity in {"P0", "P1", "P2"}
        self.dq_flags.append(
            {
                "severity": severity,
                "kind": kind,
                "entity_type": entity_type,
                "entity_ref": entity_ref,
                "warehouse_id": warehouse_id,
                "restaurant_id": restaurant_id,
                "business_date": business_date,
                "label": label,
                "detail": detail or {},
                "value": value,
                "source": "fruitsys_etl",
            }
        )

    def upsert_raw_page(
        self,
        *,
        source: str,
        params: dict[str, Any],
        rows: list[Any],
        part: int = 0,
        headers: Any = None,
    ) -> bool:
        params_key = json.dumps(params, sort_keys=True, ensure_ascii=False)
        key = (source, params_key, part)
        h = canonical_payload_hash({"headers": headers, "rows": rows})
        prev = self.raw_pages.get(key)
        if prev is not None and prev["hash"] == h:
            return False
        self.raw_pages[key] = {"source": source, "params": params, "part": part, "rows": rows, "hash": h}
        return True

    def upsert_master_rows(
        self,
        *,
        endpoint_name: str,
        scope_key: str,
        rows: list[dict[str, Any]],
        fs_restaurant_id: int | None = None,
        changed_raw_page: bool = True,
    ) -> UpsertStats:
        if not changed_raw_page:
            return UpsertStats(upserted=0, skipped=len(rows))
        self.master_rows[(endpoint_name, scope_key)] = list(rows)
        return UpsertStats(upserted=len(rows), skipped=0)

    def upsert_purchase_prices(
        self,
        rows: list[dict[str, Any]],
        *,
        changed_raw_page: bool = True,
    ) -> UpsertStats:
        if not changed_raw_page:
            return UpsertStats(upserted=0, skipped=len(rows))
        self.purchase_prices = list(rows)
        return UpsertStats(upserted=len(rows), skipped=0)

    def upsert_cost_calc(
        self,
        *,
        fs_restaurant_id: int,
        kind: int,
        rows: list[dict[str, Any]],
        changed_raw_page: bool = True,
    ) -> UpsertStats:
        if not changed_raw_page:
            return UpsertStats(upserted=0, skipped=len(rows))
        self.cost_calc[(fs_restaurant_id, kind)] = list(rows)
        return UpsertStats(upserted=len(rows), skipped=0)

    def apply_recipe_scd2(
        self,
        *,
        fs_restaurant_id: int,
        run_date: date,
        incoming: list[RecipeLineRecord],
    ) -> SCD2Stats:
        existing_map = {
            (r.fs_product_id, r.fs_ingredient_id, r.fs_component_product_id): r
            for r in self.recipe_versions
            if r.fs_restaurant_id == fs_restaurant_id and r.effective_to is None
        }
        incoming_map = {
            (r.fs_product_id, r.fs_ingredient_id, r.fs_component_product_id): r
            for r in incoming
        }

        inserted = closed = updated_same_day = skipped = 0

        for key, old in existing_map.items():
            if key not in incoming_map:
                eff_to = compute_scd2_close_date(old.effective_from, run_date)
                assert eff_to > old.effective_from
                old.effective_to = eff_to
                closed += 1

        for key, rec in incoming_map.items():
            old = existing_map.get(key)
            if old is None:
                self.recipe_versions.append(
                    RecipeVersionRow(
                        fs_restaurant_id=rec.fs_restaurant_id,
                        fs_product_id=rec.fs_product_id,
                        fs_ingredient_id=rec.fs_ingredient_id,
                        fs_component_product_id=rec.fs_component_product_id,
                        kind=rec.kind,
                        qty=rec.qty,
                        effective_from=run_date,
                        effective_to=None,
                        payload_hash=rec.payload_hash,
                    )
                )
                inserted += 1
            elif old.qty == rec.qty:
                skipped += 1
            elif old.effective_from == run_date:
                old.qty = rec.qty
                old.payload_hash = rec.payload_hash
                updated_same_day += 1
            else:
                eff_to = compute_scd2_close_date(old.effective_from, run_date)
                assert eff_to > old.effective_from
                old.effective_to = eff_to
                self.recipe_versions.append(
                    RecipeVersionRow(
                        fs_restaurant_id=rec.fs_restaurant_id,
                        fs_product_id=rec.fs_product_id,
                        fs_ingredient_id=rec.fs_ingredient_id,
                        fs_component_product_id=rec.fs_component_product_id,
                        kind=rec.kind,
                        qty=rec.qty,
                        effective_from=run_date,
                        effective_to=None,
                        payload_hash=rec.payload_hash,
                    )
                )
                closed += 1
                inserted += 1

        if inserted or closed or updated_same_day:
            self.recipe_lines[fs_restaurant_id] = list(incoming)

        return SCD2Stats(
            inserted=inserted,
            closed=closed,
            updated_same_day=updated_same_day,
            skipped=skipped,
        )

    def get_existing_snapshot_dates(
        self,
        *,
        start_date: date,
        end_date: date,
    ) -> set[date]:
        return {
            d
            for (d, _, _) in self.daily_stock_snapshots
            if start_date <= d <= end_date
        }

    def upsert_daily_stock_snapshots(
        self,
        records: list[DailyStockSnapshotRecord],
        *,
        update_stock_levels: bool = True,
    ) -> UpsertStats:
        deduped = deduplicate_stock_snapshots(records)
        upserted = skipped = 0
        updated_dates: set[date] = set()
        for rec in deduped:
            key = (rec.snapshot_date, rec.fs_warehouse_id, rec.pk_ingredient_name)
            prev = self.daily_stock_snapshots.get(key)
            if prev is not None and prev.payload_hash == rec.payload_hash:
                skipped += 1
            else:
                self.daily_stock_snapshots[key] = rec
                upserted += 1
            if update_stock_levels:
                self.stock_levels[key] = rec
                updated_dates.add(rec.snapshot_date)
        if update_stock_levels and updated_dates:
            for d in sorted(updated_dates):
                self.stock_levels_dates_updated.append(d)
        return UpsertStats(upserted=upserted, skipped=skipped)

    def get_existing_stock_doc_headers(
        self, *, since_date: date
    ) -> dict[int, StoredStockDocMeta]:
        result: dict[int, StoredStockDocMeta] = {}
        for doc_id, header in self.stock_docs.items():
            if header.doc_date < since_date:
                continue
            result[doc_id] = StoredStockDocMeta(
                fs_doc_id=doc_id,
                doc_date=header.doc_date,
                payload_hash=header.payload_hash,
                closed=header.closed,
                net_total=header.net_total,
                gross_total=header.gross_total,
                doc_type=header.doc_type,
                invoice_no=header.invoice_no,
                note=header.note,
                has_lines=bool(self.stock_doc_lines.get(doc_id)),
            )
        return result

    def upsert_stock_doc(self, header: StockDocHeaderRecord) -> bool:
        prev = self.stock_docs.get(header.fs_doc_id)
        if prev is not None and prev.payload_hash == header.payload_hash:
            return False
        self.stock_docs[header.fs_doc_id] = header
        return True

    def replace_stock_doc_lines(
        self, *, fs_doc_id: int, lines: list[StockDocLineRecord]
    ) -> UpsertStats:
        self.stock_doc_lines[fs_doc_id] = {line.line_no: line for line in lines}
        return UpsertStats(upserted=len(lines), skipped=0)

    def upsert_workdays(self, records: list[WorkdayRecord]) -> UpsertStats:
        upserted = skipped = 0
        for rec in records:
            key = (rec.fs_restaurant_id, rec.fs_workday_id)
            prev = self.workdays.get(key)
            if prev is not None and prev.payload_hash == rec.payload_hash:
                skipped += 1
            else:
                self.workdays[key] = rec
                upserted += 1
        return UpsertStats(upserted=upserted, skipped=skipped)

    def get_unclosed_workdays(self, *, since_date: date) -> list[WorkdayRecord]:
        return [
            wd
            for wd in self.workdays.values()
            if not wd.is_closed and wd.business_date >= since_date
        ]

    def upsert_receipt(self, receipt: ReceiptRecord) -> bool:
        key = (receipt.fs_restaurant_id, receipt.fs_receipt_id)
        prev = self.receipts.get(key)
        if prev is not None and prev.payload_hash == receipt.payload_hash:
            return False
        self.receipts[key] = receipt
        return True

    def replace_receipt_lines(
        self,
        *,
        fs_restaurant_id: int,
        fs_receipt_id: int,
        lines: list[ReceiptLineRecord],
    ) -> UpsertStats:
        self.receipt_lines[(fs_restaurant_id, fs_receipt_id)] = list(lines)
        return UpsertStats(upserted=len(lines), skipped=0)

    def run_analytics_refresh(self, sql: str) -> None:
        self.analytics_refreshes.append(sql)


class RecordingCursor:
    """Fake psycopg cursor that records executed SQL and returns bigint IDs for RETURNING id."""

    def __init__(
        self,
        executed: list[tuple[str, tuple[Any, ...]]],
        *,
        rowcount: int = 1,
        fetchall_queue: list[list[tuple[Any, ...]]] | None = None,
        fetchone_queue: list[tuple[Any, ...] | None] | None = None,
        next_id_box: list[int],
    ) -> None:
        self._executed = executed
        self.rowcount = rowcount
        self._fetchall_queue = fetchall_queue
        self._fetchone_queue = fetchone_queue
        self._next_id_box = next_id_box

    def __enter__(self) -> RecordingCursor:
        return self

    def __exit__(self, *args: object) -> None:
        return None

    def execute(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        self._executed.append((sql, params))

    def fetchone(self) -> tuple[Any, ...] | None:
        if self._fetchone_queue:
            return self._fetchone_queue.pop(0)
        val = self._next_id_box[0]
        self._next_id_box[0] += 1
        return (val,)

    def fetchall(self) -> list[tuple[Any, ...]]:
        if self._fetchall_queue:
            return self._fetchall_queue.pop(0)
        return []


class RecordingConnection:
    """Fake psycopg connection for asserting SQL contracts generated by PostgresStore."""

    def __init__(
        self,
        *,
        rowcount: int = 1,
        fetchall_queue: list[list[tuple[Any, ...]]] | None = None,
        fetchone_queue: list[tuple[Any, ...] | None] | None = None,
    ) -> None:
        self.executed: list[tuple[str, tuple[Any, ...]]] = []
        self.commits = 0
        self.rollbacks = 0
        self.rowcount = rowcount
        self.fetchall_queue = list(fetchall_queue) if fetchall_queue else []
        self.fetchone_queue = list(fetchone_queue) if fetchone_queue else []
        self._next_id_box = [1]

    def cursor(self) -> RecordingCursor:
        return RecordingCursor(
            self.executed,
            rowcount=self.rowcount,
            fetchall_queue=self.fetchall_queue,
            fetchone_queue=self.fetchone_queue,
            next_id_box=self._next_id_box,
        )

    def commit(self) -> None:
        self.commits += 1

    def rollback(self) -> None:
        self.rollbacks += 1

    def close(self) -> None:
        return None
