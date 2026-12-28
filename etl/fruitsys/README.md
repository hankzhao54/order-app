# FruitSys Pure-Python Headless ETL (`etl/fruitsys`)

Pure Python 3.11+ daily incremental ETL client syncing read-only data from `cloud.fruitsys.hu` into production `order-app-db` (Netcup 4c8g VPS, self-hosted Supabase PostgreSQL 17).

## Architecture & Safety Boundaries

- **Zero Playwright / Chromium**: built strictly on `httpx` + `CookieJar` + `psycopg[binary]` (v3).
- **Lightweight memory footprint**: < 50 MB RSS (runs cleanly alongside the 7-container Supabase stack on Netcup 4c8g with systemd `MemoryMax=256M`).
- **100% Non-Destructive Alignment with Production `order-app-db`**:
  - Appends/upserts cleanly into all **23 existing `fruitsys.*` tables** + **2 `fruitsys_raw.*` tables** (`fruitsys_raw.pages`, `fruitsys_raw.receipts`) without ever executing `DROP TABLE`, `DROP SCHEMA`, or `TRUNCATE`.
  - Respects VIEWs (`fruitsys.receipts`, `fruitsys.daily_sales`, `fruitsys_raw.r`) — receipts write strictly to `fruitsys_raw.receipts`.
  - Respects GENERATED columns (`fruitsys.receipt_lines.line_total`, `fruitsys_raw.pages.id`) — never included in INSERT column lists.
- **Hard Schema Guardrail (`ForbiddenSchemaError`)**:
  - Allowlist strictly: `sync_ops.*`, `fruitsys_raw.*`, `fruitsys.*`, and `SELECT analytics.<fn>(...);`.
  - Explicitly forbids **`ordering.*`**, **`public.*`**, **`auth.*`**, **`storage.*`**, **`kitchen.*`** (and any schema outside the allowlist).
- **Session & Lockout Protection**:
  - `panique/php-login-advanced` login (`POST /raktar/index.php`), silent `HTTP 200 OK` `name="loginform"` detection, max **2 re-login attempts per run** (`AuthRetryExhaustedError` + P0 alert), concurrency-1 `250–500 ms` jitter, exponential backoff (`2s -> 6s -> 15s`).

## Core Display Sites & External-POS Policy

| Warehouse ID (`raktarid`) | Site Name | `has_external_pos` | Sync & Alert Behavior |
|---:|---|---:|---|
| `2` | Bistro | `false` | Full stock + POS sync; P0/P1 alerts enabled |
| `3` | Tigris | `false` | Full stock + POS sync; P0/P1 alerts enabled |
| `5` | Neo | `false` | Full stock + POS sync; P0/P1 alerts enabled |
| `7` | Central Kitchen / TiKk | `false` | Full stock + POS sync; P0/P1 alerts enabled |
| `11` | Time Out Market | **`true`** | Warehouse stock docs (`tranzakcio_*`) & daily snapshots (`keszlet.php`) sync normally; POS-dependent alerts (`unclosed_workday`, `zero_receipts`, `consumption_variance`, `receipt_total_deviation`) are downgraded to **`severity="info"`** |

## Endpoint Status (Mined from Production `fruitsys_raw.pages` Captures)

### Confirmed & Active Endpoints (23 total)
- **14 Master endpoints** -> `fruitsys.vat`, `warehouses`, `ingredient_groups`, `ingredients` (PK `id`), `ingredient_barcodes`, `units`, `suppliers`, `supplier_items`, `reorder_levels`, `product_categories`, `products`, `product_prices`, `modifier_groups`, `modifiers`.
- **1 Recipe endpoint** (`recepturatetelek_query.php`) -> `fruitsys.recipe_lines` + optional SCD2 `fruitsys.recipe_versions`.
- **3 Daily snapshot endpoints**: `beszerzesiarlista.php` -> `fruitsys.purchase_prices`, `kalkulacios_query.php` -> `fruitsys.cost_calc`, `keszlet.php` (`var griddata = [...]` + confirmed historical POST form params `storage`, `date`, `kiszt`, `raktarankent`) -> `fruitsys.stock_levels` (+ optional `012` `fruitsys.daily_stock_snapshots`).
- **2 Stock doc endpoints**: `tranzakcio_lista.php` -> `fruitsys.stock_docs` (PK `id`, 110-day backdating delta scan) + `tranzakcio_tetel.php` (confirmed `masterfilter=<tranzakciolistaid>`, `pageIndex=-1`, `size=-1`) -> `fruitsys.stock_doc_lines` (preserving per-line `warehouse_id` / `warehouse_name`).
- **3 Newly Confirmed POS Sales endpoints (mined from `_cap`, `_cap2`, `_discovery3`, `_discovery4`, `_sample_szamla`)**:
  - `workdays`: `/raktar/szamlalista20.php` (`var honapok = {...}`) + `POST /raktar/munkanapvalasztas_munkanapfeltolt.php` (`{etteid, irany: 1|2, ev, honap}`) -> `fruitsys.workdays`.
  - `receipts`: `GET /raktar/szamlalista20_master.php` (confirmed full params `tipus=1&valtas=4&...&etterem=<rid>&idoszak=-1,<munkanapid>&munkakezd=...&munkaveg=...&pageIndex=<n>&size=50&storno=0|1`) -> `fruitsys_raw.receipts` + `nyomtatkep` parsed into `fruitsys.receipt_lines` (with `is_sub` & `menu_ref` grouping, `afa*` preserved in `extra` JSONB).
  - `receipt_payments`: `GET /raktar/szamlalista_master.php?etterem=<rid>&szamlakid=<id>&tipus=2`.

### Remaining 4 Endpoints (Paths Mined; Query Params Need Live Verification)
Paths are recorded in `EndpointSpec.discovered_path` in `fruitsys_etl/endpoints.py` and disabled by default (`path=None`) until live parameters are confirmed via `discover` or `FRUITSYS_ENDPOINTS_OVERRIDE_JSON`:

| Slot | Mined Path(s) | Status |
|---|---|---|
| `daily_closing_payments` | `/raktar/zaras/penznemenkenti.php` (alt `/raktar/fizetesbontas_master.php`, `/raktar/zaras/osszevont.php`) | Path mined; query params need live verification |
| `product_modifier_sales` | `/raktar/termek_forgalomfr_master.php` & `/raktar/modosito_master.php` | Paths mined; query params need live verification |
| `channel_delivery_sales` | `/raktar/zaras/ertekesites_csatornankent.php` (alt `/raktar/wolt_rendelesek_master.php`, `/raktar/netpincer_master.php`) | Paths mined; query params need live verification |
| `stock_movements_usage` | `/raktar/amozgas_master.php` (partial params `osszegzes`, `workdayfrom`, `workdayto`, `kisztip`; `fogyas3.php` still open) | Path & partial params mined; full params need live verification |

## One-Click Watermark Bootstrap (`--init-watermarks-from-db`)

Production `order-app-db` POS IDs (`szamlakid` & `munkanapid`) use **multi-terminal prefixes** (`1xxxxxxxx`, `2xxxxxxxx`, `4xxxxxxxx`, `9xxxxxxxx`). For example:
- `etterem=1` (101tigris): active `2026-12-08` receipt `100093038`, while legacy terminal 2 had `200000013` in May 2026.
- `etterem=2` (101express/Neo): active `2026-12-08` receipt `100042411`, while legacy terminal 9 had `900000003` in May 2024.
- `etterem=3` (101Bistro): active `2026-12-08` receipt `100050131`, while terminal 2 had `200000002` in Nov 2026.
- `etterem=4` (101bao): active `2026-12-08` receipt `400019254`.

Running `--init-watermarks-from-db` (or standalone `init-watermarks`) performs read-only queries over `fruitsys_raw.receipts`, `fruitsys.workdays`, `fruitsys.stock_docs`, and `fruitsys.stock_levels` and idempotently seeds `sync_ops.sync_watermarks` with structured JSON cursors containing BOTH `last_closed_business_date` / `max_datum` AND per-terminal-prefix `per_terminal_max_szamlakid` + `latest_by_datum_szamlakid` + `last_closed_munkanapid` + `open_munkanapids` + `max_stock_doc_id` — guaranteeing `--backfill-from 2026-12-06` never skips active `100xxxxxx` receipts due to a stale `900000003` terminal ID.

## Local Setup & CLI Usage

```bash
cd etl/fruitsys
python3.11 -m venv .venv
.venv/bin/pip install -e ".[dev]"
cp .env.example .env
# Edit .env with read-only FruitSys credentials and order-app-db DATABASE_URL
```

```bash
# 1. One-click watermark bootstrap from existing order-app-db history (DB-only, idempotent)
python -m fruitsys_etl sync --init-watermarks-from-db
# Equivalent standalone alias (supports --dry-run):
python -m fruitsys_etl init-watermarks --dry-run

# 2. Backfill from 2026-12-06
python -m fruitsys_etl sync --backfill-from 2026-12-06

# 3. Daily incremental sync (04:30 timer)
python -m fruitsys_etl sync

# 4. Retry unclosed workdays (07:00 & 10:00 timer)
python -m fruitsys_etl sync --retry-unclosed

# 5. Dry-run (zero Postgres writes)
python -m fruitsys_etl sync --dry-run --only snapshots,stock_docs

# 6. Historical keszlet.php snapshot using confirmed POST params
python -m fruitsys_etl sync --only snapshots --run-date 2026-12-08 --historical-keszlet

# 7. Read-only GET endpoint discovery probe
python -m fruitsys_etl discover --format markdown
```

## Expected `012_sync_ops_and_analytics.sql` Contract

Because `012_sync_ops_and_analytics.sql` is authored concurrently on `feat/analytics-dashboards`, `etl/fruitsys` aligns with the following exact contract (and gracefully checks `to_regclass(...)` for the two optional `fruitsys.*` extension tables):

| Object | Required / Optional | Expected Columns & Constraints |
|---|---|---|
| `sync_ops.sync_runs` | Required | `id uuid PRIMARY KEY DEFAULT gen_random_uuid()`, `source text`, `kind text` (`'full'\|'incremental'\|'backfill'`), `status text` (`'running'\|'succeeded'\|'failed'\|'aborted'`), `started_at timestamptz`, `finished_at timestamptz`, `note text` |
| `sync_ops.sync_run_steps` | Required | `id uuid PRIMARY KEY DEFAULT gen_random_uuid()`, `run_id uuid REFERENCES sync_ops.sync_runs(id)`, `step text`, `status text`, `rows_read int`, `rows_written int`, `started_at timestamptz`, `finished_at timestamptz`, `detail text` |
| `sync_ops.sync_watermarks` | Required | `source text`, `entity text`, `watermark text`, `rows_total bigint DEFAULT 0`, `updated_at timestamptz`, `PRIMARY KEY (source, entity)` |
| `sync_ops.sync_errors` | Required | `id bigserial PRIMARY KEY`, `run_id uuid`, `entity text`, `source_pk text`, `message text`, `payload jsonb`, `created_at timestamptz` |
| `sync_ops.dq_flags` | Required | `id bigserial PRIMARY KEY`, `run_id uuid`, `severity text` (`'P0'\|'P1'\|'P2'`), `entity text`, `ref text`, `warehouse_id int`, `code text`, `detail text`, `created_at timestamptz` |
| `fruitsys.daily_stock_snapshots` | Optional (`to_regclass`) | `warehouse_id int`, `snapshot_date date`, `ingredient_id int`, `ingredient_name text`, `unit text`, `qty numeric`, `fifo_price numeric`, `last_price numeric`, `value numeric`, `vat_rate numeric`, `dq_flag text`, `payload_hash text`, `UNIQUE (warehouse_id, snapshot_date, ingredient_id)` |
| `fruitsys.recipe_versions` | Optional (`to_regclass`) | `id bigserial PRIMARY KEY`, `restaurant_id int`, `product_id int`, `product_name text`, `category text`, `kind text`, `ingredient_id int`, `ingredient_name text`, `unit text`, `qty numeric`, `recipe_qty numeric`, `sale_price numeric`, `cost_net numeric`, `cost_gross numeric`, `effective_from date`, `effective_to date` (`CHECK (effective_to IS NULL OR effective_to > effective_from)`), `payload_hash text` |
| `analytics.refresh_all()` | Optional hook | Invoked via `FRUITSYS_ANALYTICS_REFRESH_SQL=SELECT analytics.refresh_all();` |

## Systemd Installation (Netcup 4c8g VPS)

```bash
sudo useradd --system --home-dir /opt/order-app/etl/fruitsys --shell /usr/sbin/nologin fruitsys
sudo mkdir -p /etc/fruitsys-etl
sudo install -m 0600 -o fruitsys -g fruitsys etl/fruitsys/.env.example /etc/fruitsys-etl/.env
# Fill real secrets in /etc/fruitsys-etl/.env

sudo cp etl/fruitsys/systemd/fruitsys-sync.service /etc/systemd/system/
sudo cp etl/fruitsys/systemd/fruitsys-sync.timer /etc/systemd/system/
sudo cp etl/fruitsys/systemd/fruitsys-sync-retry.service /etc/systemd/system/
sudo cp etl/fruitsys/systemd/fruitsys-sync-retry.timer /etc/systemd/system/

sudo systemctl daemon-reload
sudo systemctl enable --now fruitsys-sync.timer fruitsys-sync-retry.timer
sudo systemctl list-timers 'fruitsys-sync*'
```

## Running Tests

```bash
cd etl/fruitsys
.venv/bin/pytest -v
```
