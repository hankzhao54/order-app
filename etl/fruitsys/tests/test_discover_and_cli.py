"""Tests for read-only discover_endpoints probe and CLI parser/dry-run."""

from __future__ import annotations

import json
from datetime import date

import httpx

from fruitsys_etl.cli import build_parser
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.discover_endpoints import discover_endpoints
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions
from tests.fixtures import (
    AUTHENTICATED_INDEX_HTML,
    DISCOVERY_PAGE_CSATORNA,
    DISCOVERY_PAGE_FIZETESBONTAS,
    DISCOVERY_PAGE_MOZGAS,
    DISCOVERY_PAGE_MUNKANAPOK,
    DISCOVERY_PAGE_SZAMLALISTA,
    DISCOVERY_PAGE_TERMEKFORGALOM,
    KESZLET_HTML_SAMPLE,
)


def test_discover_endpoints_is_strictly_read_only_and_extracts_kendo_and_keszlet() -> None:
    methods_seen: list[tuple[str, str]] = []
    pages = {
        "/raktar/index.php": AUTHENTICATED_INDEX_HTML,
        "/raktar/munkanapok.php": DISCOVERY_PAGE_MUNKANAPOK,
        "/raktar/szamlalista20.php": DISCOVERY_PAGE_SZAMLALISTA,
        "/raktar/fizetesbontas.php": DISCOVERY_PAGE_FIZETESBONTAS,
        "/raktar/termek_forgalomfr.php": DISCOVERY_PAGE_TERMEKFORGALOM,
        "/raktar/ertekesites_csatornankent.php": DISCOVERY_PAGE_CSATORNA,
        "/raktar/amozgas.php": DISCOVERY_PAGE_MOZGAS,
        "/raktar/keszlet.php": KESZLET_HTML_SAMPLE,
    }

    def handler(request: httpx.Request) -> httpx.Response:
        methods_seen.append((request.method, request.url.path))
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        html = pages.get(request.url.path)
        if html is not None:
            return httpx.Response(200, text=html)
        return httpx.Response(404)

    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    with client:
        report = discover_endpoints(client)

    non_login = [m for m in methods_seen if not (m[0] == "POST" and m[1] == "/raktar/index.php")]
    assert all(method == "GET" for method, _ in non_login)

    assert report.suggested_overrides == {
        "workdays": {"path": "/raktar/munkanapvalasztas_munkanapfeltolt.php"},
        "receipts": {"path": "/raktar/szamlalista20_master.php"},
        "daily_closing_payments": {"path": "/raktar/fizetesbontas_master.php"},
        "product_modifier_sales": {"path": "/raktar/termek_forgalomfr_master.php"},
        "channel_delivery_sales": {"path": "/raktar/zaras/ertekesites_csatornankent.php"},
        "stock_movements_usage": {"path": "/raktar/amozgas_master.php"},
    }
    assert len(report.keszlet_forms) == 1
    assert report.keszlet_datepickers == ["ido"]

    md = report.to_markdown()
    assert "# FruitSys Read-Only Endpoint Discovery Report" in md
    assert "/raktar/szamlalista20_master.php" in md
    parsed_json = json.loads(report.to_json())
    assert parsed_json["keszlet_datepickers"] == ["ido"]


def test_cli_argument_parsing_and_dry_run_mode() -> None:
    parser = build_parser()
    args = parser.parse_args(
        [
            "sync",
            "--backfill-from",
            "2026-12-06",
            "--backfill-to",
            "2026-12-26",
            "--dry-run",
            "--historical-keszlet",
            "--only",
            "snapshots,stock_docs",
        ]
    )
    assert args.command == "sync"
    assert args.backfill_from == date(2026, 12, 6)
    assert args.backfill_to == date(2026, 12, 26)
    assert args.dry_run is True
    assert args.historical_keszlet is True
    assert args.only == "snapshots,stock_docs"

    wm_args = parser.parse_args(["sync", "--init-watermarks-from-db"])
    assert wm_args.init_watermarks_from_db is True

    wm_alias_args = parser.parse_args(["init-watermarks", "--dry-run"])
    assert wm_alias_args.command == "init-watermarks"
    assert wm_alias_args.dry_run is True

    retry_args = parser.parse_args(["sync", "--retry-unclosed"])
    assert retry_args.retry_unclosed is True

    disc_args = parser.parse_args(["discover", "--format", "json"])
    assert disc_args.command == "discover"
    assert disc_args.format == "json"

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path in {"/raktar/beszerzesiarlista.php", "/raktar/kalkulacios_query.php"}:
            return httpx.Response(200, json=[])
        if request.url.path == "/raktar/keszlet.php":
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
        return httpx.Response(404)

    settings = Settings(username="ro", password="pw", restaurant_ids=(1,), rate_limit_min_ms=0, rate_limit_max_ms=0)
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=None)
    with client:
        summary = runner.run(
            SyncOptions(run_date=date(2026, 12, 26), dry_run=True, only_stages=frozenset({"snapshots"}))
        )
    assert summary.status == "dry_run"
    assert summary.run_id is None
    assert summary.rows_fetched == 5
    assert summary.rows_upserted == 0
