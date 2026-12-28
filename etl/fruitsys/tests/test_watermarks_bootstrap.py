"""Tests for native 012 `sync_watermarks(source, entity, watermark timestamptz, last_id bigint)`
and multi-terminal `--init-watermarks-from-db` / `init-watermarks`.
"""

from __future__ import annotations

import json
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal

from fruitsys_etl.cli import main as cli_main
from fruitsys_etl.db import (
    PostgresStore,
    build_bootstrap_watermarks,
    is_receipt_new_for_terminal,
)
from fruitsys_etl.parsers import (
    DailyStockSnapshotRecord,
    ReceiptRecord,
    StockDocHeaderRecord,
    WorkdayRecord,
)
from tests.fake_db import InMemoryStore, RecordingConnection

CET = timezone(timedelta(hours=1))


def test_bootstrap_watermarks_native_012_columns_and_multi_terminal_prefixes() -> None:
    """Reproduces real production `order-app-db` terminal prefix layout using native 012
    `sync_watermarks(source, entity, watermark timestamptz, last_id bigint)` rows:
      - receipts:etterem=1 / receipts:etterem=1:prefix=1 / prefix=2
      - receipts:etterem=2 / receipts:etterem=2:prefix=1 / prefix=9 (900000003!)
      - workdays:etterem=1..4 / stock_docs / stock_levels
    """
    watermarks, counts = build_bootstrap_watermarks(
        receipt_terminals=[
            (1, 1, 100093038, datetime(2026, 12, 8, 12, 38, 53, tzinfo=CET), 93000),
            (1, 2, 200000013, datetime(2026, 5, 10, 14, 0, 0, tzinfo=CET), 13),
            (2, 1, 100042411, datetime(2026, 12, 8, 12, 50, 47, tzinfo=CET), 42400),
            (2, 9, 900000003, datetime(2024, 5, 1, 12, 0, 0, tzinfo=CET), 3),
            (3, 1, 100050131, datetime(2026, 12, 8, 12, 51, 19, tzinfo=CET), 50130),
            (3, 2, 200000002, datetime(2026, 11, 2, 18, 0, 0, tzinfo=CET), 2),
            (4, 4, 400019254, datetime(2026, 12, 8, 12, 7, 58, tzinfo=CET), 19254),
        ],
        receipt_latest=[
            (1, 100093038, 100002280, datetime(2026, 12, 8, 12, 38, 53, tzinfo=CET)),
            (2, 100042411, 100002199, datetime(2026, 12, 8, 12, 50, 47, tzinfo=CET)),
            (3, 100050131, 100002236, datetime(2026, 12, 8, 12, 51, 19, tzinfo=CET)),
            (4, 400019254, 400000551, datetime(2026, 12, 8, 12, 7, 58, tzinfo=CET)),
        ],
        workdays_closed=[
            (1, 1, 100002278, datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET), 2278),
            (2, 1, 100002197, datetime(2026, 12, 7, 21, 47, 10, tzinfo=CET), 2197),
            (3, 1, 100002234, datetime(2026, 12, 7, 22, 15, 0, tzinfo=CET), 2234),
            (4, 4, 400000549, datetime(2026, 12, 7, 21, 30, 0, tzinfo=CET), 549),
        ],
        workdays_latest_closed=[
            (1, 100002278, datetime(2026, 12, 7, 11, 9, 54, tzinfo=CET), datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET)),
            (2, 100002197, datetime(2026, 12, 7, 9, 43, 22, tzinfo=CET), datetime(2026, 12, 7, 21, 47, 10, tzinfo=CET)),
            (3, 100002234, datetime(2026, 12, 7, 10, 0, 0, tzinfo=CET), datetime(2026, 12, 7, 22, 15, 0, tzinfo=CET)),
            (4, 400000549, datetime(2026, 12, 7, 11, 0, 0, tzinfo=CET), datetime(2026, 12, 7, 21, 30, 0, tzinfo=CET)),
        ],
        stock_docs_row=(10782, datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET), 10782),
        stock_levels_row=(datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET), 10, 2299),
    )

    by_entity = {w.entity: w for w in watermarks}

    # Verify restaurant 2 (101express) with legacy terminal 9 (`900000003`) vs active terminal 1 (`100042411`)
    assert by_entity["receipts:etterem=2"].last_id == 100042411
    assert by_entity["receipts:etterem=2:prefix=1"].last_id == 100042411
    assert by_entity["receipts:etterem=2:prefix=9"].last_id == 900000003
    assert by_entity["workdays:etterem=2"].last_id == 100002197
    assert by_entity["workdays:etterem=2"].last_business_date == date(2026, 12, 7)

    # CRITICAL: new receipt 100042412 on terminal 1 MUST be NEW even though prefix=9 has 900000003!
    assert is_receipt_new_for_terminal(100042412, by_entity, restaurant_id=2) is True
    assert is_receipt_new_for_terminal(100042411, by_entity, restaurant_id=2) is False
    assert is_receipt_new_for_terminal(900000003, by_entity, restaurant_id=2) is False
    assert is_receipt_new_for_terminal(900000004, by_entity, restaurant_id=2) is True
    assert is_receipt_new_for_terminal(300000001, by_entity, restaurant_id=2) is True

    # Verify restaurant 4 (101bao) terminal 4 prefix
    assert by_entity["receipts:etterem=4:prefix=4"].last_id == 400019254
    assert by_entity["workdays:etterem=4"].last_id == 400000549

    # Verify stock_docs & stock_levels
    assert by_entity["stock_docs"].last_id == 10782
    assert by_entity["stock_docs"].last_business_date == date(2026, 12, 3)
    assert by_entity["stock_levels"].last_id == 2299
    assert by_entity["stock_levels"].last_business_date == date(2026, 12, 8)
    assert counts["stock_levels"] == 2299


def test_postgres_store_bootstrap_watermarks_uses_native_012_columns() -> None:
    conn = RecordingConnection(
        fetchall_queue=[
            [
                (1, 1, 100093038, datetime(2026, 12, 8, 12, 38, 53, tzinfo=CET), 93000),
                (1, 2, 200000013, datetime(2026, 5, 1, 12, 0, 0, tzinfo=CET), 13),
            ],
            [(1, 100093038, 100002280, datetime(2026, 12, 8, 12, 38, 53, tzinfo=CET))],
            [(1, 1, 100002278, datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET), 2278)],
            [(1, 100002278, datetime(2026, 12, 7, 11, 9, 54, tzinfo=CET), datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET))],
        ],
        fetchone_queue=[
            (10782, datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET), 10782),
            (datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET), 10, 2299),
        ],
    )
    pg = PostgresStore(conn)
    res = pg.bootstrap_watermarks_from_db(dry_run=False)

    assert set(res.seeded.keys()) == {
        "receipts:etterem=1",
        "receipts:etterem=1:prefix=1",
        "receipts:etterem=1:prefix=2",
        "workdays:etterem=1",
        "workdays:etterem=1:prefix=1",
        "stock_docs",
        "stock_levels",
    }
    writes = [sql for sql, _ in conn.executed if not sql.strip().upper().startswith("SELECT")]
    assert len(writes) == 7
    assert all("INSERT INTO sync_ops.sync_watermarks (source, entity, watermark, last_id, updated_at)" in sql for sql in writes)


def test_in_memory_bootstrap_watermarks_is_idempotent() -> None:
    store = InMemoryStore()
    store.workdays[(1, 100002278)] = WorkdayRecord(
        fs_workday_id=100002278,
        fs_restaurant_id=1,
        fs_warehouse_id=3,
        business_date=date(2026, 12, 7),
        is_closed=True,
        opened_at=datetime(2026, 12, 7, 11, 9, 54, tzinfo=CET),
        closed_at=datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET),
        closing_total_gross=None,
        location_name="101tigris",
        payload_hash="w1",
        raw_payload={},
    )
    store.receipts[(1, 100093038)] = ReceiptRecord(
        fs_restaurant_id=1,
        fs_receipt_id=100093038,
        fs_workday_id=100002280,
        fs_warehouse_id=3,
        business_date=date(2026, 12, 8),
        datum=datetime(2026, 12, 8, 12, 38, 53),
        kezdoido=None,
        vegosszeg=None,
        kedvezmeny=None,
        szervizdij=None,
        borravalo=None,
        koltseg=None,
        asztal=None,
        helyszin=None,
        vendegszam=None,
        userid=None,
        user_nev=None,
        felutok=None,
        gep_id=None,
        nktakrsz=None,
        vip=None,
        ugyfelid=None,
        is_storno=False,
        lines_text=None,
    )
    store.stock_docs[10782] = StockDocHeaderRecord(
        fs_doc_id=10782,
        doc_type="bevetelezes",
        at=datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET),
        doc_date=date(2026, 12, 3),
        fs_supplier_id=1,
        supplier_name="Metro",
        to_warehouse_id=7,
        from_warehouse_id=None,
        net_total=None,
        gross_total=None,
        invoice_no=None,
        note=None,
        closed=True,
        payload_hash="sd1",
        raw_payload={},
    )
    store.daily_stock_snapshots[(date(2026, 12, 8), 2, "Liszt")] = DailyStockSnapshotRecord(
        snapshot_date=date(2026, 12, 8),
        at=datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET),
        fs_warehouse_id=2,
        fs_ingredient_id=101,
        ingredient_name="Liszt",
        group_name=None,
        book_qty=Decimal("10"),
        fifo_unit_cost=None,
        avg_unit_cost=None,
        last_unit_cost=None,
        book_value_net=None,
        vat_rate=None,
        unit_code="kg",
        dq_flag=None,
        payload_hash="sl1",
        raw_payload={},
    )

    r1 = store.bootstrap_watermarks_from_db()
    r2 = store.bootstrap_watermarks_from_db()
    assert r1.seeded == r2.seeded
    wm = store.get_watermark(source="fruitsys", entity="receipts:etterem=1")
    assert wm is not None and wm.last_id == 100093038


def test_cli_init_watermarks_and_sync_init_watermarks_from_db(monkeypatch, capsys) -> None:
    fake_store = InMemoryStore()
    fake_store.stock_docs[10782] = StockDocHeaderRecord(
        fs_doc_id=10782,
        doc_type="bevetelezes",
        at=datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET),
        doc_date=date(2026, 12, 3),
        fs_supplier_id=None,
        supplier_name=None,
        to_warehouse_id=2,
        from_warehouse_id=None,
        net_total=None,
        gross_total=None,
        invoice_no=None,
        note=None,
        closed=True,
        payload_hash="h",
        raw_payload={},
    )
    fake_store.close = lambda: None  # type: ignore[attr-defined]

    monkeypatch.setenv("FRUITSYS_DATABASE_URL", "postgresql://fake/db")
    monkeypatch.delenv("DATABASE_URL", raising=False)
    monkeypatch.setattr(PostgresStore, "connect", classmethod(lambda cls, url: fake_store))

    rc1 = cli_main(["init-watermarks"])
    assert rc1 == 0
    out1 = json.loads(capsys.readouterr().out)
    assert out1["action"] == "init_watermarks_from_db"
    assert out1["watermarks"]["stock_docs"]["last_id"] == 10782

    rc2 = cli_main(["sync", "--init-watermarks-from-db"])
    assert rc2 == 0
    out2 = json.loads(capsys.readouterr().out)
    assert out2["status"] == "succeeded"
    assert out2["entities_seeded"] == 1
