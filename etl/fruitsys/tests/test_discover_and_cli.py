"""Tests for read-only discover_endpoints probe, CLI parser/dry-run, and .env auto-loading."""

from __future__ import annotations

import json
from datetime import date
from pathlib import Path

import httpx
import pytest

from fruitsys_etl.cli import build_parser
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.discover_endpoints import discover_endpoints
from fruitsys_etl.exceptions import ForbiddenEndpointError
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


def test_settings_autoloads_cwd_dotenv_and_supports_both_database_url_vars(
    tmp_path: Path, monkeypatch
) -> None:
    env_file = tmp_path / ".env"
    env_file.write_text(
        "FRUITSYS_USERNAME=dotenv_user\n"
        "FRUITSYS_DATABASE_URL=postgresql://dotenv_host/db\n",
        encoding="utf-8",
    )
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("FRUITSYS_USERNAME", raising=False)
    monkeypatch.delenv("DATABASE_URL", raising=False)
    monkeypatch.delenv("FRUITSYS_DATABASE_URL", raising=False)
    monkeypatch.delenv("FRUITSYS_ENV_FILE", raising=False)

    s1 = Settings.from_env()
    assert s1.username == "dotenv_user"
    assert s1.database_url == "postgresql://dotenv_host/db"

    # Explicit DATABASE_URL env var overrides .env
    monkeypatch.setenv("DATABASE_URL", "postgresql://override_host/db")
    s2 = Settings.from_env()
    assert s2.database_url == "postgresql://override_host/db"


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
            "--refresh-analytics",
            "--only",
            "snapshots,stock_docs",
        ]
    )
    assert args.command == "sync"
    assert args.backfill_from == date(2026, 12, 6)
    assert args.backfill_to == date(2026, 12, 26)
    assert args.dry_run is True
    assert args.refresh_analytics is True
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

    refresh_args = parser.parse_args(
        [
            "sync",
            "--refresh-snapshot-date",
            "2026-12-08",
            "--refresh-snapshot-date",
            "2026-12-09,2026-12-10",
            "--only",
            "snapshots",
        ]
    )
    assert refresh_args.refresh_snapshot_date == ["2026-12-08", "2026-12-09,2026-12-10"]
    assert refresh_args.only == "snapshots"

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


def test_discover_endpoints_skips_blacklisted_menu_links_and_blocks_explicit_fogyas() -> None:
    """discover_endpoints must NEVER crawl blacklisted links (fogyas3.php, bevetelezes.php, etc.)
    and must raise ForbiddenEndpointError if explicitly pointed at a blacklisted path.
    """
    visited: list[str] = []
    index_with_dangerous_links = """<html><body><nav>
      <a href="/raktar/fogyas3.php">Alapanyag mozgas fogyas</a>
      <a href="/raktar/bevetelezes.php">Bevetelezes</a>
      <a href="/raktar/zaras_ment.php">Napi zarasok mentes</a>
      <a href="/raktar/amozgas.php">Alapanyag mozgas</a>
    </nav></body></html>"""
    amozgas_with_dangerous_script = """<html><body><script>
      dataSource: { transport: { read: { url: "/raktar/fogyas3.php" } } }
      $.ajax({ url: "/raktar/amozgas_master.php" });
    </script></body></html>"""

    def handler(request: httpx.Request) -> httpx.Response:
        visited.append(request.url.path)
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=index_with_dangerous_links)
        if request.url.path == "/raktar/amozgas.php":
            return httpx.Response(200, text=amozgas_with_dangerous_script)
        if request.url.path == "/raktar/keszlet.php":
            return httpx.Response(200, text=KESZLET_HTML_SAMPLE)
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
        assert "/raktar/fogyas3.php" not in visited
        assert "/raktar/bevetelezes.php" not in visited
        assert "/raktar/zaras_ment.php" not in visited
        assert "/raktar/amozgas.php" in visited
        assert report.suggested_overrides == {
            "stock_movements_usage": {"path": "/raktar/amozgas_master.php"}
        }
        # Explicit blacklisted path must raise ForbiddenEndpointError immediately
        with pytest.raises(ForbiddenEndpointError):
            discover_endpoints(client, entry_path="/raktar/fogyas3.php")
        with pytest.raises(ForbiddenEndpointError):
            discover_endpoints(client, keszlet_path="/raktar/fogyas.php")
