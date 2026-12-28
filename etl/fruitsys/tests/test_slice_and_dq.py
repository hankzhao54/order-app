"""Tests for etterem x munkanapid slices (real confirmed endpoints + overrides),
Time Out Market external POS downgrade, historical keszlet POST, DQ, and alerts.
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
    REAL_SAMPLE_RECEIPT_DINEIN,
    REAL_SAMPLE_RECEIPT_WOLT,
    SZAMLALISTA20_HONAPOK_HTML,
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


def test_confirmed_szamlalista20_and_honapok_slice_sync_end_to_end() -> None:
    """Tests the REAL mined endpoints directly out of the box (no overrides needed!):
    - /raktar/szamlalista20.php (var honapok)
    - /raktar/szamlalista20_master.php (paginated receipts + storno=0|1 + nyomtatkep lines)
    """
    seen_szamla_queries: list[dict[str, str]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        p = request.url.path
        if p == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if p == "/raktar/szamlalista20.php":
            return httpx.Response(200, text=SZAMLALISTA20_HONAPOK_HTML)
        if p == "/raktar/szamlalista20_master.php":
            params = dict(request.url.params)
            seen_szamla_queries.append(params)
            if params.get("storno") == "0" and params.get("idoszak") == "-1,100002278":
                return httpx.Response(
                    200,
                    json={"data": [REAL_SAMPLE_RECEIPT_WOLT, REAL_SAMPLE_RECEIPT_DINEIN], "total": 2},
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
                backfill_from=date(2026, 12, 7),
                backfill_to=date(2026, 12, 8),
                only_stages=frozenset({"slices"}),
            )
        )

    assert summary.status == "succeeded"
    # Workday 100002280 (Dec 8) is still open -> tracked in unclosed_workdays, not fetched for receipts
    assert [wd.fs_workday_id for wd in summary.unclosed_workdays] == [100002280]
    # Workday 100002278 (Dec 7) is closed -> fetched with storno=0 and storno=1!
    assert any(q["idoszak"] == "-1,100002278" and q["storno"] == "0" for q in seen_szamla_queries)
    assert any(q["idoszak"] == "-1,100002278" and q["storno"] == "1" for q in seen_szamla_queries)
    # Both real receipts landed in `fruitsys_raw.receipts` and parsed into `fruitsys.receipt_lines`
    assert (1, 100093025) in store.receipts
    assert (1, 100093024) in store.receipts
    assert len(store.receipt_lines[(1, 100093025)]) == 7
    assert len(store.receipt_lines[(1, 100093024)]) == 6
    # Watermark captures structured multi-terminal JSON
    wm = store.get_watermark(source="fruitsys", entity="workdays:etterem:1")
    assert wm is not None
    assert wm.last_business_date == date(2026, 12, 7)
    assert wm.per_terminal_max_szamlakid == {"1": 100093025}
    assert wm.open_munkanapids == (100002280,)


def test_historical_keszlet_posts_confirmed_storage_date_kiszt_raktarankent() -> None:
    captured_form: dict[str, list[str]] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            assert request.method == "POST"
            captured_form.update(parse_qs(request.content.decode("utf-8")))
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        snapshot_warehouse_ids=(2, 3, 5, 7, 11),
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
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store, alerts=AlertDispatcher(stream=io.StringIO()))

    with client:
        runner.run(
            SyncOptions(
                run_date=date(2026, 12, 8),
                only_stages=frozenset({"snapshots"}),
                historical_keszlet=True,
            )
        )

    assert captured_form["storage"] == ["2,3,5,7,11"]
    assert captured_form["date"] == ["2026-12-08 23:59:00"]
    assert captured_form["kiszt"] == ["1"]
    assert captured_form["raktarankent"] == ["1"]
    assert (date(2026, 12, 8), 2, 101) in store.daily_stock_snapshots


def test_time_out_market_external_pos_alerts_downgraded_to_info_while_stock_syncs() -> None:
    run_date = date(2026, 12, 27)
    workdays_by_rest = {
        1: [
            {
                "munkanapid": 101,
                "raktarid": 2,
                "munkanap": "2026-12-26",
                "lezarva": 0,
                "forgalom_brutto": "0",
            },
            {
                "munkanapid": 102,
                "raktarid": 2,
                "munkanap": "2026-12-25",
                "lezarva": 1,
                "forgalom_brutto": "100 000,00",
            },
        ],
        4: [
            {
                "munkanapid": 401,
                "raktarid": 11,
                "munkanap": "2026-12-26",
                "lezarva": 0,
                "forgalom_brutto": "0",
            },
            {
                "munkanapid": 402,
                "raktarid": 11,
                "munkanap": "2026-12-25",
                "lezarva": 1,
                "forgalom_brutto": "50 000,00",
            },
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

    stream = io.StringIO()
    alerts = AlertDispatcher(stream=stream)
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

    assert (run_date, 11, 102) in store.daily_stock_snapshots
    assert store.daily_stock_snapshots[(run_date, 11, 102)].book_qty == Decimal("18.00")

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
                    {
                        "munkanapid": 201,
                        "raktarid": 2,
                        "munkanap": "2026-12-26",
                        "lezarva": closed_state["201"],
                        "forgalom_brutto": "10 000,00",
                    },
                    {
                        "munkanapid": 200,
                        "raktarid": 2,
                        "munkanap": "2026-12-06",
                        "lezarva": 1,
                        "forgalom_brutto": "25 000,00",
                    },
                ],
            )
        if p == "/raktar/szamlalista_query.php":
            wd_id = int(request.url.params["munkanapid"])
            if wd_id == 200:
                return httpx.Response(
                    200,
                    json=[
                        {
                            "szamlakid": 100009001,
                            "raktarid": 2,
                            "szamla_vegosszeg": "25 000,00",
                            "nyomtatkep": "~2x~100~12500~Ramen",
                        }
                    ],
                )
            return httpx.Response(
                200,
                json=[
                    {
                        "szamlakid": 100009002,
                        "raktarid": 2,
                        "szamla_vegosszeg": "10 000,00",
                    }
                ],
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
        wm = store.get_watermark(source="fruitsys", entity="workdays:etterem:1")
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
        username="ro", password="pw", restaurant_ids=(1,), rate_limit_min_ms=0, rate_limit_max_ms=0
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

    assert store.daily_stock_snapshots[(run_date, 5, 103)].dq_flag == "P0:UNIT_PRICE_ANOMALY_G_ML"
    assert store.daily_stock_snapshots[(run_date, 7, 104)].dq_flag == (
        "P0:STOCK_VALUE_EXTREME;P1:QTY_EXTREME_KG_L"
    )
    assert store.daily_stock_snapshots[(run_date, 3, 105)].dq_flag == "P1:NEGATIVE_STOCK_EXTREME"
    assert store.daily_stock_snapshots[(run_date, 2, 101)].dq_flag is None
    assert store.daily_stock_snapshots[(run_date, 11, 102)].dq_flag is None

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
    assert received[0][1]["severity"] == "P0"
    assert received[1][0] == "https://hooks.slack.test/services/T0/B0/XYZ"
    assert "[P0]" in str(received[1][1]["text"])
    assert received[2][0] == "https://api.telegram.org/bot12345:TEST_TOKEN/sendMessage"
    assert received[2][1]["chat_id"] == "-100999"


def test_master_endpoints_catalog_and_idempotent_sync() -> None:
    registry = EndpointRegistry()
    assert len(registry.by_category("master")) == 14
    assert len(registry.by_category("recipe")) == 1
    assert len(registry.by_category("snapshot")) == 3
    assert len(registry.by_category("stock_doc")) == 2
    assert len(registry.by_category("sales")) == 3  # newly confirmed from legacy_discovery_dump!
    assert registry.get("workdays").verified is True
    assert registry.get("receipts").path == "/raktar/szamlalista20_master.php"
    assert registry.get("receipt_payments").path == "/raktar/szamlalista_master.php"

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/raktarak.php":
            return httpx.Response(
                200,
                json=[
                    {"raktarid": 2, "nev": "Bistro"},
                    {"raktarid": 3, "nev": "Tigris"},
                    {"raktarid": 5, "nev": "Neo"},
                    {"raktarid": 7, "nev": "TiKk"},
                    {"raktarid": 11, "nev": "Time Out Market"},
                ],
            )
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
        assert ("raktarak", "{}", 0) in store.raw_pages

        # Second run with identical payload skips unchanged raw pages & master rewrites!
        s2 = runner.run(SyncOptions(run_date=date(2026, 12, 27), only_stages=frozenset({"master"})))
        assert s2.status == "succeeded"
        assert s2.rows_upserted == 0
        assert s2.rows_skipped == s1.rows_upserted
