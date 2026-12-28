# FruitSys Pure-Python Headless ETL (`etl/fruitsys`)

Pure Python 3.11+ daily incremental ETL client syncing read-only data from `cloud.fruitsys.hu` into production `order-app-db` (Netcup 4c8g VPS, self-hosted Supabase PostgreSQL 17), aligned 100% with the deployed `012_sync_ops_and_analytics.sql` schema and live-verified FruitSys wire protocols.

## Architecture & Safety Boundaries

- **Zero Playwright / Chromium**: built strictly on `httpx` + `CookieJar` + `psycopg[binary]` (v3).
- **Lightweight memory footprint**: < 50 MB RSS (runs cleanly alongside the 7-container Supabase stack on Netcup 4c8g with systemd `MemoryMax=256M`).
- **100% Non-Destructive Alignment with Production `order-app-db` + Deployed `012`**:
  - Appends/upserts cleanly into all **23 legacy `fruitsys.*` tables** + **`fruitsys.daily_stock_snapshots`** (PK `(snapshot_date, warehouse_id, ingredient_name)`) + **2 `fruitsys_raw.*` tables** (`pages`, `receipts`) + **`sync_ops.*`** (`sync_runs`, `sync_run_steps`, `sync_watermarks`, `sync_errors`, `dq_flags`), without ever running `DROP TABLE`, `DROP SCHEMA`, or `TRUNCATE`.
  - Respects VIEWs (`fruitsys.receipts`, `fruitsys.daily_sales`, `fruitsys_raw.r`) — receipts write strictly to `fruitsys_raw.receipts` with ALL `afa*` keys preserved inside `extra` JSONB (so `analytics.mv_sales_daily` calculates exact Nettó revenue automatically).
  - Respects GENERATED columns (`fruitsys.receipt_lines.line_total`, `fruitsys_raw.pages.id`, `sync_ops.*.id`).
  - ETL DQ flags write `source = 'fruitsys_etl'` into `sync_ops.dq_flags`, so `analytics.rebuild_dq_flags()` (`DELETE ... WHERE source = 'analytics.rebuild'`) never clobbers ETL flags.
- **Hard Schema Guardrail (`ForbiddenSchemaError`)**:
  - Allowlist strictly: `sync_ops.*`, `fruitsys_raw.*`, `fruitsys.*`, and `SELECT analytics.<fn>(...);` (`analytics.refresh_all()` / `analytics.rebuild_dq_flags()`).
  - Explicitly forbids **`ordering.*`**, **`public.*`**, **`auth.*`**, **`storage.*`**, **`kitchen.*`** (and any schema outside the allowlist).
- **Session & Lockout Protection**:
  - `panique/php-login-advanced` login (`POST /raktar/index.php`), silent `HTTP 200 OK` `name="loginform"` detection, max **2 re-login attempts per run** (`AuthRetryExhaustedError` + P0 alert), concurrency-1 `250–500 ms` jitter, exponential backoff (`2s -> 6s -> 15s`).

## Live-Verified FruitSys Wire Protocols

| Stage / Endpoint | Method & Exact Parameters | Parser & Target |
|---|---|---|
| `munkanapvalasztas_munkanapfeltolt.php` | `POST` `{etteid: <1..4>, irany: 0, ev: <YYYY>, honap: <M>}` (iterates every `(year, month)` across window) | Splits `nyitzar` on `' - '` -> `(opened_at, closed_at)` (`None` if open) -> `fruitsys.workdays` |
| `szamlalista20_master.php` | `GET` `tipus=1, valtas=0, etterem=<1..4>, idoszak=-1,<munkanapid>, munkakezd, munkaveg, pageIndex=1..N, size=500, storno=0` **and** `storno=1` | `fruitsys_raw.receipts` (preserving ALL `afa*` keys in `extra` JSONB) + `nyomtatkep` -> `fruitsys.receipt_lines` |
| `tranzakcio_lista.php` | `GET` 1-based pagination `pageIndex=1..N, size=2000` until `total` rows collected | 110-day backdating delta detector -> `fruitsys.stock_docs` (PK `id`) |
| `tranzakcio_tetel.php` | `GET` `masterfilter=<tranzakciolistaid>, pageIndex=1..N, size=500` (delta docs only) | Transactional replace per `doc_id` preserving per-line `warehouse_id` -> `fruitsys.stock_doc_lines` |
| `keszlet.php` | `POST` per warehouse `{storage: <wh_id>, date: 'YYYY-MM-DD 23:59', kiszt: '0', raktarankent: '1'}` | `var griddata = [...]` deduplicated by `(snapshot_date, warehouse_id, ingredient_name)` -> `fruitsys.daily_stock_snapshots` + `fruitsys.stock_levels` |
| `recepturatetelek_query.php` | `GET` 1-based positive pagination `etterem=<1..4>, pageIndex=1..N, size=5000` (never `size=-1`) | `fruitsys.recipe_lines` (+ optional SCD2 `fruitsys.recipe_versions`) |
| `raktarak.php`, `alapanyagcsoportok.php`, `szallitok.php`, `beszerzesiarlista.php` | `GET` HTML embedding Kendo `"dataSource":{...,"data":[...]}` | `extract_kendo_datasource_data()` (with JSON/`griddata` fallback) |
| `kalkulacios_query.php` | `GET` (non-fatal: HTTP 500 logged to `sync_ops.sync_errors` & step warning without aborting run) | `fruitsys.cost_calc` |
| Live-confirmed report endpoints (optional via override) | `termek_forgalomfr_master.php` (GET), `modosito_master.php` (POST), `wolt_rendelesek_master.php` (GET), `netpincer_master.php` (GET), `amozgas_master.php` (GET), `zaras/osszevont.php` (POST), `zaras/ertekesites_csatornankent.php` (POST) | `fruitsys_raw.pages` |

## One-Click Multi-Terminal Watermark Bootstrap (`--init-watermarks-from-db`)

Production `order-app-db` POS IDs (`szamlakid` & `munkanapid`) use multi-terminal prefixes (`1xxxxxxxx`, `2xxxxxxxx`, `4xxxxxxxx`, `9xxxxxxxx`). Running `--init-watermarks-from-db` (or standalone `init-watermarks`) reads `fruitsys_raw.receipts`, `fruitsys.workdays`, `fruitsys.stock_docs`, and `fruitsys.stock_levels` and idempotently seeds native `sync_ops.sync_watermarks(source, entity, watermark timestamptz, last_id bigint)` rows:
- `receipts:etterem=<1..4>` (`watermark = max_datum`, `last_id = active_latest_szamlakid`)
- `receipts:etterem=<1..4>:prefix=<1|2|4|9>` (`watermark = prefix_max_datum`, `last_id = prefix_max_szamlakid`)
- `workdays:etterem=<1..4>` & `workdays:etterem=<1..4>:prefix=<p>` (`watermark = max_closed_at`, `last_id = last_closed_munkanapid`)
- `stock_docs` (`watermark = max_at`, `last_id = max_doc_id`)
- `stock_levels` (`watermark = max_at`, `last_id = row_count`)

## Local Setup & CLI Usage

```bash
cd /opt/order-app/etl/fruitsys
python3.11 -m venv .venv
.venv/bin/pip install -e ".[dev]"
cp .env.example .env
# Edit .env with read-only FruitSys credentials and order-app-db DATABASE_URL
```

`.env` is auto-loaded from `--env-file`, `FRUITSYS_ENV_FILE`, or `./.env` in CWD (both `DATABASE_URL` and `FRUITSYS_DATABASE_URL` are supported).

```bash
# 1. One-click watermark bootstrap from existing order-app-db history (DB-only, idempotent)
.venv/bin/python -m fruitsys_etl sync --init-watermarks-from-db
.venv/bin/python -m fruitsys_etl init-watermarks --dry-run

# 2. Backfill from 2026-12-06 (and refresh analytics MVs)
.venv/bin/python -m fruitsys_etl sync --backfill-from 2026-12-06 --refresh-analytics

# 3. Daily incremental sync (04:30 timer)
.venv/bin/python -m fruitsys_etl sync

# 4. Retry unclosed workdays (07:00 & 10:00 timer)
.venv/bin/python -m fruitsys_etl sync --retry-unclosed

# 5. Dry-run (zero Postgres writes)
.venv/bin/python -m fruitsys_etl sync --dry-run --only snapshots,stock_docs
```

## Systemd Installation (Netcup 4c8g VPS)

```bash
sudo install -m 0600 -o fruitsys -g fruitsys /opt/order-app/etl/fruitsys/.env.example /opt/order-app/etl/fruitsys/.env
# Fill real secrets in /opt/order-app/etl/fruitsys/.env

sudo cp /opt/order-app/etl/fruitsys/systemd/fruitsys-sync.service /etc/systemd/system/
sudo cp /opt/order-app/etl/fruitsys/systemd/fruitsys-sync.timer /etc/systemd/system/
sudo cp /opt/order-app/etl/fruitsys/systemd/fruitsys-sync-retry.service /etc/systemd/system/
sudo cp /opt/order-app/etl/fruitsys/systemd/fruitsys-sync-retry.timer /etc/systemd/system/

sudo systemctl daemon-reload
sudo systemctl enable --now fruitsys-sync.timer fruitsys-sync-retry.timer
sudo systemctl list-timers 'fruitsys-sync*'
```

## Running Tests

```bash
cd etl/fruitsys
.venv/bin/pytest -v
```
