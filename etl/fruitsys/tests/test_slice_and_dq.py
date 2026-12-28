"""Tests for live wire protocols: munkanap irany=0 multi-month, szamlalista20_master storno=0|1 + afa*,
per-warehouse POST keszlet.php, non-fatal kalkulacios HTTP 500, HTML Kendo master pages,
Time Out Market external-POS alert downgrade, DQ, and alerts.
"""

from __future__ import annotations

import io
import json
from datetime import date
from decimal import Decimal
from urllib.parse import parse_qs

import httpx

from fruitsys_etl.alerts import AlertDispatcher, AlertEvent
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.endpoints import EndpointRegistry
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions
from tests.fake_db import InMemoryStore
from tests.fixtures import (
    AUTHENTICATED_INDEX_HTML,
    KESZLET_HTML_SAMPLE,
    RAKTARAK_KENDO_HTML,
    REAL_SAMPLE_RECEIPT_DINEIN,
    REAL_SAMPLE_RECEIPT_WOLT,
)


def test_core_warehouses_and_time_out_market_external_pos_config() -> None:
    settings = Settings.from_env(environ={})
    assert set(settings.core_warehouses.keys()) == {2, 3, 5, 7, 11}
    assert settings.core_warehouses[2].has_external_pos is False
    assert settings.core_warehouses[3].has_external_pos is False
    assert settings.core_warehouses[5].has_external_pos is False
    assert settings.core_warehouses[7].has_external_pos is False
    assert settings.core_warehouses[11].has_external_pos is True
    assert settings.has_external_pos(fs_warehouse_id=11) is True
    assert settings.has_external_pos(fs_warehouse_id=2) is False


def test_live_munkanap_irany0_multi_month_and_szamlalista20_master_with_storno_and_afa() -> None:
    """Verifies exact live wire protocols:
    - POST /raktar/munkanapvalasztas_munkanapfeltolt.php with irany=0 across Nov & Dec
    - GET /raktar/szamlalista20_master.php with tipus=1, valtas=0, size=500, storno=0 AND storno=1
    - Preserves afa* keys in fruitsys_raw.receipts.extra JSONB for analytics.mv_sales_daily!
    """
    munkanap_calls: list[dict[str, list[str]]] = []
    szamla_queries: list[dict[str, str]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        p = request.url.path
        if p == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if p == "/raktar/munkanapvalasztas_munkanapfeltolt.php":
            assert request.method == "POST"
            form = parse_qs(request.content.decode("utf-8"))
            assert form["irany"] == ["0"]
            munkanap_calls.append(form)
            if form["honap"] == ["11"]:
                return httpx.Response(
                    200,
                    json={
                        "munkanapok": [
                            {
                                "nyitas_ido": "2026-11-30 11:00:00",
                                "nyitzar": "2026-11-30 11:00:00 - 2026-11-30 22:00:00",
                                "munkanapid": "100002264",
                                "nap": "30",
                            }
                        ]
                    },
                )
            return httpx.Response(
                200,
                json={
                    "munkanapok": [
                        {
                            "nyitas_ido": "2026-12-08 11:00:13",
                            "nyitzar": "2026-12-08 11:00:13",  # open!
                            "munkanapid": "100002280",
                            "nap": "8",
                        },
                        {
                            "nyitas_ido": "2026-12-07 11:09:54",
                            "nyitzar": "2026-12-07 11:09:54 - 2026-12-07 22:00:41",
                            "munkanapid": "100002278",
                            "nap": "7",
                        },
                    ]
                },
            )
        if p == "/raktar/szamlalista20_master.php":
            params = dict(request.url.params)
            assert params["tipus"] == "1"
            assert params["valtas"] == "0"
            assert params["size"] == "500"
            szamla_queries.append(params)
            if params["idoszak"] == "-1,100002278" and params["storno"] == "0":
                return httpx.Response(
                    200,
                    json={"data": [REAL_SAMPLE_RECEIPT_WOLT, REAL_SAMPLE_RECEIPT_DINEIN], "total": 2},
                )
            if params["idoszak"] == "-1,100002278" and params["storno"] == "1":
                return httpx.Response(
                    200,
                    json={
                        "data": [{**REAL_SAMPLE_RECEIPT_DINEIN, "szamlakid": "100093099"}],
                        "total": 1,
                    },
                )
            return httpx.Response(200, json={"data": [], "total": 0})
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        lookback_days=3,
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    alerts = AlertDispatcher(stream=io.StringIO())
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store, alerts=alerts)

    with client:
        summary = runner.run(
            SyncOptions(
                run_date=date(2026, 12, 8),
                backfill_from=date(2026, 11, 30),
                backfill_to=date(2026, 12, 8),
                only_stages=frozenset({"slices"}),
            )
        )

    assert summary.status == "succeeded"
    # Iterated BOTH Nov (2026, 11) and Dec (2026, 12) with irany=0!
    assert [(c["ev"][0], c["honap"][0]) for c in munkanap_calls] == [("2026", "11"), ("2026", "12")]
    # Dec 8 workday 100002280 is still open -> unclosed_workdays
    assert [wd.fs_workday_id for wd in summary.unclosed_workdays] == [100002280]
    # Dec 7 fetched BOTH storno=0 and storno=1!
    assert any(q["idoszak"] == "-1,100002278" and q["storno"] == "0" for q in szamla_queries)
    assert any(q["idoszak"] == "-1,100002278" and q["storno"] == "1" for q in szamla_queries)
    # Normal + storno receipts landed with afa* preserved in extra JSONB
    assert (1, 100093025) in store.receipts
    assert store.receipts[(1, 100093025)].extra["afa1_1_27"] == 13934
    assert store.receipts[(1, 100093025)].extra["afa5_1_27"] == 4605
    assert store.receipts[(1, 100093099)].is_storno is True
    assert len(store.receipt_lines[(1, 100093025)]) == 7
    # Native 012 watermarks populated!
    wm_wd = store.get_watermark(source="fruitsys", entity="workdays:etterem=1")
    wm_rc = store.get_watermark(source="fruitsys", entity="receipts:etterem=1")
    wm_pref = store.get_watermark(source="fruitsys", entity="receipts:etterem=1:prefix=1")
    assert wm_wd is not None and wm_wd.last_id == 100002278 and wm_wd.last_business_date == date(2026, 12, 7)
    # receipts:etterem=1 tracks latest receipt by datum (21:43:50 -> 100093025),
    # while receipts:etterem=1:prefix=1 tracks max szamlakid for prefix 1 (100093099)!
    assert wm_rc is not None and wm_rc.last_id == 100093025
    assert wm_pref is not None and wm_pref.last_id == 100093099


def test_live_keszlet_post_per_warehouse_and_non_fatal_kalkulacios_http_500() -> None:
    """Verifies:
    - POST /raktar/keszlet.php per warehouse with storage=<wh_id>, date='YYYY-MM-DD 23:59', kiszt='0', raktarankent='1'
    - kalkulacios_query.php returning HTTP 500 is NON-FATAL (logged to sync_errors, run still succeeds!)
    """
    keszlet_posts: list[dict[str, list[str]]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/beszerzesiarlista.php":
            return httpx.Response(200, text=RAKTARAK_KENDO_HTML)
        if request.url.path == "/raktar/kalkulacios_query.php":
            return httpx.Response(500, text="Internal Server Error")
        if request.url.path == "/raktar/keszlet.php":
            assert request.method == "POST"
            form = parse_qs(request.content.decode("utf-8"))
            keszlet_posts.append(form)
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2, 11),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        backoff_schedule_seconds=(),
    )
    store = InMemoryStore()
    alerts = AlertDispatcher(stream=io.StringIO())
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        backoff_schedule=(),
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store, alerts=alerts)

    with client:
        summary = runner.run(
            SyncOptions(run_date=date(2026, 12, 8), only_stages=frozenset({"snapshots"}))
        )

    # Non-fatal kalkulacios HTTP 500 did NOT fail the run!
    assert summary.status == "succeeded"
    assert summary.rows_failed == 0
    assert any(e["entity"] == "kalkulacios_query" for e in store.sync_errors)
    # Per-warehouse POST params verified!
    assert len(keszlet_posts) == 2
    assert [p["storage"][0] for p in keszlet_posts] == ["2", "11"]
    assert all(p["date"] == ["2026-12-08 23:59"] for p in keszlet_posts)
    assert all(p["kiszt"] == ["0"] and p["raktarankent"] == ["1"] for p in keszlet_posts)
    # Snapshots written into daily_stock_snapshots keyed by (snapshot_date, warehouse_id, ingredient_name)
    assert (date(2026, 12, 8), 2, "Ramen tészta [friss]; 160g/adag") in store.daily_stock_snapshots
    assert (date(2026, 12, 8), 11, "Sertés császár [Time Out]; extra") in store.daily_stock_snapshots


def test_time_out_market_external_pos_alerts_downgraded_to_info_while_stock_syncs() -> None:
    run_date = date(2026, 12, 27)
    workdays_by_rest = {
        1: [
            {"munkanapid": 101, "raktarid": 2, "munkanap": "2026-12-26", "lezarva": 0, "forgalom_brutto": "0"},
            {"munkanapid": 102, "raktarid": 2, "munkanap": "2026-12-25", "lezarva": 1, "forgalom_brutto": "100 000,00"},
        ],
        4: [
            {"munkanapid": 401, "raktarid": 11, "munkanap": "2026-12-26", "lezarva": 0, "forgalom_brutto": "0"},
            {"munkanapid": 402, "raktarid": 11, "munkanap": "2026-12-25", "lezarva": 1, "forgalom_brutto": "50 000,00"},
        ],
    }

    def handler(request: httpx.Request) -> httpx.Response:
        p = request.url.path
        if p == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if p == "/raktar/munkanapok_query.php":
            rid = int(request.url.params["etterem"])
            return httpx.Response(200, json=workdays_by_rest[rid])
        if p == "/raktar/szamlalista_query.php":
            return httpx.Response(200, json=[])
        if p == "/raktar/alapanyagmozgas_query.php":
            rid = int(request.url.params["etterem"])
            wh_id = 2 if rid == 1 else 11
            return httpx.Response(
                200,
                json=[{"raktarid": wh_id, "elmeleti_fogyas": "10,0", "tenyleges_fogyas": "20,0"}],
            )
        if p in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if p == "/raktar/keszlet.php":
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1, 4),
        snapshot_warehouse_ids=(11,),
        lookback_days=3,
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    registry = EndpointRegistry()
    registry.apply_overrides(
        overrides_dict={
            "workdays": {"path": "/raktar/munkanapok_query.php", "http_method": "GET"},
            "receipts": {"path": "/raktar/szamlalista_query.php", "http_method": "GET"},
            "stock_movements_usage": {"path": "/raktar/alapanyagmozgas_query.php", "http_method": "GET"},
        }
    )

    alerts = AlertDispatcher(stream=io.StringIO())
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
    runner = FruitSysSyncRunner(
        settings=settings, client=client, store=store, registry=registry, alerts=alerts
    )

    with client:
        runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"snapshots", "slices"})))

    assert (run_date, 11, "Sertés császár [Time Out]; extra") in store.daily_stock_snapshots
    assert store.daily_stock_snapshots[(run_date, 11, "Sertés császár [Time Out]; extra")].book_qty == Decimal("18.00")

    tom_alerts = [a for a in alerts.emitted if a.details.get("fs_warehouse_id") == 11]
    bistro_alerts = [a for a in alerts.emitted if a.details.get("fs_warehouse_id") == 2]

    tom_types = {a.event_type for a in tom_alerts}
    assert {"unclosed_workday", "zero_receipts", "consumption_variance", "receipt_total_deviation"} <= tom_types
    assert all(a.severity == "info" for a in tom_alerts)

    bistro_by_type = {a.event_type: a.severity for a in bistro_alerts}
    assert bistro_by_type["unclosed_workday"] == "P1"
    assert bistro_by_type["zero_receipts"] == "P1"
    assert bistro_by_type["consumption_variance"] == "P1"
    assert bistro_by_type["receipt_total_deviation"] == "P0"


def test_backfill_lookback_and_retry_unclosed_workflow() -> None:
    wd_queries: list[tuple[str, str]] = []
    closed_state = {"201": 0}

    def handler(request: httpx.Request) -> httpx.Response:
        p = request.url.path
        if p == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if p == "/raktar/munkanapok_query.php":
            wd_queries.append((request.url.params["tol"], request.url.params["ig"]))
            return httpx.Response(
                200,
                json=[
                    {"munkanapid": 201, "raktarid": 2, "munkanap": "2026-12-26", "lezarva": closed_state["201"], "forgalom_brutto": "10 000,00"},
                    {"munkanapid": 200, "raktarid": 2, "munkanap": "2026-12-06", "lezarva": 1, "forgalom_brutto": "25 000,00"},
                ],
            )
        if p == "/raktar/szamlalista_query.php":
            wd_id = int(request.url.params["munkanapid"])
            if wd_id == 200:
                return httpx.Response(
                    200,
                    json=[{"szamlakid": 100009001, "raktarid": 2, "szamla_vegosszeg": "25 000,00", "nyomtatkep": "~2x~100~12500~Ramen"}],
                )
            return httpx.Response(
                200,
                json=[{"szamlakid": 100009002, "raktarid": 2, "szamla_vegosszeg": "10 000,00"}],
            )
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        lookback_days=3,
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    registry = EndpointRegistry()
    registry.apply_overrides(
        overrides_dict={
            "workdays": {"path": "/raktar/munkanapok_query.php", "http_method": "GET"},
            "receipts": {"path": "/raktar/szamlalista_query.php", "http_method": "GET"},
        }
    )
    store = InMemoryStore()
    alerts = AlertDispatcher(stream=io.StringIO())
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(
        settings=settings, client=client, store=store, registry=registry, alerts=alerts
    )

    with client:
        runner.run(
            SyncOptions(
                run_date=date(2026, 12, 27),
                backfill_from=date(2026, 12, 6),
                only_stages=frozenset({"slices"}),
            )
        )
        assert wd_queries[0] == ("2026-12-06", "2026-12-27")
        assert (1, 100009001) in store.receipts
        assert (1, 100009002) not in store.receipts

        closed_state["201"] = 1
        runner.run(SyncOptions(run_date=date(2026, 12, 27), retry_unclosed=True))
        assert (1, 100009002) in store.receipts
        wm = store.get_watermark(source="fruitsys", entity="workdays:etterem=1")
        assert wm is not None
        assert wm.last_business_date == date(2026, 12, 26)


def test_dq_anomaly_flagging_on_keszlet_snapshot() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    alerts = AlertDispatcher(stream=io.StringIO())
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store, alerts=alerts)

    run_date = date(2026, 12, 26)
    with client:
        summary = runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"snapshots"})))

    assert store.daily_stock_snapshots[(run_date, 5, 'Sáfrány [teszt "idézőjel"]')].dq_flag == "P0:UNIT_PRICE_ANOMALY_G_ML"
    assert store.daily_stock_snapshots[(run_date, 7, "Wagyu marha")].dq_flag == (
        "P0:STOCK_VALUE_EXTREME;P1:QTY_EXTREME_KG_L"
    )
    assert store.daily_stock_snapshots[(run_date, 3, "Újhagyma")].dq_flag == "P1:NEGATIVE_STOCK_EXTREME"
    assert store.daily_stock_snapshots[(run_date, 2, "Ramen tészta [friss]; 160g/adag")].dq_flag is None
    assert store.daily_stock_snapshots[(run_date, 11, "Sertés császár [Time Out]; extra")].dq_flag is None
    # ETL DQ flags tagged source='fruitsys_etl' so analytics.rebuild_dq_flags() won't delete them!
    assert all(f["source"] == "fruitsys_etl" for f in store.dq_flags)

    p0_alert_codes = {a.details.get("code") for a in alerts.emitted if a.event_type == "dq_p0_anomaly"}
    assert p0_alert_codes == {"UNIT_PRICE_ANOMALY_G_ML", "STOCK_VALUE_EXTREME"}
    assert len(summary.dq_issues) == 4


def test_webhook_slack_and_telegram_alert_payload_formatting() -> None:
    received: list[tuple[str, dict[str, object]]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        received.append((str(request.url), json.loads(request.content.decode("utf-8"))))
        return httpx.Response(200, json={"ok": True})

    stream = io.StringIO()
    dispatcher = AlertDispatcher(
        webhook_url="https://hooks.example.test/generic",
        slack_webhook_url="https://hooks.slack.test/services/T0/B0/XYZ",
        telegram_bot_token="12345:TEST_TOKEN",
        telegram_chat_id="-100999",
        stream=stream,
        transport=httpx.MockTransport(handler),
    )
    ev = AlertEvent(
        severity="P0",
        event_type="auth_failure",
        title="FruitSys authentication failure",
        message="Re-login cap reached",
        details={"relogin_attempts": 2},
    )
    dispatcher.emit(ev)

    assert len(received) == 3
    assert received[0][0] == "https://hooks.example.test/generic"
    assert received[1][0] == "https://hooks.slack.test/services/T0/B0/XYZ"
    assert received[2][0] == "https://api.telegram.org/bot12345:TEST_TOKEN/sendMessage"


def test_master_endpoints_html_kendo_datasource_and_idempotent_sync() -> None:
    registry = EndpointRegistry()
    assert len(registry.by_category("master")) == 14
    assert len(registry.by_category("recipe")) == 1
    assert len(registry.by_category("snapshot")) == 3
    assert len(registry.by_category("stock_doc")) == 2
    assert len(registry.by_category("sales")) == 3
    # Verify HTML Kendo dataSource pages configured correctly
    for html_ep in ("raktarak", "alapanyagcsoportok", "szallitok", "beszerzesiarlista"):
        assert registry.get(html_ep).response_format == "html_kendo_datasource"
    # Verify live-confirmed report endpoints recorded in endpoints.py
    assert registry.get("daily_closing_payments").discovered_path == "/raktar/zaras/osszevont.php"
    assert registry.get("product_modifier_sales").discovered_path == "/raktar/termek_forgalomfr_master.php"
    assert registry.get("product_modifier_sales").default_params["modifier_path"] == "/raktar/modosito_master.php"
    assert registry.get("channel_delivery_sales").discovered_path == "/raktar/zaras/ertekesites_csatornankent.php"
    assert registry.get("stock_movements_usage").discovered_path == "/raktar/amozgas_master.php"

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {
            "/raktar/raktarak.php",
            "/raktar/alapanyagcsoportok.php",
            "/raktar/szallitok.php",
        }:
            return httpx.Response(200, text=RAKTARAK_KENDO_HTML)
        return httpx.Response(200, json=[{"id": 1, "nev": "sample"}])

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1, 2),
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
    with client:
        s1 = runner.run(SyncOptions(run_date=date(2026, 12, 27), only_stages=frozenset({"master"})))
        assert s1.status == "succeeded"
        assert s1.rows_upserted > 0
        assert len(store.master_rows[("raktarak", "global")]) == 5

        s2 = runner.run(SyncOptions(run_date=date(2026, 12, 27), only_stages=frozenset({"master"})))
        assert s2.status == "succeeded"
        assert s2.rows_upserted == 0
        assert s2.rows_skipped == s1.rows_upserted


def test_historical_keszlet_backfill_skips_existing_dates_and_only_updates_stock_levels_on_latest() -> None:
    """Regression test for Bug 3:
    - Iterates backfill_from..backfill_to and skips dates already in daily_stock_snapshots
    - Always refreshes backfill_to (latest date) even if already present
    - ONLY updates fruitsys.stock_levels on the latest snapshot date (never duplicates historical rows)
    """
    from fruitsys_etl.parsers import extract_keszlet_griddata, parse_daily_stock_snapshot

    keszlet_dates_requested: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            assert request.method == "POST"
            form = parse_qs(request.content.decode("utf-8"))
            keszlet_dates_requested.append(form["date"][0])
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    sample_rows = extract_keszlet_griddata(KESZLET_HTML_SAMPLE)
    # Pre-populate 2026-12-08, 2026-12-09, and 2026-12-11 (latest) in daily_stock_snapshots
    for seeded_d in (date(2026, 12, 8), date(2026, 12, 9), date(2026, 12, 11)):
        recs = [
            parse_daily_stock_snapshot(r, snapshot_date=seeded_d)
            for r in sample_rows
        ]
        store.upsert_daily_stock_snapshots(recs, update_stock_levels=False)
    store.stock_levels_dates_updated.clear()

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

    with client:
        summary = runner.run(
            SyncOptions(
                run_date=date(2026, 12, 11),
                backfill_from=date(2026, 12, 8),
                backfill_to=date(2026, 12, 11),
                only_stages=frozenset({"snapshots"}),
            )
        )

    assert summary.status == "succeeded"
    # 2026-12-08 and 2026-12-09 were skipped; 2026-12-10 was missing and fetched;
    # 2026-12-11 (backfill_to) was always refreshed!
    assert keszlet_dates_requested == ["2026-12-10 23:59", "2026-12-11 23:59"]
    # daily_stock_snapshots now contains all 4 dates including newly filled 2026-12-10
    assert store.get_existing_snapshot_dates(
        start_date=date(2026, 12, 8), end_date=date(2026, 12, 11)
    ) == {date(2026, 12, 8), date(2026, 12, 9), date(2026, 12, 10), date(2026, 12, 11)}
    # fruitsys.stock_levels was ONLY updated for the latest date (2026-12-11), NOT 2026-12-10!
    assert store.stock_levels_dates_updated == [date(2026, 12, 11)]
    assert {d for (d, _, _) in store.stock_levels} == {date(2026, 12, 11)}


def test_refresh_snapshot_date_force_refetches_historical_without_touching_stock_levels_or_dq_flags() -> None:
    """Verify --refresh-snapshot-date 2026-12-08 --only snapshots:
    - Force-fetches 2026-12-08 even though 2026-12-08 already exists in daily_stock_snapshots
    - Upserts updated values into daily_stock_snapshots for 2026-12-08
    - Does NOT overwrite stock_levels (which stays at today 2026-12-28)
    - Does NOT insert historical rows into sync_ops.dq_flags (or erase today's existing flags)
    """
    from fruitsys_etl.parsers import extract_keszlet_griddata, parse_daily_stock_snapshot

    requests_seen: list[tuple[str, str]] = []
    updated_keszlet_html = KESZLET_HTML_SAMPLE.replace('"24,50"', '"99,00"')

    def handler(request: httpx.Request) -> httpx.Response:
        requests_seen.append((request.method, request.url.path))
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/keszlet.php":
            form = parse_qs(request.content.decode("utf-8"))
            assert form["date"] == ["2026-12-08 23:59"]
            return httpx.Response(200, text=updated_keszlet_html)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    sample_rows = extract_keszlet_griddata(KESZLET_HTML_SAMPLE)
    # Pre-seed BOTH 2026-12-08 (old value 24.50) and 2026-12-28 (today in stock_levels)
    store.upsert_daily_stock_snapshots(
        [parse_daily_stock_snapshot(r, snapshot_date=date(2026, 12, 8)) for r in sample_rows],
        update_stock_levels=False,
    )
    store.upsert_daily_stock_snapshots(
        [parse_daily_stock_snapshot(r, snapshot_date=date(2026, 12, 28)) for r in sample_rows],
        update_stock_levels=True,
    )
    store.stock_levels_dates_updated.clear()
    # Pre-seed a current-day fruitsys_etl DQ flag to prove historical refresh doesn't touch or duplicate dq_flags
    store.record_dq_flag(
        severity="P0",
        kind="EXISTING_TODAY_FLAG",
        entity_type="daily_stock_snapshot",
        entity_ref="today:1",
        business_date=date(2026, 12, 28),
        label="Today flag",
    )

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

    with client:
        summary = runner.run(
            SyncOptions(
                run_date=date(2026, 12, 28),
                refresh_snapshot_dates=(date(2026, 12, 8),),
                only_stages=frozenset({"snapshots"}),
            )
        )

    assert summary.status == "succeeded"
    # Strictly fetched keszlet.php (skipped beszerzesiarlista & kalkulacios_query for historical refresh)
    non_login_paths = [p for m, p in requests_seen if not (m == "POST" and p == "/raktar/index.php")]
    assert non_login_paths == ["/raktar/keszlet.php"]
    # 2026-12-08 snapshot was updated from 24.50 -> 99.00!
    assert (
        store.daily_stock_snapshots[(date(2026, 12, 8), 2, "Ramen tészta [friss]; 160g/adag")].book_qty
        == Decimal("99.00")
    )
    # stock_levels was NOT overwritten — stays cleanly on 2026-12-28!
    assert store.stock_levels_dates_updated == []
    assert {d for (d, _, _) in store.stock_levels} == {date(2026, 12, 28)}
    # sync_ops.dq_flags was NOT spammed with historical 2026-12-08 flags and preserved today's flag!
    assert len(store.dq_flags) == 1
    assert store.dq_flags[0]["kind"] == "EXISTING_TODAY_FLAG"


def test_daily_etl_dq_flags_replace_prior_fruitsys_etl_flags_without_accumulating() -> None:
    """Consecutive daily runs replace prior source='fruitsys_etl' DQ flags instead of accumulating duplicates,
    while leaving non-ETL flags (e.g. source='analytics.rebuild') intact.
    """

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    # Seed an analytics.rebuild flag that must NOT be deleted by fruitsys_etl
    store.dq_flags.append(
        {
            "severity": "P1",
            "kind": "ANALYTICS_RULE",
            "entity_type": "stock",
            "entity_ref": "a1",
            "source": "analytics.rebuild",
        }
    )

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

    with client:
        runner.run(SyncOptions(run_date=date(2026, 12, 27), only_stages=frozenset({"snapshots"})))
        etl_flags_after_run1 = [f for f in store.dq_flags if f["source"] == "fruitsys_etl"]
        assert len(etl_flags_after_run1) == 4

        runner.run(SyncOptions(run_date=date(2026, 12, 28), only_stages=frozenset({"snapshots"})))
        etl_flags_after_run2 = [f for f in store.dq_flags if f["source"] == "fruitsys_etl"]
        analytics_flags = [f for f in store.dq_flags if f["source"] == "analytics.rebuild"]
        assert len(etl_flags_after_run2) == 4
        assert all(f["business_date"] == date(2026, 12, 28) for f in etl_flags_after_run2)
        assert len(analytics_flags) == 1
