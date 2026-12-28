"""PostgreSQL (psycopg v3) storage layer aligned 100% with real production `order-app-db`
(23 `fruitsys.*` tables + 2 `fruitsys_raw.*` tables) AND real deployed `012_sync_ops_and_analytics.sql`
(`sync_ops.*`, `fruitsys.daily_stock_snapshots`, `analytics.refresh_all()`, `analytics.rebuild_dq_flags()`).

Strict schema boundaries (enforced by `assert_allowed_sql`):
- Allowlist ONLY: `sync_ops.*`, `fruitsys_raw.*`, `fruitsys.*`, and `SELECT analytics.<fn>(...);`.
- Explicitly FORBIDS: `ordering.*`, `public.*`, `auth.*`, `storage.*`, `kitchen.*`, and any schema outside the allowlist.
- Non-destructive: FORBIDS `DROP TABLE`, `DROP SCHEMA`, `TRUNCATE`.
- Respects VIEWs (`fruitsys.receipts`, `fruitsys.daily_sales`, `fruitsys_raw.r`) and GENERATED columns
  (`fruitsys.receipt_lines.line_total`, `fruitsys_raw.pages.id`, `sync_ops.*.id`).
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Any, Protocol

import psycopg
from psycopg.types.json import Jsonb

from fruitsys_etl.config import DEFAULT_RESTAURANTS
from fruitsys_etl.exceptions import ForbiddenSchemaError
from fruitsys_etl.parsers import (
    BUDAPEST_TZ,
    DailyStockSnapshotRecord,
    ReceiptLineRecord,
    ReceiptRecord,
    RecipeLineRecord,
    StockDocHeaderRecord,
    StockDocLineRecord,
    WorkdayRecord,
    parse_bool,
    parse_date,
    parse_hu_decimal,
    parse_int,
    terminal_prefix_of,
)

ALLOWED_SCHEMAS = frozenset({"sync_ops", "fruitsys_raw", "fruitsys", "analytics"})

_FORBIDDEN_SCHEMA_RE = re.compile(
    r"\b(?:ordering|public|auth|storage|kitchen|realtime|vault|extensions|graphql)\s*\.\s*[a-zA-Z_][a-zA-Z0-9_]*",
    re.IGNORECASE,
)
_TABLE_TARGET_RE = re.compile(
    r"\b(?:INTO|FROM|JOIN|UPDATE|DELETE\s+FROM|TABLE|CALL)\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\.\s*([a-zA-Z_][a-zA-Z0-9_]*)",
    re.IGNORECASE,
)
_DESTRUCTIVE_DDL_RE = re.compile(
    r"\b(?:DROP\s+(?:TABLE|SCHEMA|VIEW)|TRUNCATE\b)",
    re.IGNORECASE,
)
_FORBIDDEN_VIEW_WRITE_RE = re.compile(
    r"\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+(?:fruitsys\.receipts|fruitsys\.daily_sales|fruitsys_raw\.r)\b",
    re.IGNORECASE,
)
_FORBIDDEN_GENERATED_LINE_TOTAL_RE = re.compile(
    r"INSERT\s+INTO\s+fruitsys\.receipt_lines\s*\([^)]*\bline_total\b",
    re.IGNORECASE | re.DOTALL,
)
_ALLOWED_ANALYTICS_REFRESH_RE = re.compile(
    r"^\s*SELECT\s+analytics\.[a-zA-Z_][a-zA-Z0-9_]*\s*\([^;]*\)\s*;?\s*$",
    re.IGNORECASE,
)
_DISTINCT_FROM_RE = re.compile(r"\bIS\s+(?:NOT\s+)?DISTINCT\s+FROM\b", re.IGNORECASE)


def assert_allowed_sql(sql: str) -> None:
    """Enforce hard schema & safety guardrails on EVERY executed SQL statement."""
    if _DESTRUCTIVE_DDL_RE.search(sql):
        raise ForbiddenSchemaError(
            "Destructive SQL (DROP TABLE / DROP SCHEMA / TRUNCATE) is strictly forbidden in FruitSys ETL."
        )
    if _FORBIDDEN_SCHEMA_RE.search(sql):
        raise ForbiddenSchemaError(
            "Forbidden schema reference detected (ordering.*, public.*, auth.*, storage.*, kitchen.* "
            "are strictly off-limits). FruitSys ETL only accesses sync_ops.*, fruitsys_raw.*, fruitsys.*, "
            "and SELECT analytics.<fn>()."
        )
    scrubbed_sql = _DISTINCT_FROM_RE.sub(" ", sql)
    for match in _TABLE_TARGET_RE.finditer(scrubbed_sql):
        schema = match.group(1).lower()
        if schema not in ALLOWED_SCHEMAS:
            raise ForbiddenSchemaError(
                f"Schema '{schema}' is outside the FruitSys ETL allowlist {sorted(ALLOWED_SCHEMAS)}."
            )
    if _FORBIDDEN_VIEW_WRITE_RE.search(sql):
        raise ForbiddenSchemaError(
            "Cannot write to VIEWs fruitsys.receipts / fruitsys.daily_sales / fruitsys_raw.r; "
            "write to fruitsys_raw.receipts or fruitsys_raw.pages instead."
        )
    if _FORBIDDEN_GENERATED_LINE_TOTAL_RE.search(sql):
        raise ForbiddenSchemaError(
            "Cannot INSERT generated column `line_total` into fruitsys.receipt_lines."
        )


@dataclass(frozen=True, slots=True)
class UpsertStats:
    upserted: int = 0
    skipped: int = 0


@dataclass(frozen=True, slots=True)
class SCD2Stats:
    inserted: int = 0
    closed: int = 0
    updated_same_day: int = 0
    skipped: int = 0


@dataclass(frozen=True, slots=True)
class Watermark:
    """Matches real deployed `sync_ops.sync_watermarks(source, entity, watermark timestamptz, last_id bigint)`."""

    source: str
    entity: str
    watermark: datetime | None
    last_id: int | None

    @property
    def last_business_date(self) -> date | None:
        if self.watermark is None:
            return None
        if self.watermark.tzinfo is not None:
            return self.watermark.astimezone(BUDAPEST_TZ).date()
        return self.watermark.date()


def is_receipt_new_for_terminal(
    szamlakid: int,
    prefix_watermarks: dict[str, Watermark],
    *,
    restaurant_id: int,
) -> bool:
    """Compare `szamlakid` strictly against its own terminal prefix watermark row
    (`receipts:etterem=<rid>:prefix=<p>`), preventing legacy high-prefix terminals
    (e.g. terminal 9 `900000003` or terminal 2 `200000013`) from masking active
    terminal 1 (`100093038+`) receipts.
    """
    prefix = terminal_prefix_of(szamlakid)
    entity = f"receipts:etterem={restaurant_id}:prefix={prefix}"
    wm = prefix_watermarks.get(entity)
    if wm is None or wm.last_id is None:
        return True
    return szamlakid > wm.last_id


@dataclass(frozen=True, slots=True)
class ActiveRecipeRow:
    row_id: Any
    restaurant_id: int
    fs_product_id: int
    kind: str
    fs_ingredient_id: int
    qty: Decimal
    effective_from: date
    payload_hash: str

    @property
    def component_key(self) -> tuple[int, int, str, int]:
        return (self.restaurant_id, self.fs_product_id, self.kind, self.fs_ingredient_id)


@dataclass(frozen=True, slots=True)
class StoredStockDocMeta:
    fs_doc_id: int
    doc_date: date | None
    payload_hash: str | None
    closed: bool | None
    net_total: Decimal | None
    gross_total: Decimal | None
    doc_type: str | None = None
    invoice_no: str | None = None
    note: str | None = None
    has_lines: bool = True


@dataclass(slots=True)
class WatermarkBootstrapResult:
    seeded: dict[str, dict[str, Any]] = field(default_factory=dict)
    rows_counted: dict[str, int] = field(default_factory=dict)
    dry_run: bool = False


class StoreProtocol(Protocol):
    """Repository interface implemented by PostgresStore and in-memory test fakes."""

    def start_sync_run(
        self,
        *,
        kind: str,
        note: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> int: ...

    def finish_sync_run(
        self,
        run_id: int,
        *,
        status: str,
        rows_in: int = 0,
        rows_out: int = 0,
        note: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> None: ...

    def start_sync_step(self, *, run_id: int, step: str) -> int: ...

    def finish_sync_step(
        self,
        step_id: int,
        *,
        status: str,
        rows: int,
        note: str | None = None,
    ) -> None: ...

    def get_watermark(self, *, source: str, entity: str) -> Watermark | None: ...

    def get_watermarks_by_prefix(self, *, source: str, prefix: str) -> dict[str, Watermark]: ...

    def upsert_watermark(
        self,
        *,
        source: str,
        entity: str,
        watermark: datetime | None,
        last_id: int | None = None,
    ) -> None: ...

    def bootstrap_watermarks_from_db(
        self,
        *,
        source: str = "fruitsys",
        dry_run: bool = False,
    ) -> WatermarkBootstrapResult: ...

    def record_sync_error(
        self,
        *,
        run_id: int | None,
        source: str,
        entity: str,
        ref: str | None,
        message: str,
        payload: Any,
    ) -> None: ...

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
    ) -> None: ...

    def upsert_raw_page(
        self,
        *,
        source: str,
        params: dict[str, Any],
        rows: list[Any],
        part: int = 0,
        headers: Any = None,
    ) -> bool: ...

    def upsert_master_rows(
        self,
        *,
        endpoint_name: str,
        scope_key: str,
        rows: list[dict[str, Any]],
        fs_restaurant_id: int | None = None,
        changed_raw_page: bool = True,
    ) -> UpsertStats: ...

    def upsert_purchase_prices(
        self,
        rows: list[dict[str, Any]],
        *,
        changed_raw_page: bool = True,
    ) -> UpsertStats: ...

    def upsert_cost_calc(
        self,
        *,
        fs_restaurant_id: int,
        kind: int,
        rows: list[dict[str, Any]],
        changed_raw_page: bool = True,
    ) -> UpsertStats: ...

    def apply_recipe_scd2(
        self,
        *,
        fs_restaurant_id: int,
        run_date: date,
        incoming: list[RecipeLineRecord],
    ) -> SCD2Stats: ...

    def get_existing_snapshot_dates(
        self, *, start_date: date, end_date: date
    ) -> set[date]: ...

    def upsert_daily_stock_snapshots(
        self,
        records: list[DailyStockSnapshotRecord],
        *,
        update_stock_levels: bool = True,
    ) -> UpsertStats: ...

    def get_existing_stock_doc_headers(
        self, *, since_date: date
    ) -> dict[int, StoredStockDocMeta]: ...

    def upsert_stock_doc(self, header: StockDocHeaderRecord) -> bool: ...

    def replace_stock_doc_lines(
        self, *, fs_doc_id: int, lines: list[StockDocLineRecord]
    ) -> UpsertStats: ...

    def upsert_workdays(self, records: list[WorkdayRecord]) -> UpsertStats: ...

    def get_unclosed_workdays(self, *, since_date: date) -> list[WorkdayRecord]: ...

    def upsert_receipt(self, receipt: ReceiptRecord) -> bool: ...

    def replace_receipt_lines(
        self,
        *,
        fs_restaurant_id: int,
        fs_receipt_id: int,
        lines: list[ReceiptLineRecord],
    ) -> UpsertStats: ...

    def run_analytics_refresh(self, sql: str) -> None: ...


# ============================================================================
# SQL Statements: REAL deployed `sync_ops.*` (`012_sync_ops_and_analytics.sql`)
# ============================================================================

SQL_START_SYNC_RUN = """
INSERT INTO sync_ops.sync_runs (kind, status, started_at, note, detail)
VALUES (%s, 'running', NOW(), %s, %s)
RETURNING id
"""

SQL_FINISH_SYNC_RUN = """
UPDATE sync_ops.sync_runs
SET status = %s,
    finished_at = NOW(),
    rows_in = %s,
    rows_out = %s,
    note = %s,
    detail = %s
WHERE id = %s
"""

SQL_START_SYNC_STEP = """
INSERT INTO sync_ops.sync_run_steps (run_id, step, status, started_at, rows)
VALUES (%s, %s, 'running', NOW(), 0)
RETURNING id
"""

SQL_FINISH_SYNC_STEP = """
UPDATE sync_ops.sync_run_steps
SET status = %s,
    finished_at = NOW(),
    rows = %s,
    note = %s
WHERE id = %s
"""

SQL_GET_WATERMARK = """
SELECT source, entity, watermark, last_id
FROM sync_ops.sync_watermarks
WHERE source = %s AND entity = %s
"""

SQL_GET_WATERMARKS_BY_PREFIX = """
SELECT source, entity, watermark, last_id
FROM sync_ops.sync_watermarks
WHERE source = %s AND entity LIKE %s
"""

SQL_UPSERT_WATERMARK = """
INSERT INTO sync_ops.sync_watermarks (source, entity, watermark, last_id, updated_at)
VALUES (%s, %s, %s, %s, NOW())
ON CONFLICT (source, entity) DO UPDATE SET
    watermark = EXCLUDED.watermark,
    last_id = EXCLUDED.last_id,
    updated_at = NOW()
"""

SQL_INSERT_SYNC_ERROR = """
INSERT INTO sync_ops.sync_errors (run_id, source, entity, ref, message, payload, created_at)
VALUES (%s, %s, %s, %s, %s, %s, NOW())
"""

SQL_INSERT_DQ_FLAG = """
INSERT INTO sync_ops.dq_flags (
    severity, kind, entity_type, entity_ref,
    warehouse_id, restaurant_id, business_date,
    label, detail, value, source, flagged_at
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, 'fruitsys_etl', NOW())
"""

SQL_SELECT_EXTERNAL_POS_LOCATIONS = """
SELECT fruitsys_warehouse_id, warehouse_name, is_external_pos, is_central_kitchen
FROM sync_ops.map_locations
WHERE is_external_pos = true
"""


# ============================================================================
# SQL Statements: `fruitsys_raw.*` (REAL order-app-db DDL)
# ============================================================================

SQL_UPSERT_RAW_PAGE = """
INSERT INTO fruitsys_raw.pages (source, params, part, headers, rows, fetched_at)
VALUES (%s, %s, %s, %s, %s, NOW())
ON CONFLICT (source, params, part) DO UPDATE SET
    headers = EXCLUDED.headers,
    rows = EXCLUDED.rows,
    fetched_at = NOW()
WHERE fruitsys_raw.pages.rows IS DISTINCT FROM EXCLUDED.rows
   OR fruitsys_raw.pages.headers IS DISTINCT FROM EXCLUDED.headers
"""

SQL_UPSERT_RAW_RECEIPT = """
INSERT INTO fruitsys_raw.receipts (
    etterem, szamlakid, munkanapid, datum, kezdoido,
    vegosszeg, kedvezmeny, szervizdij, borravalo, koltseg,
    asztal, helyszin, vendegszam, userid, user_nev, felutok,
    gep_id, nktakrsz, vip, ugyfelid, storno, lines, extra
)
VALUES (
    %s, %s, %s, %s, %s,
    %s, %s, %s, %s, %s,
    %s, %s, %s, %s, %s, %s,
    %s, %s, %s, %s, %s, %s, %s
)
ON CONFLICT (etterem, szamlakid) DO UPDATE SET
    munkanapid = EXCLUDED.munkanapid,
    datum = EXCLUDED.datum,
    kezdoido = EXCLUDED.kezdoido,
    vegosszeg = EXCLUDED.vegosszeg,
    kedvezmeny = EXCLUDED.kedvezmeny,
    szervizdij = EXCLUDED.szervizdij,
    borravalo = EXCLUDED.borravalo,
    koltseg = EXCLUDED.koltseg,
    asztal = EXCLUDED.asztal,
    helyszin = EXCLUDED.helyszin,
    vendegszam = EXCLUDED.vendegszam,
    userid = EXCLUDED.userid,
    user_nev = EXCLUDED.user_nev,
    felutok = EXCLUDED.felutok,
    gep_id = EXCLUDED.gep_id,
    nktakrsz = EXCLUDED.nktakrsz,
    vip = EXCLUDED.vip,
    ugyfelid = EXCLUDED.ugyfelid,
    storno = EXCLUDED.storno,
    lines = EXCLUDED.lines,
    extra = EXCLUDED.extra
WHERE (
    fruitsys_raw.receipts.munkanapid,
    fruitsys_raw.receipts.datum,
    fruitsys_raw.receipts.vegosszeg,
    fruitsys_raw.receipts.kedvezmeny,
    fruitsys_raw.receipts.szervizdij,
    fruitsys_raw.receipts.borravalo,
    fruitsys_raw.receipts.storno,
    fruitsys_raw.receipts.lines,
    fruitsys_raw.receipts.extra
) IS DISTINCT FROM (
    EXCLUDED.munkanapid,
    EXCLUDED.datum,
    EXCLUDED.vegosszeg,
    EXCLUDED.kedvezmeny,
    EXCLUDED.szervizdij,
    EXCLUDED.borravalo,
    EXCLUDED.storno,
    EXCLUDED.lines,
    EXCLUDED.extra
)
"""


# ============================================================================
# SQL Statements: ALL 23 `fruitsys.*` Tables + deployed `daily_stock_snapshots`
# ============================================================================

# 1. restaurants (PK id)
SQL_UPSERT_RESTAURANT = """
INSERT INTO fruitsys.restaurants (id, name)
VALUES (%s, %s)
ON CONFLICT (id) DO UPDATE SET
    name = EXCLUDED.name
WHERE fruitsys.restaurants.name IS DISTINCT FROM EXCLUDED.name
"""

# 2. ingredients (PK id)
SQL_UPSERT_INGREDIENT = """
INSERT INTO fruitsys.ingredients (
    id, name, sku, group_name, vat_id, vat_name, type, base_unit, has_recipe
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (id) DO UPDATE SET
    name = EXCLUDED.name,
    sku = EXCLUDED.sku,
    group_name = EXCLUDED.group_name,
    vat_id = EXCLUDED.vat_id,
    vat_name = EXCLUDED.vat_name,
    type = EXCLUDED.type,
    base_unit = EXCLUDED.base_unit,
    has_recipe = EXCLUDED.has_recipe
WHERE (
    fruitsys.ingredients.name,
    fruitsys.ingredients.sku,
    fruitsys.ingredients.group_name,
    fruitsys.ingredients.vat_id,
    fruitsys.ingredients.vat_name,
    fruitsys.ingredients.type,
    fruitsys.ingredients.base_unit,
    fruitsys.ingredients.has_recipe
) IS DISTINCT FROM (
    EXCLUDED.name,
    EXCLUDED.sku,
    EXCLUDED.group_name,
    EXCLUDED.vat_id,
    EXCLUDED.vat_name,
    EXCLUDED.type,
    EXCLUDED.base_unit,
    EXCLUDED.has_recipe
)
"""

# 3. stock_docs (PK id) + has_lines check for missing-line self-heal
SQL_SELECT_STOCK_DOCS_SINCE = """
SELECT d.id, d.type, d.at, d.total_net, d.total_gross, d.invoice_no, d.note, d.closed,
       EXISTS (SELECT 1 FROM fruitsys.stock_doc_lines l WHERE l.doc_id = d.id) AS has_lines
FROM fruitsys.stock_docs d
WHERE d.at >= %s
"""

SQL_UPSERT_STOCK_DOC = """
INSERT INTO fruitsys.stock_docs (
    id, type, at, supplier_id, supplier_name,
    to_warehouse_id, from_warehouse_id,
    total_net, total_gross, invoice_no, note, closed
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (id) DO UPDATE SET
    type = EXCLUDED.type,
    at = EXCLUDED.at,
    supplier_id = EXCLUDED.supplier_id,
    supplier_name = EXCLUDED.supplier_name,
    to_warehouse_id = EXCLUDED.to_warehouse_id,
    from_warehouse_id = EXCLUDED.from_warehouse_id,
    total_net = EXCLUDED.total_net,
    total_gross = EXCLUDED.total_gross,
    invoice_no = EXCLUDED.invoice_no,
    note = EXCLUDED.note,
    closed = EXCLUDED.closed
WHERE (
    fruitsys.stock_docs.type,
    fruitsys.stock_docs.at,
    fruitsys.stock_docs.supplier_id,
    fruitsys.stock_docs.supplier_name,
    fruitsys.stock_docs.to_warehouse_id,
    fruitsys.stock_docs.from_warehouse_id,
    fruitsys.stock_docs.total_net,
    fruitsys.stock_docs.total_gross,
    fruitsys.stock_docs.invoice_no,
    fruitsys.stock_docs.note,
    fruitsys.stock_docs.closed
) IS DISTINCT FROM (
    EXCLUDED.type,
    EXCLUDED.at,
    EXCLUDED.supplier_id,
    EXCLUDED.supplier_name,
    EXCLUDED.to_warehouse_id,
    EXCLUDED.from_warehouse_id,
    EXCLUDED.total_net,
    EXCLUDED.total_gross,
    EXCLUDED.invoice_no,
    EXCLUDED.note,
    EXCLUDED.closed
)
"""

# 4. stock_doc_lines (no PK; transactional replace per doc_id)
SQL_DELETE_STOCK_DOC_LINES = """
DELETE FROM fruitsys.stock_doc_lines WHERE doc_id = %s
"""

SQL_INSERT_STOCK_DOC_LINE = """
INSERT INTO fruitsys.stock_doc_lines (
    doc_id, ingredient_name, unit_name, qty,
    unit_price_net, unit_price_gross, value_net, value_gross,
    vat_rate, warehouse_id, warehouse_name
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

# 5. receipt_lines (no PK; NEVER include GENERATED ALWAYS `line_total`!)
SQL_DELETE_RECEIPT_LINES = """
DELETE FROM fruitsys.receipt_lines WHERE restaurant_id = %s AND receipt_id = %s
"""

SQL_INSERT_RECEIPT_LINE = """
INSERT INTO fruitsys.receipt_lines (
    restaurant_id, receipt_id, line_no, menu_ref,
    qty, pct, unit_price, item, is_sub
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

# 6. stock_levels (no PK; transactional replace per (warehouse_id, Budapest date))
SQL_DELETE_STOCK_LEVELS_SLICE = """
DELETE FROM fruitsys.stock_levels
WHERE warehouse_id = %s AND (at AT TIME ZONE 'Europe/Budapest')::date = %s
"""

SQL_INSERT_STOCK_LEVEL = """
INSERT INTO fruitsys.stock_levels (
    warehouse_id, at, ingredient_id, ingredient_name,
    group_name, unit, qty, fifo_price, last_price, value, vat_rate
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

SQL_GET_EXISTING_SNAPSHOT_DATES = """
SELECT DISTINCT snapshot_date
FROM fruitsys.daily_stock_snapshots
WHERE snapshot_date BETWEEN %s AND %s
ORDER BY snapshot_date ASC
"""

# Real deployed 012 table: PK (snapshot_date, warehouse_id, ingredient_name)
SQL_UPSERT_DAILY_STOCK_SNAPSHOT = """
INSERT INTO fruitsys.daily_stock_snapshots (
    snapshot_date, warehouse_id, ingredient_id, ingredient_name,
    group_name, unit, qty, fifo_price, last_price, value, vat_rate
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (snapshot_date, warehouse_id, ingredient_name) DO UPDATE SET
    ingredient_id = EXCLUDED.ingredient_id,
    group_name = EXCLUDED.group_name,
    unit = EXCLUDED.unit,
    qty = EXCLUDED.qty,
    fifo_price = EXCLUDED.fifo_price,
    last_price = EXCLUDED.last_price,
    value = EXCLUDED.value,
    vat_rate = EXCLUDED.vat_rate
WHERE (
    fruitsys.daily_stock_snapshots.ingredient_id,
    fruitsys.daily_stock_snapshots.group_name,
    fruitsys.daily_stock_snapshots.unit,
    fruitsys.daily_stock_snapshots.qty,
    fruitsys.daily_stock_snapshots.fifo_price,
    fruitsys.daily_stock_snapshots.last_price,
    fruitsys.daily_stock_snapshots.value,
    fruitsys.daily_stock_snapshots.vat_rate
) IS DISTINCT FROM (
    EXCLUDED.ingredient_id,
    EXCLUDED.group_name,
    EXCLUDED.unit,
    EXCLUDED.qty,
    EXCLUDED.fifo_price,
    EXCLUDED.last_price,
    EXCLUDED.value,
    EXCLUDED.vat_rate
)
"""

# 7. workdays (no PK; transactional keyed check + replace per (restaurant_id, id))
SQL_SELECT_WORKDAY = """
SELECT opened_at, closed_at
FROM fruitsys.workdays
WHERE restaurant_id = %s AND id = %s
"""

SQL_DELETE_WORKDAY = """
DELETE FROM fruitsys.workdays WHERE restaurant_id = %s AND id = %s
"""

SQL_INSERT_WORKDAY = """
INSERT INTO fruitsys.workdays (restaurant_id, id, opened_at, closed_at)
VALUES (%s, %s, %s, %s)
"""

SQL_GET_UNCLOSED_WORKDAYS = """
SELECT restaurant_id, id, opened_at, closed_at
FROM fruitsys.workdays
WHERE closed_at IS NULL AND (opened_at AT TIME ZONE 'Europe/Budapest')::date >= %s
ORDER BY opened_at ASC, restaurant_id ASC, id ASC
"""

# 8. recipe_lines (current active snapshot per restaurant_id) + optional SCD2 recipe_versions
SQL_DELETE_RECIPE_LINES_BY_RESTAURANT = """
DELETE FROM fruitsys.recipe_lines WHERE restaurant_id = %s
"""

SQL_INSERT_RECIPE_LINE = """
INSERT INTO fruitsys.recipe_lines (
    restaurant_id, product_id, product_name, category, kind,
    ingredient_id, ingredient_name, unit, qty, recipe_qty,
    sale_price, cost_net, cost_gross
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

SQL_GET_ACTIVE_RECIPE_VERSIONS = """
SELECT id, restaurant_id, product_id, kind, ingredient_id, qty, effective_from, payload_hash
FROM fruitsys.recipe_versions
WHERE restaurant_id = %s AND effective_to IS NULL
"""

SQL_CLOSE_RECIPE_VERSION = """
UPDATE fruitsys.recipe_versions
SET effective_to = %s
WHERE id = %s AND effective_to IS NULL
"""

SQL_UPDATE_RECIPE_VERSION_SAME_DAY = """
UPDATE fruitsys.recipe_versions
SET qty = %s,
    recipe_qty = %s,
    sale_price = %s,
    cost_net = %s,
    cost_gross = %s,
    payload_hash = %s
WHERE id = %s AND effective_to IS NULL AND payload_hash IS DISTINCT FROM %s
"""

SQL_INSERT_RECIPE_VERSION = """
INSERT INTO fruitsys.recipe_versions (
    restaurant_id, product_id, product_name, category, kind,
    ingredient_id, ingredient_name, unit, qty, recipe_qty,
    sale_price, cost_net, cost_gross, effective_from, effective_to, payload_hash
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, NULL, %s)
"""

# 9. vat
SQL_DELETE_VAT = "DELETE FROM fruitsys.vat"
SQL_INSERT_VAT = "INSERT INTO fruitsys.vat (id, name, rate, rate_takeaway) VALUES (%s, %s, %s, %s)"

# 10. warehouses
SQL_DELETE_WAREHOUSES = "DELETE FROM fruitsys.warehouses"
SQL_INSERT_WAREHOUSE = "INSERT INTO fruitsys.warehouses (id, name, address, type, active) VALUES (%s, %s, %s, %s, %s)"

# 11. ingredient_groups
SQL_DELETE_INGREDIENT_GROUPS = "DELETE FROM fruitsys.ingredient_groups"
SQL_INSERT_INGREDIENT_GROUP = "INSERT INTO fruitsys.ingredient_groups (id, name, parent_id, vat_id) VALUES (%s, %s, %s, %s)"

# 12. ingredient_barcodes
SQL_DELETE_INGREDIENT_BARCODES = "DELETE FROM fruitsys.ingredient_barcodes"
SQL_INSERT_INGREDIENT_BARCODE = "INSERT INTO fruitsys.ingredient_barcodes (ingredient_id, barcode, unit_id, unit_name) VALUES (%s, %s, %s, %s)"

# 13. suppliers
SQL_DELETE_SUPPLIERS = "DELETE FROM fruitsys.suppliers"
SQL_INSERT_SUPPLIER = """
INSERT INTO fruitsys.suppliers (id, name, tax_no, address, email, phone, contact, default_warehouse_id)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
"""

# 14. supplier_items
SQL_DELETE_SUPPLIER_ITEMS = "DELETE FROM fruitsys.supplier_items"
SQL_INSERT_SUPPLIER_ITEM = "INSERT INTO fruitsys.supplier_items (supplier_name, ingredient_name) VALUES (%s, %s)"

# 15. units (scoped by restaurant_id)
SQL_DELETE_UNITS = "DELETE FROM fruitsys.units WHERE restaurant_id = %s"
SQL_INSERT_UNIT = """
INSERT INTO fruitsys.units (restaurant_id, id, name, base_id, base_name, factor, sub_count)
VALUES (%s, %s, %s, %s, %s, %s, %s)
"""

# 16. reorder_levels (scoped by restaurant_id)
SQL_DELETE_REORDER_LEVELS = "DELETE FROM fruitsys.reorder_levels WHERE restaurant_id = %s"
SQL_INSERT_REORDER_LEVEL = """
INSERT INTO fruitsys.reorder_levels (restaurant_id, ingredient_id, name, unit, level_base, per_warehouse)
VALUES (%s, %s, %s, %s, %s, %s)
"""

# 17. product_categories (scoped by restaurant_id)
SQL_DELETE_PRODUCT_CATEGORIES = "DELETE FROM fruitsys.product_categories WHERE restaurant_id = %s"
SQL_INSERT_PRODUCT_CATEGORY = """
INSERT INTO fruitsys.product_categories (restaurant_id, id, name, vat_id)
VALUES (%s, %s, %s, %s)
"""

# 18. products (scoped by restaurant_id)
SQL_DELETE_PRODUCTS = "DELETE FROM fruitsys.products WHERE restaurant_id = %s"
SQL_INSERT_PRODUCT = """
INSERT INTO fruitsys.products (
    restaurant_id, id, name, category, vat_name, unit, price,
    inactive, barcode, ntak_category, has_recipe
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""

# 19. product_prices (scoped by restaurant_id)
SQL_DELETE_PRODUCT_PRICES = "DELETE FROM fruitsys.product_prices WHERE restaurant_id = %s"
SQL_INSERT_PRODUCT_PRICE = """
INSERT INTO fruitsys.product_prices (restaurant_id, product_unit_id, name, category, prices)
VALUES (%s, %s, %s, %s, %s)
"""

# 20. modifier_groups (scoped by restaurant_id)
SQL_DELETE_MODIFIER_GROUPS = "DELETE FROM fruitsys.modifier_groups WHERE restaurant_id = %s"
SQL_INSERT_MODIFIER_GROUP = """
INSERT INTO fruitsys.modifier_groups (restaurant_id, id, name, min_qty, max_qty)
VALUES (%s, %s, %s, %s, %s)
"""

# 21. modifiers (scoped by restaurant_id)
SQL_DELETE_MODIFIERS = "DELETE FROM fruitsys.modifiers WHERE restaurant_id = %s"
SQL_INSERT_MODIFIER = """
INSERT INTO fruitsys.modifiers (restaurant_id, id, name, surcharge)
VALUES (%s, %s, %s, %s)
"""

# 22. purchase_prices (global daily snapshot)
SQL_DELETE_PURCHASE_PRICES = "DELETE FROM fruitsys.purchase_prices"
SQL_INSERT_PURCHASE_PRICE = """
INSERT INTO fruitsys.purchase_prices (ingredient_name, unit_name, group_name, last_price, book_price, vat)
VALUES (%s, %s, %s, %s, %s, %s)
"""

# 23. cost_calc (scoped by restaurant_id and kind)
SQL_DELETE_COST_CALC = "DELETE FROM fruitsys.cost_calc WHERE restaurant_id = %s AND kind = %s"
SQL_INSERT_COST_CALC = """
INSERT INTO fruitsys.cost_calc (
    restaurant_id, kind, product_id, name, category, unit,
    price, cost_net, cost_gross, cost_pct, inactive
)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
"""


# ============================================================================
# Read-only Watermark Bootstrap Queries (`--init-watermarks-from-db`)
# Seeds native `sync_ops.sync_watermarks(source, entity, watermark timestamptz, last_id bigint)`
# with one clean row per scope key & terminal prefix!
# ============================================================================

SQL_BOOTSTRAP_RECEIPT_TERMINALS = """
SELECT etterem,
       (szamlakid / 100000000)::bigint AS terminal_prefix,
       MAX(szamlakid) AS max_szamlakid,
       MAX(datum AT TIME ZONE 'Europe/Budapest') AS max_datum_tz,
       COUNT(*) AS row_count
FROM fruitsys_raw.receipts
GROUP BY etterem, (szamlakid / 100000000)::bigint
ORDER BY etterem, terminal_prefix
"""

SQL_BOOTSTRAP_RECEIPT_LATEST_BY_DATUM = """
SELECT DISTINCT ON (etterem)
       etterem, szamlakid, munkanapid, (datum AT TIME ZONE 'Europe/Budapest') AS datum_tz
FROM fruitsys_raw.receipts
WHERE datum IS NOT NULL
ORDER BY etterem, datum DESC, szamlakid DESC
"""

SQL_BOOTSTRAP_WORKDAYS_CLOSED = """
SELECT restaurant_id,
       (id / 100000000)::bigint AS terminal_prefix,
       MAX(id) AS max_munkanapid,
       MAX(closed_at) AS max_closed_at,
       COUNT(*) AS row_count
FROM fruitsys.workdays
WHERE closed_at IS NOT NULL
GROUP BY restaurant_id, (id / 100000000)::bigint
ORDER BY restaurant_id, terminal_prefix
"""

SQL_BOOTSTRAP_WORKDAYS_LATEST_CLOSED = """
SELECT DISTINCT ON (restaurant_id)
       restaurant_id, id, opened_at, closed_at
FROM fruitsys.workdays
WHERE closed_at IS NOT NULL
ORDER BY restaurant_id, closed_at DESC, opened_at DESC, id DESC
"""

SQL_BOOTSTRAP_STOCK_DOCS = """
SELECT MAX(id) AS max_id, MAX(at) AS max_at, COUNT(*) AS row_count
FROM fruitsys.stock_docs
"""

SQL_BOOTSTRAP_STOCK_LEVELS = """
SELECT MAX(at) AS max_at, COUNT(DISTINCT warehouse_id) AS warehouse_count, COUNT(*) AS row_count
FROM fruitsys.stock_levels
"""


def compute_scd2_close_date(effective_from: date, run_date: date) -> date:
    """Compute effective_to satisfying CHECK (effective_to > effective_from)."""
    candidate = run_date - timedelta(days=1)
    if candidate > effective_from:
        return candidate
    if run_date > effective_from:
        return run_date
    return effective_from + timedelta(days=1)


def _as_aware_budapest(val: Any) -> datetime | None:
    if val is None:
        return None
    if isinstance(val, datetime):
        return val if val.tzinfo is not None else val.replace(tzinfo=BUDAPEST_TZ)
    if isinstance(val, date):
        return datetime(val.year, val.month, val.day, 0, 0, 0, tzinfo=BUDAPEST_TZ)
    return None


def build_bootstrap_watermarks(
    *,
    receipt_terminals: list[tuple[Any, ...]],
    receipt_latest: list[tuple[Any, ...]],
    workdays_closed: list[tuple[Any, ...]],
    workdays_latest_closed: list[tuple[Any, ...]],
    stock_docs_row: tuple[Any, ...] | None,
    stock_levels_row: tuple[Any, ...] | None,
    source: str = "fruitsys",
) -> tuple[list[Watermark], dict[str, int]]:
    """Build native `(source, entity, watermark timestamptz, last_id bigint)` watermark rows
    with separate per-terminal-prefix keys so high-prefix legacy terminals never mask active IDs.
    """
    watermarks: list[Watermark] = []
    counts: dict[str, int] = {}

    per_rest_receipt_total: dict[int, int] = {}
    for row in receipt_terminals:
        rid = int(row[0])
        prefix = int(row[1])
        max_id = int(row[2])
        max_dt = _as_aware_budapest(row[3])
        cnt = int(row[4])
        per_rest_receipt_total[rid] = per_rest_receipt_total.get(rid, 0) + cnt
        entity = f"receipts:etterem={rid}:prefix={prefix}"
        watermarks.append(Watermark(source=source, entity=entity, watermark=max_dt, last_id=max_id))
        counts[entity] = cnt

    for row in receipt_latest:
        rid = int(row[0])
        latest_id = int(row[1])
        latest_dt = _as_aware_budapest(row[3])
        entity = f"receipts:etterem={rid}"
        watermarks.append(Watermark(source=source, entity=entity, watermark=latest_dt, last_id=latest_id))
        counts[entity] = per_rest_receipt_total.get(rid, 0)

    per_rest_wd_total: dict[int, int] = {}
    for row in workdays_closed:
        rid = int(row[0])
        prefix = int(row[1])
        max_wd_id = int(row[2])
        max_closed = _as_aware_budapest(row[3])
        cnt = int(row[4])
        per_rest_wd_total[rid] = per_rest_wd_total.get(rid, 0) + cnt
        entity = f"workdays:etterem={rid}:prefix={prefix}"
        watermarks.append(Watermark(source=source, entity=entity, watermark=max_closed, last_id=max_wd_id))
        counts[entity] = cnt

    for row in workdays_latest_closed:
        rid = int(row[0])
        last_closed_id = int(row[1])
        last_closed_at = _as_aware_budapest(row[3]) or _as_aware_budapest(row[2])
        entity = f"workdays:etterem={rid}"
        watermarks.append(
            Watermark(source=source, entity=entity, watermark=last_closed_at, last_id=last_closed_id)
        )
        counts[entity] = per_rest_wd_total.get(rid, 0)

    if stock_docs_row and (stock_docs_row[0] is not None or stock_docs_row[1] is not None):
        max_id = int(stock_docs_row[0]) if stock_docs_row[0] is not None else None
        max_at = _as_aware_budapest(stock_docs_row[1])
        watermarks.append(Watermark(source=source, entity="stock_docs", watermark=max_at, last_id=max_id))
        counts["stock_docs"] = int(stock_docs_row[2] or 0)

    if stock_levels_row and stock_levels_row[0] is not None:
        max_at = _as_aware_budapest(stock_levels_row[0])
        row_cnt = int(stock_levels_row[2] or 0)
        watermarks.append(Watermark(source=source, entity="stock_levels", watermark=max_at, last_id=row_cnt))
        counts["stock_levels"] = row_cnt

    watermarks.sort(key=lambda w: w.entity)
    return watermarks, counts


def deduplicate_stock_snapshots(
    records: list[DailyStockSnapshotRecord],
) -> list[DailyStockSnapshotRecord]:
    """Deduplicate records by PK `(snapshot_date, fs_warehouse_id, ingredient_name)` keeping last
    so Postgres `ON CONFLICT DO UPDATE` never attempts to affect the same row twice in one batch.
    """
    deduped: dict[tuple[date, int, str], DailyStockSnapshotRecord] = {}
    for rec in records:
        key = (rec.snapshot_date, rec.fs_warehouse_id, rec.pk_ingredient_name)
        deduped[key] = rec
    return list(deduped.values())


class PostgresStore:
    """psycopg v3 repository strictly aligned with real `order-app-db` + deployed `012` DDL."""

    def __init__(self, conn: Any) -> None:
        self._conn = conn
        self._optional_tables_cache: dict[str, bool] = {}

    @classmethod
    def connect(cls, database_url: str) -> PostgresStore:
        conn = psycopg.connect(database_url, autocommit=False)
        return cls(conn)

    def close(self) -> None:
        self._conn.close()

    def _exec(self, cur: Any, sql: str, params: tuple[Any, ...] = ()) -> None:
        assert_allowed_sql(sql)
        cur.execute(sql, params)

    def _optional_table_exists(self, cur: Any, fq_table: str) -> bool:
        if fq_table in self._optional_tables_cache:
            return self._optional_tables_cache[fq_table]
        schema = fq_table.split(".", 1)[0].lower()
        if schema not in ALLOWED_SCHEMAS:
            raise ForbiddenSchemaError(f"Forbidden schema check: {fq_table}")
        cur.execute("SELECT to_regclass(%s)", (fq_table,))
        row = cur.fetchone()
        exists = bool(row and row[0] is not None)
        self._optional_tables_cache[fq_table] = exists
        return exists

    # ------------------------------------------------------------------
    # sync_ops orchestration (REAL deployed 012_sync_ops_and_analytics.sql)
    # ------------------------------------------------------------------
    def start_sync_run(
        self,
        *,
        kind: str,
        note: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> int:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_START_SYNC_RUN, (kind, note, Jsonb(detail or {})))
            run_id = int(cur.fetchone()[0])
        self._conn.commit()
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
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_FINISH_SYNC_RUN,
                (status, rows_in, rows_out, note, Jsonb(detail or {}), run_id),
            )
        self._conn.commit()

    def start_sync_step(self, *, run_id: int, step: str) -> int:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_START_SYNC_STEP, (run_id, step))
            step_id = int(cur.fetchone()[0])
        self._conn.commit()
        return step_id

    def finish_sync_step(
        self,
        step_id: int,
        *,
        status: str,
        rows: int,
        note: str | None = None,
    ) -> None:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_FINISH_SYNC_STEP, (status, rows, note, step_id))
        self._conn.commit()

    def get_watermark(self, *, source: str, entity: str) -> Watermark | None:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_GET_WATERMARK, (source, entity))
            row = cur.fetchone()
        if not row:
            return None
        return Watermark(
            source=str(row[0]),
            entity=str(row[1]),
            watermark=_as_aware_budapest(row[2]),
            last_id=int(row[3]) if row[3] is not None else None,
        )

    def get_watermarks_by_prefix(self, *, source: str, prefix: str) -> dict[str, Watermark]:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_GET_WATERMARKS_BY_PREFIX, (source, f"{prefix}%"))
            rows = cur.fetchall()
        out: dict[str, Watermark] = {}
        for row in rows:
            ent = str(row[1])
            out[ent] = Watermark(
                source=str(row[0]),
                entity=ent,
                watermark=_as_aware_budapest(row[2]),
                last_id=int(row[3]) if row[3] is not None else None,
            )
        return out

    def upsert_watermark(
        self,
        *,
        source: str,
        entity: str,
        watermark: datetime | None,
        last_id: int | None = None,
    ) -> None:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_UPSERT_WATERMARK, (source, entity, watermark, last_id))
        self._conn.commit()

    def bootstrap_watermarks_from_db(
        self,
        *,
        source: str = "fruitsys",
        dry_run: bool = False,
    ) -> WatermarkBootstrapResult:
        """Read-only inspect `fruitsys_raw.receipts`, `fruitsys.workdays`, `fruitsys.stock_docs`,
        and `fruitsys.stock_levels` and idempotently seed native `sync_ops.sync_watermarks`.
        """
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_BOOTSTRAP_RECEIPT_TERMINALS)
            receipt_terminals = cur.fetchall()
            self._exec(cur, SQL_BOOTSTRAP_RECEIPT_LATEST_BY_DATUM)
            receipt_latest = cur.fetchall()
            self._exec(cur, SQL_BOOTSTRAP_WORKDAYS_CLOSED)
            workdays_closed = cur.fetchall()
            self._exec(cur, SQL_BOOTSTRAP_WORKDAYS_LATEST_CLOSED)
            workdays_latest_closed = cur.fetchall()
            self._exec(cur, SQL_BOOTSTRAP_STOCK_DOCS)
            stock_docs_row = cur.fetchone()
            self._exec(cur, SQL_BOOTSTRAP_STOCK_LEVELS)
            stock_levels_row = cur.fetchone()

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
            with self._conn.cursor() as cur:
                for wm in watermarks:
                    self._exec(
                        cur,
                        SQL_UPSERT_WATERMARK,
                        (wm.source, wm.entity, wm.watermark, wm.last_id),
                    )
            self._conn.commit()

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
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_INSERT_SYNC_ERROR,
                (
                    run_id,
                    source,
                    entity,
                    ref,
                    message,
                    Jsonb(payload) if payload is not None else None,
                ),
            )
        self._conn.commit()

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
        db_severity = severity if severity in {"P0", "P1", "P2"} else "P2"
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_INSERT_DQ_FLAG,
                (
                    db_severity,
                    kind,
                    entity_type,
                    entity_ref,
                    warehouse_id,
                    restaurant_id,
                    business_date,
                    label,
                    Jsonb(detail or {}),
                    value,
                ),
            )
        self._conn.commit()

    def get_external_pos_warehouses(self) -> set[int]:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_SELECT_EXTERNAL_POS_LOCATIONS)
            rows = cur.fetchall()
        return {int(r[0]) for r in rows if r and r[0] is not None}

    # ------------------------------------------------------------------
    # fruitsys_raw.pages (skip write when content unchanged!)
    # ------------------------------------------------------------------
    def upsert_raw_page(
        self,
        *,
        source: str,
        params: dict[str, Any],
        rows: list[Any],
        part: int = 0,
        headers: Any = None,
    ) -> bool:
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_UPSERT_RAW_PAGE,
                (
                    source,
                    Jsonb(params),
                    part,
                    Jsonb(headers) if headers is not None else None,
                    Jsonb(rows),
                ),
            )
            changed = cur.rowcount > 0
        self._conn.commit()
        return changed

    # ------------------------------------------------------------------
    # Master tables (all 14 master endpoints + restaurants -> real fruitsys.*)
    # ------------------------------------------------------------------
    def ensure_default_restaurants(self) -> int:
        upserted = 0
        with self._conn.cursor() as cur:
            for rid, name in DEFAULT_RESTAURANTS.items():
                self._exec(cur, SQL_UPSERT_RESTAURANT, (rid, name))
                if cur.rowcount > 0:
                    upserted += 1
        self._conn.commit()
        return upserted

    def upsert_master_rows(
        self,
        *,
        endpoint_name: str,
        scope_key: str,
        rows: list[dict[str, Any]],
        fs_restaurant_id: int | None = None,
        changed_raw_page: bool = True,
    ) -> UpsertStats:
        if endpoint_name == "alapanyag_query":
            return self._upsert_ingredients(rows)

        if not changed_raw_page:
            return UpsertStats(upserted=0, skipped=len(rows))

        with self._conn.cursor() as cur:
            if endpoint_name == "afa_query":
                self._exec(cur, SQL_DELETE_VAT)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_VAT,
                        (
                            parse_int(r.get("afaid") or r.get("id")),
                            r.get("afanev") or r.get("nev") or r.get("name"),
                            parse_hu_decimal(r.get("afaszazalek") or r.get("rate")),
                            parse_hu_decimal(r.get("elviteles_afa") or r.get("rate_takeaway")),
                        ),
                    )
            elif endpoint_name == "raktarak":
                self._exec(cur, SQL_DELETE_WAREHOUSES)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_WAREHOUSE,
                        (
                            parse_int(r.get("raktarid") or r.get("id")),
                            r.get("raktarnev") or r.get("nev") or r.get("name"),
                            r.get("cim") or r.get("address"),
                            str(r.get("tipus") or r.get("type") or "") or None,
                            str(r.get("aktiv") or r.get("active") or "") or None,
                        ),
                    )
            elif endpoint_name == "alapanyagcsoportok":
                self._exec(cur, SQL_DELETE_INGREDIENT_GROUPS)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_INGREDIENT_GROUP,
                        (
                            parse_int(r.get("csoportid") or r.get("id")),
                            r.get("csoportnev") or r.get("nev") or r.get("name"),
                            parse_int(r.get("szuloid") or r.get("parent_id")),
                            parse_int(r.get("afaid") or r.get("vat_id")),
                        ),
                    )
            elif endpoint_name == "alapanyag_vonalkod_query":
                self._exec(cur, SQL_DELETE_INGREDIENT_BARCODES)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_INGREDIENT_BARCODE,
                        (
                            parse_int(r.get("alapanyagid") or r.get("ingredient_id")),
                            r.get("vonalkod") or r.get("barcode"),
                            parse_int(r.get("kiszerelesid") or r.get("unit_id")),
                            r.get("kiszerelesnev") or r.get("unit_name"),
                        ),
                    )
            elif endpoint_name == "szallitok":
                self._exec(cur, SQL_DELETE_SUPPLIERS)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_SUPPLIER,
                        (
                            parse_int(r.get("partnerid") or r.get("szallitoid") or r.get("id")),
                            r.get("partnernev") or r.get("nev") or r.get("name"),
                            r.get("adoszam") or r.get("tax_no"),
                            r.get("cim") or r.get("address"),
                            r.get("email"),
                            r.get("telefon") or r.get("phone"),
                            r.get("kapcsolattarto") or r.get("contact"),
                            parse_int(r.get("alapraktarid") or r.get("default_warehouse_id")),
                        ),
                    )
            elif endpoint_name == "partneralapanyagmaster":
                self._exec(cur, SQL_DELETE_SUPPLIER_ITEMS)
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_SUPPLIER_ITEM,
                        (
                            r.get("partnernev") or r.get("supplier_name"),
                            r.get("alapanyagnev") or r.get("ingredient_name"),
                        ),
                    )
            elif endpoint_name == "kiszereles_query" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_UNITS, (fs_restaurant_id,))
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_UNIT,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("kiszerelesid") or r.get("id")),
                            r.get("kiszerelesnev") or r.get("nev") or r.get("name"),
                            parse_int(r.get("alapkiszerelesid") or r.get("base_id")),
                            r.get("alapkiszerelesnev") or r.get("base_name"),
                            parse_hu_decimal(r.get("szorzo") or r.get("factor")),
                            parse_hu_decimal(r.get("alkiszerelesdb") or r.get("sub_count")),
                        ),
                    )
            elif endpoint_name == "rendelesi_szint_master" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_REORDER_LEVELS, (fs_restaurant_id,))
                for r in rows:
                    known = {"alapanyagid", "ingredient_id", "alapanyagnev", "nev", "name", "me", "unit", "alapszint", "level_base"}
                    per_wh = {k: v for k, v in r.items() if k not in known}
                    self._exec(
                        cur,
                        SQL_INSERT_REORDER_LEVEL,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("alapanyagid") or r.get("ingredient_id")),
                            r.get("alapanyagnev") or r.get("nev") or r.get("name"),
                            r.get("me") or r.get("unit"),
                            parse_hu_decimal(r.get("alapszint") or r.get("level_base")),
                            Jsonb(per_wh) if per_wh else None,
                        ),
                    )
            elif endpoint_name == "termekkategoria_master" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_PRODUCT_CATEGORIES, (fs_restaurant_id,))
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_PRODUCT_CATEGORY,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("kategoriaid") or r.get("id")),
                            r.get("kategorianev") or r.get("nev") or r.get("name"),
                            parse_int(r.get("afa_id") or r.get("vat_id")),
                        ),
                    )
            elif endpoint_name == "termek_query" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_PRODUCTS, (fs_restaurant_id,))
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_PRODUCT,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("termekid") or r.get("id")),
                            r.get("nev") or r.get("termeknev") or r.get("name"),
                            r.get("kategoria") or r.get("kategorianev") or r.get("category"),
                            r.get("afanev") or r.get("vat_name"),
                            r.get("kiszerelesnev") or r.get("me") or r.get("unit"),
                            parse_hu_decimal(r.get("ar") or r.get("price")),
                            parse_bool(r.get("inaktiv") or r.get("inactive"), default=False),
                            r.get("vonalkod") or r.get("barcode"),
                            r.get("ntak") or r.get("ntak_category"),
                            parse_bool(r.get("vanrecept") or r.get("has_recipe"), default=False),
                        ),
                    )
            elif endpoint_name == "termekar_query" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_PRODUCT_PRICES, (fs_restaurant_id,))
                for r in rows:
                    known = {"termekkiszerelesid", "product_unit_id", "nev", "name", "kategoria", "category"}
                    prices_map = {k: v for k, v in r.items() if k not in known}
                    self._exec(
                        cur,
                        SQL_INSERT_PRODUCT_PRICE,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("termekkiszerelesid") or r.get("product_unit_id") or r.get("id")),
                            r.get("nev") or r.get("termeknev") or r.get("name"),
                            r.get("kategoria") or r.get("kategorianev") or r.get("category"),
                            Jsonb(prices_map) if prices_map else None,
                        ),
                    )
            elif endpoint_name == "modositocsop_query" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_MODIFIER_GROUPS, (fs_restaurant_id,))
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_MODIFIER_GROUP,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("modcsoportid") or r.get("id")),
                            r.get("modcsoportnev") or r.get("nev") or r.get("name"),
                            parse_int(r.get("mindarab") or r.get("min_qty")),
                            parse_int(r.get("maxdarab") or r.get("max_qty")),
                        ),
                    )
            elif endpoint_name == "modosito_query" and fs_restaurant_id is not None:
                self._exec(cur, SQL_DELETE_MODIFIERS, (fs_restaurant_id,))
                for r in rows:
                    self._exec(
                        cur,
                        SQL_INSERT_MODIFIER,
                        (
                            fs_restaurant_id,
                            parse_int(r.get("modositoid") or r.get("id")),
                            r.get("modositonev") or r.get("nev") or r.get("name"),
                            parse_hu_decimal(r.get("felar") or r.get("surcharge")),
                        ),
                    )
        self._conn.commit()
        return UpsertStats(upserted=len(rows), skipped=0)

    def _upsert_ingredients(self, rows: list[dict[str, Any]]) -> UpsertStats:
        upserted = skipped = 0
        with self._conn.cursor() as cur:
            for r in rows:
                ing_id = parse_int(r.get("alapanyagid") or r.get("id"))
                if ing_id is None:
                    skipped += 1
                    continue
                self._exec(
                    cur,
                    SQL_UPSERT_INGREDIENT,
                    (
                        ing_id,
                        r.get("nev") or r.get("alapanyagnev") or r.get("name"),
                        r.get("cikkszam") or r.get("sku"),
                        r.get("csoportnev") or r.get("group_name"),
                        parse_int(r.get("afaid") or r.get("vat_id")),
                        r.get("afanev") or r.get("vat_name"),
                        parse_int(r.get("tipus") or r.get("type")),
                        r.get("kiszerelesnev") or r.get("me") or r.get("base_unit"),
                        parse_bool(r.get("vanrecept") or r.get("has_recipe"), default=False),
                    ),
                )
                if cur.rowcount > 0:
                    upserted += 1
                else:
                    skipped += 1
        self._conn.commit()
        return UpsertStats(upserted=upserted, skipped=skipped)

    # ------------------------------------------------------------------
    # Daily Snapshots: purchase_prices, cost_calc, daily_stock_snapshots + stock_levels
    # ------------------------------------------------------------------
    def upsert_purchase_prices(
        self,
        rows: list[dict[str, Any]],
        *,
        changed_raw_page: bool = True,
    ) -> UpsertStats:
        if not changed_raw_page:
            return UpsertStats(upserted=0, skipped=len(rows))
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_DELETE_PURCHASE_PRICES)
            for r in rows:
                self._exec(
                    cur,
                    SQL_INSERT_PURCHASE_PRICE,
                    (
                        r.get("alapanyagnev") or r.get("ingredient_name") or r.get("nev"),
                        r.get("kiszerelesnev") or r.get("me") or r.get("unit_name"),
                        r.get("csoportnev") or r.get("group_name"),
                        parse_hu_decimal(r.get("utolsoar") or r.get("last_price")),
                        parse_hu_decimal(r.get("konyvelesiar") or r.get("book_price") or r.get("atlagar")),
                        r.get("afa") or r.get("vat"),
                    ),
                )
        self._conn.commit()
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
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_DELETE_COST_CALC, (fs_restaurant_id, kind))
            for r in rows:
                self._exec(
                    cur,
                    SQL_INSERT_COST_CALC,
                    (
                        fs_restaurant_id,
                        kind,
                        parse_int(r.get("termekid") or r.get("product_id") or r.get("id")),
                        r.get("nev") or r.get("termeknev") or r.get("name"),
                        r.get("kategoria") or r.get("kategorianev") or r.get("category"),
                        r.get("kiszerelesnev") or r.get("me") or r.get("unit"),
                        parse_hu_decimal(r.get("ar") or r.get("price")),
                        parse_hu_decimal(r.get("netto_koltseg") or r.get("cost_net") or r.get("netto")),
                        parse_hu_decimal(r.get("brutto_koltseg") or r.get("cost_gross") or r.get("brutto")),
                        parse_hu_decimal(r.get("koltseg_szazalek") or r.get("cost_pct") or r.get("elabe")),
                        parse_bool(r.get("inaktiv") or r.get("inactive"), default=False),
                    ),
                )
        self._conn.commit()
        return UpsertStats(upserted=len(rows), skipped=0)

    def get_existing_snapshot_dates(
        self, *, start_date: date, end_date: date
    ) -> set[date]:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_GET_EXISTING_SNAPSHOT_DATES, (start_date, end_date))
            rows = cur.fetchall()
        dates: set[date] = set()
        for r in rows:
            if r and r[0] is not None:
                d = r[0] if isinstance(r[0], date) and not isinstance(r[0], datetime) else parse_date(r[0])
                if d is not None:
                    dates.add(d)
        return dates

    def upsert_daily_stock_snapshots(
        self,
        records: list[DailyStockSnapshotRecord],
        *,
        update_stock_levels: bool = True,
    ) -> UpsertStats:
        """Upsert deduplicated snapshots directly into deployed `fruitsys.daily_stock_snapshots`
        (PK `(snapshot_date, warehouse_id, ingredient_name)`, feeding `analytics.mv_stock_valuation`)
        and, when `update_stock_levels=True` (latest date only), refresh `fruitsys.stock_levels`.
        """
        if not records:
            return UpsertStats(upserted=0, skipped=0)

        deduped = deduplicate_stock_snapshots(records)
        by_slice: dict[tuple[int, date], list[DailyStockSnapshotRecord]] = {}
        for rec in deduped:
            by_slice.setdefault((rec.fs_warehouse_id, rec.snapshot_date), []).append(rec)

        upserted = skipped = 0
        with self._conn.cursor() as cur:
            for (wh_id, snap_date), slice_recs in by_slice.items():
                if update_stock_levels:
                    self._exec(cur, SQL_DELETE_STOCK_LEVELS_SLICE, (wh_id, snap_date))
                for rec in slice_recs:
                    ing_name = rec.pk_ingredient_name
                    self._exec(
                        cur,
                        SQL_UPSERT_DAILY_STOCK_SNAPSHOT,
                        (
                            rec.snapshot_date,
                            rec.fs_warehouse_id,
                            rec.fs_ingredient_id,
                            ing_name,
                            rec.group_name,
                            rec.unit_code,
                            rec.book_qty,
                            rec.fifo_unit_cost,
                            rec.last_unit_cost,
                            rec.effective_value,
                            rec.vat_rate,
                        ),
                    )
                    if cur.rowcount > 0:
                        upserted += 1
                    else:
                        skipped += 1
                    if update_stock_levels:
                        self._exec(
                            cur,
                            SQL_INSERT_STOCK_LEVEL,
                            (
                                rec.fs_warehouse_id,
                                rec.at,
                                rec.fs_ingredient_id,
                                ing_name,
                                rec.group_name,
                                rec.unit_code,
                                rec.book_qty,
                                rec.fifo_unit_cost,
                                rec.last_unit_cost,
                                rec.effective_value,
                                rec.vat_rate,
                            ),
                        )
        self._conn.commit()
        return UpsertStats(upserted=upserted, skipped=skipped)

    # ------------------------------------------------------------------
    # Recipes: current `fruitsys.recipe_lines` + optional SCD2 `fruitsys.recipe_versions`
    # ------------------------------------------------------------------
    def apply_recipe_scd2(
        self,
        *,
        fs_restaurant_id: int,
        run_date: date,
        incoming: list[RecipeLineRecord],
    ) -> SCD2Stats:
        inserted = closed = updated_same_day = skipped = 0
        incoming_map = {r.business_key: r for r in incoming}

        with self._conn.cursor() as cur:
            has_scd2 = self._optional_table_exists(cur, "fruitsys.recipe_versions")
            changed_any = not has_scd2

            if has_scd2:
                self._exec(cur, SQL_GET_ACTIVE_RECIPE_VERSIONS, (fs_restaurant_id,))
                existing_rows = cur.fetchall()
                existing_map: dict[tuple[int, int, str, int], ActiveRecipeRow] = {}
                for r in existing_rows:
                    rec_row = ActiveRecipeRow(
                        row_id=r[0],
                        restaurant_id=int(r[1]),
                        fs_product_id=int(r[2]),
                        kind=str(r[3]),
                        fs_ingredient_id=int(r[4]),
                        qty=Decimal(str(r[5])),
                        effective_from=r[6],
                        payload_hash=str(r[7] or ""),
                    )
                    existing_map[rec_row.component_key] = rec_row

                for key, old in existing_map.items():
                    if key not in incoming_map:
                        eff_to = compute_scd2_close_date(old.effective_from, run_date)
                        self._exec(cur, SQL_CLOSE_RECIPE_VERSION, (eff_to, old.row_id))
                        closed += 1
                        changed_any = True

                for key, rec in incoming_map.items():
                    old = existing_map.get(key)
                    ing_id = rec.fs_ingredient_id if rec.fs_ingredient_id is not None else (rec.fs_component_product_id or 0)
                    if old is None:
                        self._exec(
                            cur,
                            SQL_INSERT_RECIPE_VERSION,
                            (
                                rec.fs_restaurant_id,
                                rec.fs_product_id,
                                rec.product_name,
                                rec.category,
                                rec.kind,
                                ing_id,
                                rec.ingredient_name,
                                rec.unit,
                                rec.qty,
                                rec.recipe_qty,
                                rec.sale_price,
                                rec.cost_net,
                                rec.cost_gross,
                                run_date,
                                rec.payload_hash,
                            ),
                        )
                        inserted += 1
                        changed_any = True
                    elif old.qty == rec.qty and old.payload_hash == rec.payload_hash:
                        skipped += 1
                    elif old.effective_from == run_date:
                        self._exec(
                            cur,
                            SQL_UPDATE_RECIPE_VERSION_SAME_DAY,
                            (
                                rec.qty,
                                rec.recipe_qty,
                                rec.sale_price,
                                rec.cost_net,
                                rec.cost_gross,
                                rec.payload_hash,
                                old.row_id,
                                rec.payload_hash,
                            ),
                        )
                        updated_same_day += 1
                        changed_any = True
                    else:
                        eff_to = compute_scd2_close_date(old.effective_from, run_date)
                        self._exec(cur, SQL_CLOSE_RECIPE_VERSION, (eff_to, old.row_id))
                        self._exec(
                            cur,
                            SQL_INSERT_RECIPE_VERSION,
                            (
                                rec.fs_restaurant_id,
                                rec.fs_product_id,
                                rec.product_name,
                                rec.category,
                                rec.kind,
                                ing_id,
                                rec.ingredient_name,
                                rec.unit,
                                rec.qty,
                                rec.recipe_qty,
                                rec.sale_price,
                                rec.cost_net,
                                rec.cost_gross,
                                run_date,
                                rec.payload_hash,
                            ),
                        )
                        closed += 1
                        inserted += 1
                        changed_any = True

            if changed_any:
                self._exec(cur, SQL_DELETE_RECIPE_LINES_BY_RESTAURANT, (fs_restaurant_id,))
                for rec in incoming:
                    ing_id = rec.fs_ingredient_id if rec.fs_ingredient_id is not None else rec.fs_component_product_id
                    self._exec(
                        cur,
                        SQL_INSERT_RECIPE_LINE,
                        (
                            rec.fs_restaurant_id,
                            rec.fs_product_id,
                            rec.product_name,
                            rec.category,
                            rec.kind,
                            ing_id,
                            rec.ingredient_name,
                            rec.unit,
                            rec.qty,
                            rec.recipe_qty,
                            rec.sale_price,
                            rec.cost_net,
                            rec.cost_gross,
                        ),
                    )
                if not has_scd2:
                    inserted = len(incoming)

        self._conn.commit()
        return SCD2Stats(
            inserted=inserted,
            closed=closed,
            updated_same_day=updated_same_day,
            skipped=skipped,
        )

    # ------------------------------------------------------------------
    # Stock Docs (110-day backdating header diff -> fruitsys.stock_docs & stock_doc_lines)
    # ------------------------------------------------------------------
    def get_existing_stock_doc_headers(
        self, *, since_date: date
    ) -> dict[int, StoredStockDocMeta]:
        since_ts = datetime(since_date.year, since_date.month, since_date.day, 0, 0, 0, tzinfo=BUDAPEST_TZ)
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_SELECT_STOCK_DOCS_SINCE, (since_ts,))
            rows = cur.fetchall()

        result: dict[int, StoredStockDocMeta] = {}
        for r in rows:
            doc_id = int(r[0])
            at_val = r[2]
            doc_dt = (
                at_val.astimezone(BUDAPEST_TZ).date()
                if isinstance(at_val, datetime) and at_val.tzinfo
                else (at_val.date() if isinstance(at_val, datetime) else parse_date(at_val))
            )
            result[doc_id] = StoredStockDocMeta(
                fs_doc_id=doc_id,
                doc_date=doc_dt,
                payload_hash=None,
                closed=bool(r[7]) if r[7] is not None else None,
                net_total=Decimal(str(r[3])) if r[3] is not None else None,
                gross_total=Decimal(str(r[4])) if r[4] is not None else None,
                doc_type=str(r[1]) if r[1] is not None else None,
                invoice_no=str(r[5]) if r[5] is not None else None,
                note=str(r[6]) if r[6] is not None else None,
                has_lines=bool(r[8]) if len(r) > 8 and r[8] is not None else True,
            )
        return result

    def upsert_stock_doc(self, header: StockDocHeaderRecord) -> bool:
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_UPSERT_STOCK_DOC,
                (
                    header.fs_doc_id,
                    header.doc_type,
                    header.at,
                    header.fs_supplier_id,
                    header.supplier_name,
                    header.to_warehouse_id,
                    header.from_warehouse_id,
                    header.net_total,
                    header.gross_total,
                    header.invoice_no,
                    header.note,
                    header.closed,
                ),
            )
            changed = cur.rowcount > 0
        self._conn.commit()
        return changed

    def replace_stock_doc_lines(
        self, *, fs_doc_id: int, lines: list[StockDocLineRecord]
    ) -> UpsertStats:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_DELETE_STOCK_DOC_LINES, (fs_doc_id,))
            for line in lines:
                self._exec(
                    cur,
                    SQL_INSERT_STOCK_DOC_LINE,
                    (
                        fs_doc_id,
                        line.ingredient_name,
                        line.unit_code,
                        line.qty,
                        line.unit_price_net,
                        line.unit_price_gross,
                        line.line_net,
                        line.line_gross,
                        line.vat_rate,
                        line.fs_warehouse_id,
                        line.warehouse_name,
                    ),
                )
        self._conn.commit()
        return UpsertStats(upserted=len(lines), skipped=0)

    # ------------------------------------------------------------------
    # Workdays, Raw Receipts (`fruitsys_raw.receipts`), Receipt Lines (`fruitsys.receipt_lines`)
    # ------------------------------------------------------------------
    def upsert_workdays(self, records: list[WorkdayRecord]) -> UpsertStats:
        upserted = skipped = 0
        with self._conn.cursor() as cur:
            for rec in records:
                self._exec(cur, SQL_SELECT_WORKDAY, (rec.fs_restaurant_id, rec.fs_workday_id))
                existing = cur.fetchone()
                new_closed = rec.closed_at if rec.is_closed else None
                if existing and existing[0] == rec.opened_at and existing[1] == new_closed:
                    skipped += 1
                    continue
                self._exec(cur, SQL_DELETE_WORKDAY, (rec.fs_restaurant_id, rec.fs_workday_id))
                self._exec(
                    cur,
                    SQL_INSERT_WORKDAY,
                    (rec.fs_restaurant_id, rec.fs_workday_id, rec.opened_at, new_closed),
                )
                upserted += 1
        self._conn.commit()
        return UpsertStats(upserted=upserted, skipped=skipped)

    def get_unclosed_workdays(self, *, since_date: date) -> list[WorkdayRecord]:
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_GET_UNCLOSED_WORKDAYS, (since_date,))
            rows = cur.fetchall()
        out: list[WorkdayRecord] = []
        for r in rows:
            opened = r[2]
            bdate = (
                opened.astimezone(BUDAPEST_TZ).date()
                if isinstance(opened, datetime) and opened.tzinfo
                else (opened.date() if isinstance(opened, datetime) else since_date)
            )
            out.append(
                WorkdayRecord(
                    fs_workday_id=int(r[1]),
                    fs_restaurant_id=int(r[0]),
                    fs_warehouse_id=None,
                    business_date=bdate,
                    is_closed=False,
                    opened_at=opened,
                    closed_at=r[3],
                    closing_total_gross=None,
                    location_name=None,
                    payload_hash="",
                    raw_payload={},
                )
            )
        return out

    def upsert_receipt(self, receipt: ReceiptRecord) -> bool:
        """Upsert into `fruitsys_raw.receipts` (NEVER the VIEW `fruitsys.receipts`!)."""
        with self._conn.cursor() as cur:
            self._exec(
                cur,
                SQL_UPSERT_RAW_RECEIPT,
                (
                    receipt.fs_restaurant_id,
                    receipt.fs_receipt_id,
                    receipt.fs_workday_id,
                    receipt.datum,
                    receipt.kezdoido,
                    receipt.vegosszeg,
                    receipt.kedvezmeny,
                    receipt.szervizdij,
                    receipt.borravalo,
                    receipt.koltseg,
                    receipt.asztal,
                    receipt.helyszin,
                    receipt.vendegszam,
                    receipt.userid,
                    receipt.user_nev,
                    receipt.felutok,
                    receipt.gep_id,
                    receipt.nktakrsz,
                    receipt.vip,
                    receipt.ugyfelid,
                    receipt.is_storno,
                    receipt.lines_text,
                    Jsonb(receipt.extra) if receipt.extra else None,
                ),
            )
            changed = cur.rowcount > 0
        self._conn.commit()
        return changed

    def replace_receipt_lines(
        self,
        *,
        fs_restaurant_id: int,
        fs_receipt_id: int,
        lines: list[ReceiptLineRecord],
    ) -> UpsertStats:
        """Transactionally replace `fruitsys.receipt_lines` for `(restaurant_id, receipt_id)`
        (omitting GENERATED ALWAYS `line_total`).
        """
        with self._conn.cursor() as cur:
            self._exec(cur, SQL_DELETE_RECEIPT_LINES, (fs_restaurant_id, fs_receipt_id))
            for line in lines:
                self._exec(
                    cur,
                    SQL_INSERT_RECEIPT_LINE,
                    (
                        fs_restaurant_id,
                        fs_receipt_id,
                        line.line_no,
                        line.menu_ref,
                        line.qty,
                        line.pct,
                        line.unit_price,
                        line.item,
                        line.is_sub,
                    ),
                )
        self._conn.commit()
        return UpsertStats(upserted=len(lines), skipped=0)

    def run_analytics_refresh(self, sql: str) -> None:
        assert_allowed_sql(sql)
        if not _ALLOWED_ANALYTICS_REFRESH_RE.match(sql):
            raise ForbiddenSchemaError(
                "Analytics refresh SQL must be a single `SELECT analytics.<fn>(...);` call "
                "(e.g. SELECT analytics.refresh_all(); or SELECT analytics.rebuild_dq_flags();)"
            )
        with self._conn.cursor() as cur:
            cur.execute(sql)
        self._conn.commit()
