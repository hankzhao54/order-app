"""CLI entrypoint for `python -m fruitsys_etl`."""

from __future__ import annotations

import argparse
import json
import logging
import sys
from datetime import date, datetime
from pathlib import Path
from typing import Sequence

from fruitsys_etl.alerts import AlertDispatcher
from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.db import PostgresStore
from fruitsys_etl.discover_endpoints import discover_endpoints
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions


def _parse_iso_date(raw: str) -> date:
    try:
        return date.fromisoformat(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"Expected YYYY-MM-DD date, got {raw!r}") from exc


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fruitsys-etl",
        description="Pure Python headless FruitSys daily incremental ETL client for order-app-db",
    )
    parser.add_argument(
        "--env-file",
        default=None,
        help="Optional path to .env file (auto-loads FRUITSYS_ENV_FILE or ./.env when omitted)",
    )
    parser.add_argument(
        "--log-level",
        default="INFO",
        choices=("DEBUG", "INFO", "WARNING", "ERROR"),
        help="Logging verbosity",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    sync_cmd = sub.add_parser("sync", help="Run daily incremental, backfill, watermark bootstrap, or unclosed retry")
    sync_cmd.add_argument(
        "--run-date",
        type=_parse_iso_date,
        default=None,
        help="Override logical run date (YYYY-MM-DD, defaults to today in Europe/Budapest)",
    )
    sync_cmd.add_argument(
        "--backfill-from",
        type=_parse_iso_date,
        default=None,
        help="Backfill start business date (YYYY-MM-DD), e.g. 2026-12-06",
    )
    sync_cmd.add_argument(
        "--backfill-to",
        type=_parse_iso_date,
        default=None,
        help="Optional backfill end business date (YYYY-MM-DD, defaults to run date)",
    )
    sync_cmd.add_argument(
        "--refresh-snapshot-date",
        action="append",
        default=None,
        help=(
            "Force-refresh daily_stock_snapshots via read-only keszlet.php for exact YYYY-MM-DD date(s) "
            "(repeatable or comma-separated); preserves stock_levels and avoids duplicate dq_flags for historical dates"
        ),
    )
    sync_cmd.add_argument(
        "--retry-unclosed",
        action="store_true",
        help="Retry only unclosed workdays (used by 07:00/10:00 systemd retry timer)",
    )
    sync_cmd.add_argument(
        "--init-watermarks-from-db",
        action="store_true",
        help=(
            "Read-only inspect existing fruitsys_raw.receipts, fruitsys.workdays, fruitsys.stock_docs, "
            "and fruitsys.stock_levels and idempotently seed multi-terminal sync_ops.sync_watermarks"
        ),
    )
    sync_cmd.add_argument(
        "--dry-run",
        action="store_true",
        help="Fetch, parse, diff, and run DQ checks without writing to PostgreSQL",
    )
    sync_cmd.add_argument(
        "--only",
        default=None,
        help="Comma-separated stages to run: master,recipes,snapshots,stock_docs,slices",
    )
    sync_cmd.add_argument(
        "--refresh-analytics",
        action="store_true",
        help="Invoke FRUITSYS_ANALYTICS_REFRESH_SQL (defaults to SELECT analytics.refresh_all();) after sync",
    )

    init_wm_cmd = sub.add_parser(
        "init-watermarks",
        help="Standalone alias for `sync --init-watermarks-from-db` (DB-only, zero FruitSys HTTP calls)",
    )
    init_wm_cmd.add_argument(
        "--dry-run",
        action="store_true",
        help="Inspect DB and print computed watermarks without writing sync_ops.sync_watermarks",
    )

    disc_cmd = sub.add_parser(
        "discover",
        help="Run one-shot read-only GET probe to discover pending FruitSys Kendo endpoints",
    )
    disc_cmd.add_argument(
        "--format",
        choices=("markdown", "json"),
        default="markdown",
        help="Output report format",
    )
    disc_cmd.add_argument(
        "--output",
        default=None,
        help="Optional path to write discovery report",
    )

    return parser


def _run_bootstrap_watermarks(
    settings: Settings, *, dry_run: bool, parser: argparse.ArgumentParser
) -> dict[str, object]:
    if not settings.database_url:
        parser.error("DATABASE_URL (or FRUITSYS_DATABASE_URL) is required for --init-watermarks-from-db")
    store = PostgresStore.connect(settings.database_url)
    try:
        res = store.bootstrap_watermarks_from_db(dry_run=dry_run)
    finally:
        store.close()
    return {
        "status": "dry_run" if dry_run else "succeeded",
        "action": "init_watermarks_from_db",
        "entities_seeded": len(res.seeded),
        "watermarks": res.seeded,
        "rows_counted": res.rows_counted,
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=getattr(logging, args.log_level),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )

    settings = Settings.from_env(env_file=args.env_file)
    alerts = AlertDispatcher(
        webhook_url=settings.alert_webhook_url,
        slack_webhook_url=settings.alert_slack_webhook_url,
        telegram_bot_token=settings.telegram_bot_token,
        telegram_chat_id=settings.telegram_chat_id,
    )

    if args.command == "init-watermarks":
        out = _run_bootstrap_watermarks(settings, dry_run=args.dry_run, parser=parser)
        sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
        return 0

    if args.command == "discover":
        with FruitSysClient(
            base_url=settings.base_url,
            username=settings.username,
            password=settings.password,
            remember_me=settings.remember_me,
            timeout=settings.http_timeout_seconds,
            rate_limit_min_ms=settings.rate_limit_min_ms,
            rate_limit_max_ms=settings.rate_limit_max_ms,
            max_relogin_attempts=settings.max_relogin_attempts,
            backoff_schedule=settings.backoff_schedule_seconds,
            alerts=alerts,
        ) as client:
            report = discover_endpoints(client)
        rendered = report.to_json() if args.format == "json" else report.to_markdown()
        if args.output:
            Path(args.output).write_text(rendered, encoding="utf-8")
        else:
            sys.stdout.write(rendered + "\n")
        return 0

    if args.command == "sync":
        if args.init_watermarks_from_db:
            wm_out = _run_bootstrap_watermarks(settings, dry_run=args.dry_run, parser=parser)
            if not (args.backfill_from or args.retry_unclosed or args.only or args.refresh_snapshot_date):
                sys.stdout.write(json.dumps(wm_out, ensure_ascii=False) + "\n")
                return 0

        run_date = args.run_date or datetime.now(settings.tzinfo).date()
        only_stages = (
            frozenset(s.strip() for s in args.only.split(",") if s.strip())
            if args.only
            else None
        )
        refresh_snapshot_dates_list: list[date] = []
        if args.refresh_snapshot_date:
            for item in args.refresh_snapshot_date:
                for token in str(item).split(","):
                    cleaned = token.strip()
                    if cleaned:
                        try:
                            refresh_snapshot_dates_list.append(_parse_iso_date(cleaned))
                        except argparse.ArgumentTypeError as exc:
                            parser.error(str(exc))
        refresh_snapshot_dates = tuple(sorted(set(refresh_snapshot_dates_list)))

        options = SyncOptions(
            run_date=run_date,
            backfill_from=args.backfill_from,
            backfill_to=args.backfill_to,
            refresh_snapshot_dates=refresh_snapshot_dates,
            retry_unclosed=args.retry_unclosed,
            dry_run=args.dry_run,
            only_stages=only_stages,
            refresh_analytics=args.refresh_analytics,
        )

        store: PostgresStore | None = None
        if not options.dry_run:
            if not settings.database_url:
                parser.error("DATABASE_URL (or FRUITSYS_DATABASE_URL) is required unless --dry-run is set")
            store = PostgresStore.connect(settings.database_url)

        try:
            with FruitSysClient(
                base_url=settings.base_url,
                username=settings.username,
                password=settings.password,
                remember_me=settings.remember_me,
                timeout=settings.http_timeout_seconds,
                rate_limit_min_ms=settings.rate_limit_min_ms,
                rate_limit_max_ms=settings.rate_limit_max_ms,
                max_relogin_attempts=settings.max_relogin_attempts,
                backoff_schedule=settings.backoff_schedule_seconds,
                alerts=alerts,
            ) as client:
                runner = FruitSysSyncRunner(
                    settings=settings,
                    client=client,
                    store=store,
                    alerts=alerts,
                )
                summary = runner.run(options)
        finally:
            if store is not None:
                store.close()

        sys.stdout.write(
            json.dumps(
                {
                    "status": summary.status,
                    "run_id": summary.run_id,
                    "rows_fetched": summary.rows_fetched,
                    "rows_upserted": summary.rows_upserted,
                    "rows_skipped": summary.rows_skipped,
                    "rows_failed": summary.rows_failed,
                    "stock_docs_delta_count": len(summary.stock_docs_delta_ids),
                    "dq_issue_count": len(summary.dq_issues),
                    "unclosed_workday_count": len(summary.unclosed_workdays),
                },
                ensure_ascii=False,
            )
            + "\n"
        )
        return 0 if summary.status in {"succeeded", "partial", "dry_run"} else 1

    return 1
