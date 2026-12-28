"""Tests for 1-based paginated tranzakcio_lista/tetel, 110-day backdating delta, and multi-warehouse lines."""

from __future__ import annotations

import io
from datetime import date
from decimal import Decimal

import httpx

from fruitsys_etl.alerts import AlertDispatcher
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.endpoints import EndpointRegistry
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions
from tests.fake_db import InMemoryStore
from tests.fixtures import AUTHENTICATED_INDEX_HTML


def test_110_day_backdating_detector_1_based_pagination_and_multi_warehouse_lines() -> None:
    run_date = date(2026, 12, 27)
    lista_pages_seen: list[tuple[int, int]] = []
    tetel_calls: list[int] = []

    headers_state = [
        {
            "tranzakciolistaid": 1001,
            "tranzakciotipus": "bevetelezes",
            "szamlaszam": "BEV-1001",
            "datum": "2026-12-20",
            "raktarid": 2,
            "lezarva": 1,
            "osszeg": "50 000,00",
            "brutto": "63 500,00",
        },
        {
            "tranzakciolistaid": 1002,
            "tranzakciotipus": "bevetelezes",
            "szamlaszam": "BEV-1002",
            "datum": "2026-09-23",
            "raktarid": 11,
            "lezarva": 1,
            "osszeg": "120 000,00",
            "brutto": "152 400,00",
        },
        {
            "tranzakciolistaid": 1003,
            "tranzakciotipus": "atvetelezes",
            "szamlaszam": "AT-1003",
            "datum": "2026-09-13",
            "forras_raktarid": 7,
            "celraktarid": 11,
            "lezarva": 0,
            "osszeg": "80 000,00",
            "brutto": "101 600,00",
        },
        {
            "tranzakciolistaid": 1004,
            "tranzakciotipus": "bevetelezes",
            "szamlaszam": "BEV-1004",
            "datum": "2026-09-08",
            "raktarid": 3,
            "lezarva": 1,
            "osszeg": "30 000,00",
            "brutto": "38 100,00",
        },
    ]

    lines_by_doc = {
        1001: [
            {
                "sorszam": 1,
                "raktarid": 2,
                "raktarnev": "Bistro Raktár",
                "alapanyagnev": "Liszt",
                "me": "kg",
                "mennyiseg": "25,00",
                "netto_egysegar": "400,00",
                "netto": "10 000,00",
            }
        ],
        1002: [
            {
                "sorszam": 1,
                "raktarid": 11,
                "raktarnev": "Time Out Market",
                "alapanyagnev": "Csirkecomb",
                "me": "kg",
                "mennyiseg": "30,00",
                "netto_egysegar": "2 000,00",
                "netto": "60 000,00",
            },
            {
                "sorszam": 2,
                "raktarid": 7,
                "raktarnev": "TiKk Raktár",
                "alapanyagnev": "Szójaszósz",
                "me": "l",
                "mennyiseg": "10,00",
                "netto_egysegar": "1 500,00",
                "netto": "15 000,00",
            },
        ],
        1003: [
            {
                "sorszam": 1,
                "raktarid": 7,
                "alapanyagnev": "Alaplé",
                "me": "l",
                "mennyiseg": "40,00",
                "netto_egysegar": "2 000,00",
                "netto": "80 000,00",
            }
        ],
        1004: [
            {
                "sorszam": 1,
                "raktarid": 3,
                "alapanyagnev": "Só",
                "me": "kg",
                "mennyiseg": "10,00",
                "netto_egysegar": "300,00",
                "netto": "3 000,00",
            }
        ],
        1005: [
            {
                "sorszam": 1,
                "raktarid": 11,
                "alapanyagnev": "Rizs",
                "me": "kg",
                "mennyiseg": "20,00",
                "netto_egysegar": "900,00",
                "netto": "18 000,00",
            }
        ],
    }

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/tranzakcio_lista.php":
            p_idx = int(request.url.params["pageIndex"])
            p_sz = int(request.url.params["size"])
            assert p_idx >= 1 and p_sz > 0  # NEVER pageIndex=-1!
            lista_pages_seen.append((p_idx, p_sz))
            start = (p_idx - 1) * p_sz
            return httpx.Response(
                200,
                json={"data": headers_state[start : start + p_sz], "total": len(headers_state)},
            )
        if request.url.path == "/raktar/tranzakcio_tetel.php":
            p_idx = int(request.url.params["pageIndex"])
            p_sz = int(request.url.params["size"])
            assert p_idx >= 1 and p_sz == 500
            doc_id = int(request.url.params["masterfilter"])
            tetel_calls.append(doc_id)
            return httpx.Response(
                200,
                json={"data": lines_by_doc[doc_id], "total": len(lines_by_doc[doc_id])},
            )
        return httpx.Response(404)

    settings = Settings(username="ro", password="pw", rate_limit_min_ms=0, rate_limit_max_ms=0)
    # Use page size 2 to force multi-page 1-based pagination across 4 -> 5 docs!
    registry = EndpointRegistry()
    registry.apply_overrides(overrides_dict={"tranzakcio_lista": {"default_params": {"size": 2}}})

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
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store, registry=registry)

    with client:
        s1 = runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"stock_docs"})))
        assert lista_pages_seen == [(1, 2), (2, 2)]
        assert sorted(s1.stock_docs_delta_ids) == [1001, 1002, 1003, 1004]
        assert sorted(tetel_calls) == [1001, 1002, 1003, 1004]

        assert store.stock_doc_lines[1002][1].fs_warehouse_id == 11
        assert store.stock_doc_lines[1002][1].warehouse_name == "Time Out Market"
        assert store.stock_doc_lines[1002][2].fs_warehouse_id == 7
        assert store.stock_doc_lines[1002][2].warehouse_name == "TiKk Raktár"

        # Round 2: mutate 3 backdated docs + add 1 new doc; leave 1001 UNCHANGED
        tetel_calls.clear()
        lista_pages_seen.clear()
        headers_state[1] = {**headers_state[1], "osszeg": "125 000,00"}
        headers_state[2] = {**headers_state[2], "lezarva": 1}
        headers_state[3] = {**headers_state[3], "datum": "2026-09-09"}
        headers_state.append(
            {
                "tranzakciolistaid": 1005,
                "tranzakciotipus": "bevetelezes",
                "szamlaszam": "BEV-1005",
                "datum": "2026-12-27",
                "raktarid": 11,
                "lezarva": 1,
                "osszeg": "18 000,00",
                "brutto": "22 860,00",
            }
        )

        s2 = runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"stock_docs"})))
        assert lista_pages_seen == [(1, 2), (2, 2), (3, 2)]
        assert sorted(s2.stock_docs_delta_ids) == [1002, 1003, 1004, 1005]
        assert sorted(tetel_calls) == [1002, 1003, 1004, 1005]
        assert store.stock_docs[1002].net_total == Decimal("125000.00")
        assert store.stock_docs[1003].closed is True
        assert store.stock_docs[1004].doc_date == date(2026, 9, 9)
        assert store.stock_docs[1005].to_warehouse_id == 11


def test_stock_doc_line_dq_flags_unit_price_and_bulk_qty_anomalies() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/tranzakcio_lista.php":
            return httpx.Response(
                200,
                json=[
                    {
                        "tranzakciolistaid": 2001,
                        "tranzakciotipus": "bevetelezes",
                        "datum": "2026-12-26",
                        "raktarid": 2,
                        "lezarva": 1,
                        "osszeg": "500 000,00",
                    }
                ],
            )
        if request.url.path == "/raktar/tranzakcio_tetel.php":
            return httpx.Response(
                200,
                json=[
                    {
                        "sorszam": 1,
                        "raktarid": 2,
                        "alapanyagnev": "Szezámolaj",
                        "me": "ml",
                        "mennyiseg": "500,00",
                        "netto_egysegar": "75,00",
                    },
                    {
                        "sorszam": 2,
                        "raktarid": 2,
                        "alapanyagnev": "Liszt",
                        "me": "kg",
                        "mennyiseg": "750,00",
                        "netto_egysegar": "350,00",
                    },
                ],
            )
        return httpx.Response(404)

    settings = Settings(username="ro", password="pw", rate_limit_min_ms=0, rate_limit_max_ms=0)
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
        runner.run(SyncOptions(run_date=date(2026, 12, 27), only_stages=frozenset({"stock_docs"})))

    assert store.stock_doc_lines[2001][1].dq_flag == "P0:UNIT_PRICE_ANOMALY_G_ML"
    assert store.stock_doc_lines[2001][2].dq_flag == "P1:QTY_EXTREME_KG_L"
    assert any(
        a.severity == "P0" and a.details.get("code") == "UNIT_PRICE_ANOMALY_G_ML"
        for a in alerts.emitted
    )


def test_stock_doc_lines_never_wiped_on_parse_failure_and_missing_lines_self_heal() -> None:
    """Regression test for Bug 2:
    1. If raw_lines is non-empty but 0 lines parse, existing stock_doc_lines MUST NOT be wiped.
    2. If a stock_doc header exists with 0 rows in stock_doc_lines, unchanged header still triggers
       tranzakcio_tetel fetch on re-run so missing lines self-heal automatically.
    """
    run_date = date(2026, 12, 27)
    tetel_calls: list[int] = []
    mode = {"phase": "missing_lines_self_heal"}

    live_header = {
        "tranzakciolistaid": 10065,
        "tranzakciotipus": "bevetelezes",
        "szamlaszam": "INV-10065",
        "datum": "2026-12-20",
        "raktarid": 7,
        "lezarva": 1,
        "osszeg": "1 210,00",
        "brutto": "1 536,70",
    }
    live_line = {
        "bertek": 1536.7,
        "nertek": 1210,
        "afa_nev": "Etel",
        "tetelar": "6.05",
        "btetelar": 7.6835,
        "raktarid": "7",
        "afa_ertek": "27",
        "mennyiseg": 200,
        "raktarnev": "TiKk Raktár",
        "alapanyag_neve": "Pecorino",
        "tranzakciolista_id": "10065",
        "alapanyag_kiszereles_nev": "g",
    }
    bad_line = {
        "alapanyag_neve": "Broken",
        "mennyiseg": "NOT_A_NUMBER",
    }

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/tranzakcio_lista.php":
            hdr = dict(live_header)
            if mode["phase"] == "parse_failure_no_wipe":
                hdr["megjegyzes"] = "header-updated-forcing-refetch"
            return httpx.Response(200, json={"data": [hdr], "total": 1})
        if request.url.path == "/raktar/tranzakcio_tetel.php":
            doc_id = int(request.url.params["masterfilter"])
            tetel_calls.append(doc_id)
            if mode["phase"] == "missing_lines_self_heal":
                return httpx.Response(200, json={"data": [live_line], "total": 1})
            return httpx.Response(200, json={"data": [bad_line], "total": 1})
        return httpx.Response(404)

    settings = Settings(username="ro", password="pw", rate_limit_min_ms=0, rate_limit_max_ms=0)
    store = InMemoryStore()
    # Pre-seed header 10065 with ZERO lines in store.stock_doc_lines (simulating Run #1 failure)
    from fruitsys_etl.parsers import parse_stock_doc_header

    store.upsert_stock_doc(parse_stock_doc_header(live_header))
    assert 10065 in store.stock_docs
    assert 10065 not in store.stock_doc_lines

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
        # Phase 1: Unchanged header + 0 lines -> self-heals by fetching tranzakcio_tetel!
        s1 = runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"stock_docs"})))
        assert s1.stock_docs_delta_ids == [10065]
        assert tetel_calls == [10065]
        assert len(store.stock_doc_lines[10065]) == 1
        healed = store.stock_doc_lines[10065][1]
        assert healed.ingredient_name == "Pecorino"
        assert healed.unit_code == "g"
        assert healed.unit_price_net == Decimal("6.05")
        assert healed.unit_price_gross == Decimal("7.6835")
        assert healed.line_net == Decimal("1210")
        assert healed.line_gross == Decimal("1536.7")
        assert healed.fs_warehouse_id == 7

        # Phase 2: Header mutates and tetel returns unparseable rows -> NEVER wipe existing lines!
        tetel_calls.clear()
        mode["phase"] = "parse_failure_no_wipe"
        s2 = runner.run(SyncOptions(run_date=run_date, only_stages=frozenset({"stock_docs"})))
        assert s2.stock_docs_delta_ids == [10065]
        assert tetel_calls == [10065]
        assert len(store.stock_doc_lines[10065]) == 1
        assert store.stock_doc_lines[10065][1].ingredient_name == "Pecorino"
