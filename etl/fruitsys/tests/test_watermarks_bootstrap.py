"""Tests for `--init-watermarks-from-db` / `init-watermarks` and multi-terminal prefix handling."""

from __future__ import annotations

import json
from datetime import date, datetime, timezone, timedelta

from fruitsys_etl.cli import main as cli_main
from fruitsys_etl.db import PostgresStore, Watermark, build_bootstrap_watermark_payloads
from fruitsys_etl.parsers import DailyStockSnapshotRecord, ReceiptRecord, StockDocHeaderRecord, WorkdayRecord
from tests.fake_db import InMemoryStore, RecordingConnection

CET = timezone(timedelta(hours=1))


def test_bootstrap_watermarks_handles_exact_production_multi_terminal_prefixes() -> None:
    """Reproduces real production `order-app-db` terminal prefix layout:
    - etterem=1 (101tigris): active 2026-12-08 receipt 100093038 (open wd 100002280, last closed 100002278),
      plus legacy terminal 2 receipt 200000013 (May 2026)!
    - etterem=2 (101express): active 2026-12-08 receipt 100042411 (open wd 100002199, last closed 100002197),
      plus legacy terminal 9 receipt 900000003 (May 2024)!
    - etterem=3 (101Bistro): active 2026-12-08 receipt 100050131 (open wd 100002236, last closed 100002234),
      plus terminal 2 receipt 200000002 (Nov 2026)!
    - etterem=4 (101bao): active 2026-12-08 receipt 400019254 (open wd 400000551, last closed 400000549)!
    - stock_docs: max(id)=10782, max(at)=2026-12-03 10:07:51+01
    - stock_levels: 2026-12-08 23:59:00+01 (10 warehouses, 2299 rows)
    """
    seeded, counts = build_bootstrap_watermark_payloads(
        receipt_terminals=[
            (1, 1, 100093038, datetime(2026, 12, 8, 12, 38, 53), 93000),
            (1, 2, 200000013, datetime(2026, 5, 10, 14, 0, 0), 13),
            (2, 1, 100042411, datetime(2026, 12, 8, 12, 50, 47), 42400),
            (2, 9, 900000003, datetime(2024, 5, 1, 12, 0, 0), 3),
            (3, 1, 100050131, datetime(2026, 12, 8, 12, 51, 19), 50130),
            (3, 2, 200000002, datetime(2026, 11, 2, 18, 0, 0), 2),
            (4, 4, 400019254, datetime(2026, 12, 8, 12, 7, 58), 19254),
        ],
        receipt_latest=[
            (1, 100093038, 100002280, datetime(2026, 12, 8, 12, 38, 53)),
            (2, 100042411, 100002199, datetime(2026, 12, 8, 12, 50, 47)),
            (3, 100050131, 100002236, datetime(2026, 12, 8, 12, 51, 19)),
            (4, 400019254, 400000551, datetime(2026, 12, 8, 12, 7, 58)),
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
        workdays_open=[
            (1, 100002280, datetime(2026, 12, 8, 11, 0, 13, tzinfo=CET)),
            (2, 100002199, datetime(2026, 12, 8, 10, 8, 57, tzinfo=CET)),
            (3, 100002236, datetime(2026, 12, 8, 10, 30, 0, tzinfo=CET)),
            (4, 400000551, datetime(2026, 12, 8, 11, 0, 0, tzinfo=CET)),
        ],
        stock_docs_row=(10782, datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET), 10782),
        stock_levels_row=(datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET), 10, 2299),
    )

    # Verify restaurant 2 (101express) with legacy terminal 9 (`900000003`) vs active terminal 1 (`100042411`)
    r2_payload = seeded["workdays:etterem:2"]
    assert r2_payload["last_closed_business_date"] == "2026-12-07"
    assert r2_payload["last_closed_munkanapid"] == 100002197
    assert r2_payload["open_munkanapids"] == [100002199]
    assert r2_payload["latest_by_datum_szamlakid"] == 100042411
    assert r2_payload["per_terminal_max_szamlakid"] == {"1": 100042411, "9": 900000003}

    wm2 = Watermark(
        source="fruitsys",
        entity="receipts:etterem:2",
        watermark=json.dumps(r2_payload),
        rows_total=counts["receipts:etterem:2"],
    )
    assert wm2.last_business_date == date(2026, 12, 7)
    # CRITICAL: new receipt 100042412 on terminal 1 MUST be considered NEW even though 900000003 > 100042412!
    assert wm2.is_receipt_new_for_terminal(100042412) is True
    assert wm2.is_receipt_new_for_terminal(100042411) is False
    assert wm2.is_receipt_new_for_terminal(900000003) is False
    assert wm2.is_receipt_new_for_terminal(900000004) is True
    assert wm2.is_receipt_new_for_terminal(300000001) is True  # brand-new terminal 3

    # Verify restaurant 4 (101bao) terminal 4 prefix
    assert seeded["workdays:etterem:4"]["per_terminal_max_szamlakid"] == {"4": 400019254}
    assert seeded["workdays:etterem:4"]["last_closed_munkanapid"] == 400000549
    assert seeded["workdays:etterem:4"]["open_munkanapids"] == [400000551]

    # Verify stock_docs & stock_levels
    assert seeded["stock_docs"]["max_stock_doc_id"] == 10782
    assert seeded["stock_docs"]["last_business_date"] == "2026-12-03"
    assert seeded["snapshots"]["last_business_date"] == "2026-12-08"
    assert seeded["snapshots"]["warehouse_count"] == 10
    assert counts["snapshots"] == 2299


def test_postgres_store_bootstrap_watermarks_is_read_only_on_source_and_idempotent() -> None:
    conn = RecordingConnection(
        fetchall_queue=[
            [(1, 1, 100093038, datetime(2026, 12, 8, 12, 38, 53), 93000), (1, 2, 200000013, datetime(2026, 5, 1, 12, 0, 0), 13)],
            [(1, 100093038, 100002280, datetime(2026, 12, 8, 12, 38, 53))],
            [(1, 1, 100002278, datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET), 2278)],
            [(1, 100002278, datetime(2026, 12, 7, 11, 9, 54, tzinfo=CET), datetime(2026, 12, 7, 22, 0, 41, tzinfo=CET))],
            [(1, 100002280, datetime(2026, 12, 8, 11, 0, 13, tzinfo=CET))],
        ],
        fetchone_queue=[
            (10782, datetime(2026, 12, 3, 10, 7, 51, tzinfo=CET), 10782),
            (datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET), 10, 2299),
        ],
    )
    pg = PostgresStore(conn)
    res = pg.bootstrap_watermarks_from_db(dry_run=False)

    assert set(res.seeded.keys()) == {"workdays:etterem:1", "receipts:etterem:1", "stock_docs", "snapshots"}
    # Only writes go to sync_ops.sync_watermarks (idempotent SET rows_total = EXCLUDED.rows_total!)
    writes = [sql for sql, _ in conn.executed if not sql.strip().upper().startswith("SELECT")]
    assert len(writes) == 4
    assert all("INSERT INTO sync_ops.sync_watermarks" in sql for sql in writes)
    assert all("rows_total = EXCLUDED.rows_total" in sql for sql in writes)


def test_in_memory_bootstrap_watermarks_idempotency_no_double_count() -> None:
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
    store.daily_stock_snapshots[(date(2026, 12, 8), 2, 101)] = DailyStockSnapshotRecord(
        snapshot_date=date(2026, 12, 8),
        at=datetime(2026, 12, 8, 23, 59, 0, tzinfo=CET),
        fs_warehouse_id=2,
        fs_ingredient_id=101,
        ingredient_name="Liszt",
        group_name=None,
        book_qty=10,  # type: ignore[arg-type]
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
    wm_first = store.get_watermark(source="fruitsys", entity="receipts:etterem:1")
    r2 = store.bootstrap_watermarks_from_db()
    wm_second = store.get_watermark(source="fruitsys", entity="receipts:etterem:1")

    assert r1.seeded == r2.seeded
    assert wm_first is not None and wm_second is not None
    assert wm_first.rows_total == 1
    assert wm_second.rows_total == 1  # idempotent, no double counting!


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

    monkeypatch.setenv("DATABASE_URL", "postgresql://fake/db")
    monkeypatch.setattr(PostgresStore, "connect", classmethod(lambda cls, url: fake_store))

    # 1. Standalone `init-watermarks`
    rc1 = cli_main(["init-watermarks"])
    assert rc1 == 0
    out1 = json.loads(capsys.readouterr().out)
    assert out1["action"] == "init_watermarks_from_db"
    assert out1["watermarks"]["stock_docs"]["max_stock_doc_id"] == 10782

    # 2. `sync --init-watermarks-from-db` (runs DB-only bootstrap, zero HTTP calls!)
    rc2 = cli_main(["sync", "--init-watermarks-from-db"])
    assert rc2 == 0
    out2 = json.loads(capsys.readouterr().out)
    assert out2["status"] == "succeeded"
    assert out2["entities_seeded"] == 1
