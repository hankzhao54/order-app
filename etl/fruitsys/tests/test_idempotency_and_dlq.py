"""Tests for real production `order-app-db` 23-table DDL alignment, hard schema guardrails
(`ForbiddenSchemaError` on ordering.*, public.*, auth.*, storage.*, kitchen.*),
VIEW/GENERATED protections, and dead-letter isolation.
"""

from __future__ import annotations

import re
import uuid
from datetime import date, datetime
from decimal import Decimal

import httpx
import pytest

from fruitsys_etl import db
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.db import PostgresStore, assert_allowed_sql
from fruitsys_etl.exceptions import ForbiddenSchemaError
from fruitsys_etl.parsers import ReceiptLineRecord, ReceiptRecord
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions
from tests.fake_db import InMemoryStore, RecordingConnection
from tests.fixtures import AUTHENTICATED_INDEX_HTML

# Exact canonical column map extracted from production `order-app-db` pg_dump (23 fruitsys.* + 2 fruitsys_raw.*)
# plus the `012_sync_ops_and_analytics.sql` contract tables.
PRODUCTION_ORDER_APP_DB_SCHEMA: dict[str, set[str]] = {
    # 2 fruitsys_raw.* tables (NOTE: fruitsys_raw.pages.id is GENERATED ALWAYS -> excluded from insertable cols)
    "fruitsys_raw.pages": {"source", "params", "part", "headers", "rows", "fetched_at"},
    "fruitsys_raw.receipts": {
        "etterem", "szamlakid", "munkanapid", "datum", "kezdoido",
        "vegosszeg", "kedvezmeny", "szervizdij", "borravalo", "koltseg",
        "asztal", "helyszin", "vendegszam", "userid", "user_nev", "felutok",
        "gep_id", "nktakrsz", "vip", "ugyfelid", "storno", "lines", "extra",
    },
    # All 23 fruitsys.* tables (NOTE: fruitsys.receipt_lines.line_total is GENERATED ALWAYS -> excluded!)
    "fruitsys.cost_calc": {
        "restaurant_id", "kind", "product_id", "name", "category", "unit",
        "price", "cost_net", "cost_gross", "cost_pct", "inactive",
    },
    "fruitsys.ingredient_barcodes": {"ingredient_id", "barcode", "unit_id", "unit_name"},
    "fruitsys.ingredient_groups": {"id", "name", "parent_id", "vat_id"},
    "fruitsys.ingredients": {
        "id", "name", "sku", "group_name", "vat_id", "vat_name",
        "type", "base_unit", "has_recipe",
    },
    "fruitsys.modifier_groups": {"restaurant_id", "id", "name", "min_qty", "max_qty"},
    "fruitsys.modifiers": {"restaurant_id", "id", "name", "surcharge"},
    "fruitsys.product_categories": {"restaurant_id", "id", "name", "vat_id"},
    "fruitsys.product_prices": {"restaurant_id", "product_unit_id", "name", "category", "prices"},
    "fruitsys.products": {
        "restaurant_id", "id", "name", "category", "vat_name", "unit",
        "price", "inactive", "barcode", "ntak_category", "has_recipe",
    },
    "fruitsys.purchase_prices": {
        "ingredient_name", "unit_name", "group_name", "last_price", "book_price", "vat",
    },
    "fruitsys.receipt_lines": {
        "restaurant_id", "receipt_id", "line_no", "menu_ref",
        "qty", "pct", "unit_price", "item", "is_sub",
    },
    "fruitsys.recipe_lines": {
        "restaurant_id", "product_id", "product_name", "category", "kind",
        "ingredient_id", "ingredient_name", "unit", "qty", "recipe_qty",
        "sale_price", "cost_net", "cost_gross",
    },
    "fruitsys.reorder_levels": {
        "restaurant_id", "ingredient_id", "name", "unit", "level_base", "per_warehouse",
    },
    "fruitsys.restaurants": {"id", "name"},
    "fruitsys.stock_doc_lines": {
        "doc_id", "ingredient_name", "unit_name", "qty",
        "unit_price_net", "unit_price_gross", "value_net", "value_gross",
        "vat_rate", "warehouse_id", "warehouse_name",
    },
    "fruitsys.stock_docs": {
        "id", "type", "at", "supplier_id", "supplier_name",
        "to_warehouse_id", "from_warehouse_id",
        "total_net", "total_gross", "invoice_no", "note", "closed",
    },
    "fruitsys.stock_levels": {
        "warehouse_id", "at", "ingredient_id", "ingredient_name",
        "group_name", "unit", "qty", "fifo_price", "last_price", "value", "vat_rate",
    },
    "fruitsys.supplier_items": {"supplier_name", "ingredient_name"},
    "fruitsys.suppliers": {
        "id", "name", "tax_no", "address", "email", "phone", "contact", "default_warehouse_id",
    },
    "fruitsys.units": {
        "restaurant_id", "id", "name", "base_id", "base_name", "factor", "sub_count",
    },
    "fruitsys.vat": {"id", "name", "rate", "rate_takeaway"},
    "fruitsys.warehouses": {"id", "name", "address", "type", "active"},
    "fruitsys.workdays": {"restaurant_id", "id", "opened_at", "closed_at"},
    # 012_sync_ops_and_analytics.sql contract tables
    "sync_ops.sync_runs": {"id", "source", "kind", "status", "started_at", "finished_at", "note"},
    "sync_ops.sync_run_steps": {
        "id", "run_id", "step", "status", "rows_read", "rows_written",
        "started_at", "finished_at", "detail",
    },
    "sync_ops.sync_watermarks": {"source", "entity", "watermark", "rows_total", "updated_at"},
    "sync_ops.sync_errors": {"id", "run_id", "entity", "source_pk", "message", "payload", "created_at"},
    "sync_ops.dq_flags": {
        "id", "run_id", "severity", "entity", "ref", "warehouse_id", "code", "detail", "created_at",
    },
    # Optional 012 extension tables (checked via to_regclass before writes)
    "fruitsys.daily_stock_snapshots": {
        "warehouse_id", "snapshot_date", "ingredient_id", "ingredient_name",
        "unit", "qty", "fifo_price", "last_price", "value", "vat_rate", "dq_flag", "payload_hash",
    },
    "fruitsys.recipe_versions": {
        "id", "restaurant_id", "product_id", "product_name", "category", "kind",
        "ingredient_id", "ingredient_name", "unit", "qty", "recipe_qty",
        "sale_price", "cost_net", "cost_gross", "effective_from", "effective_to", "payload_hash",
    },
}


def test_every_sql_statement_matches_real_order_app_db_23_tables_and_012_contract() -> None:
    """Mechanically verify EVERY SQL_* constant in db.py against real order-app-db DDL."""
    sql_constants = {
        name: val
        for name, val in vars(db).items()
        if name.startswith("SQL_") and isinstance(val, str)
    }
    assert len(sql_constants) >= 40

    insert_re = re.compile(
        r"INSERT\s+INTO\s+([a-z_]+\.[a-z_]+)\s*\(([^)]+)\)",
        re.IGNORECASE | re.DOTALL,
    )
    update_re = re.compile(r"UPDATE\s+([a-z_]+\.[a-z_]+)\s+SET\s+", re.IGNORECASE)
    delete_re = re.compile(r"DELETE\s+FROM\s+([a-z_]+\.[a-z_]+)", re.IGNORECASE)

    covered_fruitsys_tables: set[str] = set()

    for name, sql in sql_constants.items():
        assert_allowed_sql(sql)

        for m in insert_re.finditer(sql):
            table = m.group(1).lower()
            assert table in PRODUCTION_ORDER_APP_DB_SCHEMA, f"{name}: unknown table {table}"
            cols = [c.strip().lower() for c in m.group(2).split(",") if c.strip()]
            for col in cols:
                assert col in PRODUCTION_ORDER_APP_DB_SCHEMA[table], (
                    f"{name}: column {table}.{col} not in real order-app-db DDL "
                    f"(allowed: {sorted(PRODUCTION_ORDER_APP_DB_SCHEMA[table])})"
                )
            if table.startswith("fruitsys."):
                covered_fruitsys_tables.add(table)

        for m in update_re.finditer(sql):
            table = m.group(1).lower()
            assert table in PRODUCTION_ORDER_APP_DB_SCHEMA, f"{name}: UPDATE unknown table {table}"

        for m in delete_re.finditer(sql):
            table = m.group(1).lower()
            assert table in PRODUCTION_ORDER_APP_DB_SCHEMA, f"{name}: DELETE unknown table {table}"

    # Verify ALL 23 real production fruitsys.* tables are explicitly covered by db.py SQL!
    expected_23 = {
        t
        for t in PRODUCTION_ORDER_APP_DB_SCHEMA
        if t.startswith("fruitsys.") and t not in {"fruitsys.daily_stock_snapshots", "fruitsys.recipe_versions"}
    }
    assert len(expected_23) == 23
    assert expected_23 <= covered_fruitsys_tables, f"Missing tables: {expected_23 - covered_fruitsys_tables}"


@pytest.mark.parametrize(
    "forbidden_sql",
    [
        "SELECT * FROM ordering.items",
        "INSERT INTO ordering.stock_moves (id) VALUES (1)",
        "UPDATE ordering.locations SET name = 'x'",
        "SELECT * FROM public.locations",
        "UPDATE public.location_stock SET quantity = 0",
        "SELECT public.reconcile_inventory()",
        "SELECT * FROM auth.users",
        "DELETE FROM storage.objects WHERE id = '1'",
        "INSERT INTO kitchen.batches (id) VALUES (1)",
        "SELECT * FROM mystery_schema.some_table",
        "DROP TABLE fruitsys.stock_docs",
        "DROP SCHEMA fruitsys CASCADE",
        "TRUNCATE fruitsys.workdays",
        "INSERT INTO fruitsys.receipts (id) VALUES (1)",
        "UPDATE fruitsys.receipts SET total = 0",
        "DELETE FROM fruitsys.daily_sales",
        "INSERT INTO fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, line_total) VALUES (1, 1, 1, 100)",
    ],
)
def test_hard_schema_guardrail_rejects_forbidden_schemas_views_and_destructive_ddl(
    forbidden_sql: str,
) -> None:
    with pytest.raises(ForbiddenSchemaError):
        assert_allowed_sql(forbidden_sql)


def test_analytics_refresh_guardrail_allows_only_analytics_functions() -> None:
    conn = RecordingConnection()
    pg = PostgresStore(conn)
    with pytest.raises(ForbiddenSchemaError):
        pg.run_analytics_refresh("SELECT ordering.recompute_stock();")
    with pytest.raises(ForbiddenSchemaError):
        pg.run_analytics_refresh("SELECT public.reconcile_inventory();")
    with pytest.raises(ForbiddenSchemaError):
        pg.run_analytics_refresh("DROP TABLE fruitsys.stock_docs;")

    pg.run_analytics_refresh("SELECT analytics.refresh_all();")
    assert len(conn.executed) == 1
    assert "analytics.refresh_all" in conn.executed[0][0]


def test_postgres_store_executes_real_order_app_db_sql_cleanly() -> None:
    conn = RecordingConnection(rowcount=0)
    pg = PostgresStore(conn)
    run_id = pg.start_sync_run(source="fruitsys", kind="incremental", note="test")
    assert isinstance(run_id, uuid.UUID)

    # Unchanged raw page skips update (rowcount=0 -> False)
    assert pg.upsert_raw_page(source="raktarak", params={}, rows=[{"id": 2}]) is False
    assert "INSERT INTO fruitsys_raw.pages" in conn.executed[-1][0]
    assert "ON CONFLICT (source, params, part) DO UPDATE" in conn.executed[-1][0]

    # Receipt writes to fruitsys_raw.receipts (NEVER VIEW fruitsys.receipts!)
    conn.rowcount = 1
    receipt = ReceiptRecord(
        fs_restaurant_id=1,
        fs_receipt_id=100093025,
        fs_workday_id=100002278,
        fs_warehouse_id=3,
        business_date=date(2026, 12, 7),
        datum=datetime(2026, 12, 7, 21, 43, 50),
        kezdoido=datetime(2026, 12, 7, 21, 2, 14),
        vegosszeg=Decimal("18539"),
        kedvezmeny=Decimal("1501"),
        szervizdij=Decimal("0"),
        borravalo=Decimal("0"),
        koltseg=Decimal("0"),
        asztal="Házhozszállítás - Wolt",
        helyszin="Házhozszállítás",
        vendegszam=Decimal("1"),
        userid=100000001,
        user_nev="Üzletvezető",
        felutok="Üzletvezető",
        gep_id=2,
        nktakrsz="07C9001100093025",
        vip=None,
        ugyfelid=None,
        is_storno=False,
        lines_text="~1x~100~7530~Delivery Vörös Leves",
        parsed_lines=[
            ReceiptLineRecord(
                restaurant_id=1,
                receipt_id=100093025,
                line_no=1,
                menu_ref=None,
                qty=Decimal("1"),
                pct=Decimal("100"),
                unit_price=Decimal("7530"),
                item="Delivery Vörös Leves",
                is_sub=False,
            )
        ],
        extra={"afa1_1_27": 13934},
        payload_hash="abc123",
        raw_payload={"szamlakid": 100093025},
    )
    assert pg.upsert_receipt(receipt) is True
    assert "INSERT INTO fruitsys_raw.receipts" in conn.executed[-1][0]

    # Receipt lines omit GENERATED ALWAYS `line_total`
    stats = pg.replace_receipt_lines(
        fs_restaurant_id=1,
        fs_receipt_id=100093025,
        lines=receipt.parsed_lines,
    )
    assert stats.upserted == 1
    assert "INSERT INTO fruitsys.receipt_lines" in conn.executed[-1][0]
    assert "line_total" not in conn.executed[-1][0].lower()


def test_dead_letter_isolation_logs_bad_rows_without_aborting_batch() -> None:
    mixed_keszlet = """<html><body><script>
    var griddata = [
      {"raktarid": 2, "alapanyagid": 201, "me": "kg", "keszlet": "12,50", "atlagar": "800,00", "ertek": "10 000,00"},
      {"raktarid": 2, "alapanyagid": 202, "me": "kg", "keszlet": "BROKEN_QTY", "atlagar": "800,00"}
    ];
    </script></body></html>"""

    mixed_recipes = [
        {"termekid": 900, "alapanyagid": 201, "tipus": "product", "mennyiseg": "0,25"},
        {"termekid": 901, "tipus": "product", "mennyiseg": "0,50"},
    ]

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            return httpx.Response(200, text=mixed_keszlet)
        if request.url.path == "/raktar/recepturatetelek_query.php":
            return httpx.Response(200, json=mixed_recipes)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store)

    run_date = date(2026, 12, 26)
    with client:
        summary = runner.run(
            SyncOptions(run_date=run_date, only_stages=frozenset({"recipes", "snapshots"}))
        )

        assert summary.status == "partial"
        assert summary.rows_failed == 2
        assert (run_date, 2, 201) in store.daily_stock_snapshots
        assert (run_date, 2, 202) not in store.daily_stock_snapshots
        assert len(store.recipe_versions) == 1
        assert store.recipe_versions[0].fs_product_id == 900

        assert len(store.sync_errors) == 2
        assert any("RECIPE_PARSE_ERROR" in e["message"] for e in store.sync_errors)
        assert any("KESZLET_PARSE_ERROR" in e["message"] for e in store.sync_errors)
        assert store.sync_runs[summary.run_id]["status"] == "succeeded"

        # Second identical run skips unchanged valid rows cleanly
        s2 = runner.run(
            SyncOptions(run_date=run_date, only_stages=frozenset({"recipes", "snapshots"}))
        )
        assert s2.rows_upserted == 0
        assert s2.rows_skipped == 2
