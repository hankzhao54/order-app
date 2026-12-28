-- 012: sync_ops (sync ops / mappings / data-quality) + fruitsys daily snapshots + analytics
-- ================================================================================================
-- Non-destructive, additive only. Touches NOTHING in the already-migrated ordering (29 tables) or
-- fruitsys (25 tables) data — it only ADDS schemas, one fruitsys snapshot table, and the whole
-- analytics layer (materialized views + SECURITY DEFINER RPCs). Safe to re-run.
--
-- Data facts this migration is built on (live VPS order-app-db, ~1.09M rows real history):
--   * Sales live in fruitsys.receipts/receipt_lines, keyed by restaurant_id (4 POS brands):
--       1=101tigris, 2=101express(=101 Neo), 3=101Bistro, 4=101bao.
--   * Inventory/purchasing live in fruitsys.stock_* keyed by warehouse_id (11 warehouses).
--     Core 5 analysed warehouses: Bistro(2) / Neo(5) / Tigris(3) / Time Out Market(11, external POS)
--     / Central Kitchen = "TiKk Raktár"(7, production hub, >50% of goods receipts). Warehouse 1
--     ("Központi") is the retired old central store → excluded. Other 6 → include_in_analytics=false.
--   * ordering.locations already carries fruitsys_warehouse_id, so map_locations links by it.
--   * receipts.extra carries the per-bracket VAT gross (keys "afa<id>_<n>_<rate>"), 100% coverage,
--     so Nettó (ex-VAT) is computed exactly; Bruttó = receipts.total. Integer HUF (Ft) throughout.
--   * Business day = the FruitSys workday (receipts.workday_id → workdays.opened_at), Europe/Budapest.
--   * Storno receipts (is_storno) already carry total=0 (voided), so revenue excludes them; we only
--     report the storno count/rate per business day.
--   * POS item names do NOT join reliably to recipe_lines (menu_ref is null, names differ), so the
--     food-cost % is the operator ratio: ingredient purchases(net) / net revenue — not a per-dish
--     COGS. Per-product theoretical cost comes from fruitsys.cost_calc / recipe_lines instead.
-- ================================================================================================

-- SQL-function bodies below reference materialized views created later in this file; defer body
-- validation so the file applies top-to-bottom in one pass (objects all exist by COMMIT).
set check_function_bodies = off;

create schema if not exists sync_ops;
create schema if not exists analytics;

-- ================================================================================================
-- 1. sync_ops — run bookkeeping, watermarks, errors, data-quality flags, dimension bridges
-- ================================================================================================

create table if not exists sync_ops.sync_runs (
  id           bigint generated always as identity primary key,
  kind         text not null,                       -- e.g. 'fruitsys_full', 'fruitsys_incremental'
  status       text not null default 'running',     -- running | ok | error
  started_at   timestamptz not null default now(),
  finished_at  timestamptz,
  rows_in      bigint,
  rows_out     bigint,
  note         text,
  detail       jsonb not null default '{}'::jsonb
);

create table if not exists sync_ops.sync_run_steps (
  id          bigint generated always as identity primary key,
  run_id      bigint not null references sync_ops.sync_runs(id) on delete cascade,
  step        text not null,
  status      text not null default 'running',
  started_at  timestamptz not null default now(),
  finished_at timestamptz,
  rows        bigint,
  note        text
);
create index if not exists sync_run_steps_run_idx on sync_ops.sync_run_steps(run_id);

create table if not exists sync_ops.sync_watermarks (
  source      text not null,                         -- e.g. 'fruitsys'
  entity      text not null,                         -- e.g. 'receipts', 'stock_docs'
  watermark   timestamptz,                           -- high-water mark already pulled
  last_id     bigint,
  updated_at  timestamptz not null default now(),
  primary key (source, entity)
);

create table if not exists sync_ops.sync_errors (
  id          bigint generated always as identity primary key,
  run_id      bigint references sync_ops.sync_runs(id) on delete set null,
  source      text,
  entity      text,
  ref         text,
  message     text not null,
  payload     jsonb,
  created_at  timestamptz not null default now()
);
create index if not exists sync_errors_run_idx on sync_ops.sync_errors(run_id);

-- Data-quality flags: the "problem items" board (P0 critical / P1 warn / P2 info).
create table if not exists sync_ops.dq_flags (
  id            bigint generated always as identity primary key,
  severity      text not null check (severity in ('P0','P1','P2')),
  kind          text not null,                       -- huge_unit_value | negative_stock | sold_without_recipe | receipt_imbalance | unit_price_suspect
  entity_type   text not null,                       -- stock_level | product | receipt
  entity_ref    text,                                -- human/stable key (ingredient/product name or id)
  warehouse_id  int,
  restaurant_id int,
  business_date date,
  label         text,
  detail        jsonb not null default '{}'::jsonb,
  value         numeric,                             -- the offending amount (HUF or qty)
  source        text not null default 'analytics.rebuild',
  flagged_at    timestamptz not null default now()
);
create index if not exists dq_flags_sev_idx  on sync_ops.dq_flags(severity);
create index if not exists dq_flags_kind_idx on sync_ops.dq_flags(kind);

-- Warehouse dimension bridge (inventory/purchasing side): fruitsys_warehouse_id ↔ ordering.locations.
create table if not exists sync_ops.map_locations (
  fruitsys_warehouse_id int primary key,
  warehouse_name        text,
  location_id           uuid references ordering.locations(id),
  include_in_analytics  boolean not null default false,
  is_external_pos       boolean not null default false,   -- Time Out Market: external POS, R1/R3 info-only
  is_central_kitchen    boolean not null default false,   -- production hub, no retail sales
  note                  text
);

-- Restaurant dimension bridge (sales side): fruitsys_restaurant_id ↔ ordering.locations.
create table if not exists sync_ops.map_restaurants (
  fruitsys_restaurant_id int primary key,
  restaurant_name        text,
  location_id            uuid references ordering.locations(id),
  include_in_analytics   boolean not null default true,
  note                   text
);

-- ---- preseed the warehouse bridge (links to ordering.locations by its fruitsys_warehouse_id) ----
insert into sync_ops.map_locations
  (fruitsys_warehouse_id, warehouse_name, location_id, include_in_analytics, is_external_pos, is_central_kitchen, note)
select w.id, w.name,
       (select l.id from ordering.locations l where l.fruitsys_warehouse_id = w.id limit 1),
       w.id in (2,3,5,7,11),                 -- core 5 analysed warehouses
       w.id = 11,                            -- Time Out Market = external POS
       w.id = 7,                             -- TiKk Raktár = Central Kitchen (production hub)
       case w.id
         when 1 then 'Retired old central store — excluded'
         when 7 then 'Central Kitchen / production hub (>50% of goods receipts), no retail sales'
         when 11 then 'Time Out Market — external POS only, downgraded to info in R1/R3'
         else null end
from fruitsys.warehouses w
on conflict (fruitsys_warehouse_id) do nothing;

-- ---- preseed the restaurant bridge (101bao has no dedicated ordering.location → admin-only) ------
insert into sync_ops.map_restaurants (fruitsys_restaurant_id, restaurant_name, location_id, include_in_analytics, note)
values
  (1, '101 Tigris',  (select id from ordering.locations where code='Tigris101'), true, null),
  (2, '101 Neo',     (select id from ordering.locations where code='NEO101'),    true, '101express POS = 101 Neo'),
  (3, '101 Bistro',  (select id from ordering.locations where code='BISTRO101'), true, null),
  (4, '101 Bao',     null,                                                        true, 'No dedicated ordering.location — admin-only visibility')
on conflict (fruitsys_restaurant_id) do nothing;

-- ================================================================================================
-- 2. fruitsys.daily_stock_snapshots — point-in-time stock anchors (does NOT alter existing tables)
-- ================================================================================================

create table if not exists fruitsys.daily_stock_snapshots (
  snapshot_date   date    not null,
  warehouse_id    int     not null,
  ingredient_id   int,
  ingredient_name text    not null,
  group_name      text,
  unit            text,
  qty             numeric,
  fifo_price      numeric,
  last_price      numeric,
  value           numeric,
  vat_rate        numeric,
  primary key (snapshot_date, warehouse_id, ingredient_name)
);

-- Seed the 2026-12-08 first-day anchor from the already-migrated fruitsys.stock_levels.
insert into fruitsys.daily_stock_snapshots
  (snapshot_date, warehouse_id, ingredient_id, ingredient_name, group_name, unit, qty, fifo_price, last_price, value, vat_rate)
select date(timezone('Europe/Budapest', sl.at)), sl.warehouse_id, sl.ingredient_id, sl.ingredient_name,
       sl.group_name, sl.unit, sl.qty, sl.fifo_price, sl.last_price, sl.value, sl.vat_rate
from fruitsys.stock_levels sl
on conflict (snapshot_date, warehouse_id, ingredient_name) do nothing;

-- ================================================================================================
-- 3. analytics — auth scope helpers (reuse ordering.my_role / my_location)
-- ================================================================================================

-- Warehouses the caller may see: admin → all included; otherwise just their own mapped location.
create or replace function analytics.scope_warehouses()
returns int[] language sql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
  select case when ordering.my_role() = 'admin'
    then array(select fruitsys_warehouse_id from sync_ops.map_locations where include_in_analytics)
    else array(select ml.fruitsys_warehouse_id from sync_ops.map_locations ml
               where ml.location_id = ordering.my_location() and ml.fruitsys_warehouse_id is not null)
  end;
$$;

-- Restaurants the caller may see: admin → all included; otherwise restaurants mapped to their location.
create or replace function analytics.scope_restaurants()
returns int[] language sql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
  select case when ordering.my_role() = 'admin'
    then array(select fruitsys_restaurant_id from sync_ops.map_restaurants where include_in_analytics)
    else array(select mr.fruitsys_restaurant_id from sync_ops.map_restaurants mr
               where mr.location_id = ordering.my_location())
  end;
$$;

create or replace function analytics.is_admin()
returns boolean language sql stable security definer set search_path = ordering, public as $$
  select coalesce(ordering.my_role() = 'admin', false);
$$;

-- The last business day that has data (so "morning KPIs" default to the latest real day).
create or replace function analytics.max_business_date()
returns date language sql stable security definer set search_path = analytics, public as $$
  select max(business_date) from analytics.mv_sales_daily;
$$;

-- ================================================================================================
-- 4. analytics — materialized views over the real history (refreshed by analytics.refresh_all)
-- ================================================================================================

-- ---- 4.1 sales per business day × restaurant (Bruttó + exact Nettó from the VAT breakdown) ------
drop materialized view if exists analytics.mv_sales_daily cascade;
create materialized view analytics.mv_sales_daily as
with r as (
  select rc.restaurant_id, rc.workday_id, rc.total, rc.discount, rc.service_fee, rc.tip, rc.guests, rc.is_storno,
    coalesce((
      select sum( e.value::numeric / (1 + (substring(e.key from '_(\d+)$'))::numeric / 100.0) )
      from jsonb_each_text(rc.extra) e
      where e.key like 'afa%'
        and substring(e.key from '_(\d+)$') is not null
        and e.value ~ '^-?\d+(\.\d+)?$'
    ), 0) as net_calc
  from fruitsys.receipts rc
)
select
  date(timezone('Europe/Budapest', w.opened_at))                         as business_date,
  r.restaurant_id,
  count(*) filter (where not r.is_storno)                                as receipts,
  count(*) filter (where r.is_storno)                                    as storno_receipts,
  round(coalesce(sum(r.total)    filter (where not r.is_storno), 0))      as gross,
  round(coalesce(sum(case when r.is_storno then 0
                          when r.net_calc > 0 then r.net_calc
                          else r.total / 1.27 end), 0))                   as net,
  round(coalesce(sum(r.discount) filter (where not r.is_storno), 0))      as discount,
  round(coalesce(sum(r.service_fee) filter (where not r.is_storno), 0))   as service_fee,
  round(coalesce(sum(r.tip)      filter (where not r.is_storno), 0))      as tip,
  coalesce(sum(r.guests)         filter (where not r.is_storno), 0)       as guests
from r
join fruitsys.workdays w on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
group by 1, 2;
create index if not exists mv_sales_daily_idx on analytics.mv_sales_daily(business_date, restaurant_id);

-- ---- 4.2 best sellers: per month × restaurant × item --------------------------------------------
drop materialized view if exists analytics.mv_sales_items cascade;
create materialized view analytics.mv_sales_items as
select
  rl.restaurant_id,
  date_trunc('month', timezone('Europe/Budapest', w.opened_at))::date as business_month,
  rl.item,
  round(sum(rl.qty), 3)        as qty,
  round(sum(rl.line_total))    as gross,
  count(*)                     as lines
from fruitsys.receipt_lines rl
join fruitsys.receipts r on r.id = rl.receipt_id and r.restaurant_id = rl.restaurant_id
join fruitsys.workdays w on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
where not rl.is_sub and not r.is_storno and rl.item is not null
group by 1, 2, 3;
create index if not exists mv_sales_items_idx on analytics.mv_sales_items(restaurant_id, business_month);

-- ---- 4.3 time-of-day distribution ---------------------------------------------------------------
drop materialized view if exists analytics.mv_sales_hourly cascade;
create materialized view analytics.mv_sales_hourly as
select
  r.restaurant_id,
  date(timezone('Europe/Budapest', w.opened_at))                  as business_date,
  extract(hour from timezone('Europe/Budapest', r.opened_at))::int as hour,
  count(*)                     as receipts,
  round(sum(r.total))          as gross
from fruitsys.receipts r
join fruitsys.workdays w on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
where not r.is_storno
group by 1, 2, 3;
create index if not exists mv_sales_hourly_idx on analytics.mv_sales_hourly(restaurant_id, business_date);

-- ---- 4.4 purchases (goods receipts = bevetelezes) per month × warehouse × supplier --------------
drop materialized view if exists analytics.mv_purchases cascade;
create materialized view analytics.mv_purchases as
select
  date_trunc('month', timezone('Europe/Budapest', sd.at))::date as business_month,
  sd.to_warehouse_id            as warehouse_id,
  sd.supplier_id,
  coalesce(sd.supplier_name, '—') as supplier_name,
  round(sum(sd.total_net))      as net,
  round(sum(sd.total_gross))    as gross,
  count(*)                      as docs
from fruitsys.stock_docs sd
where sd.type = 'bevetelezes'
group by 1, 2, 3, 4;
create index if not exists mv_purchases_idx on analytics.mv_purchases(business_month, warehouse_id);

-- ---- 4.5 ingredient purchase-price trend: last vs previous vs 90-day avg (spike alerts) ---------
drop materialized view if exists analytics.mv_ingredient_prices cascade;
create materialized view analytics.mv_ingredient_prices as
with daily as (
  select sdl.ingredient_name, max(sdl.unit_name) as unit_name,
         date(timezone('Europe/Budapest', sd.at)) as d,
         round(avg(sdl.unit_price_net), 2) as price,
         max(sdl.warehouse_id) as warehouse_id
  from fruitsys.stock_doc_lines sdl
  join fruitsys.stock_docs sd on sd.id = sdl.doc_id
  where sd.type = 'bevetelezes' and sdl.unit_price_net is not null and sdl.unit_price_net > 0
  group by sdl.ingredient_name, date(timezone('Europe/Budapest', sd.at))
),
bounds as (select max(d) as maxd from daily),
seq as (
  select d.*,
    lag(price) over (partition by ingredient_name order by d) as prev_price,
    row_number() over (partition by ingredient_name order by d desc) as rn
  from daily d
),
avg90 as (
  select ingredient_name, round(avg(price), 2) as avg90, count(*) as buys90
  from daily, bounds
  where d >= maxd - 90
  group by ingredient_name
)
select
  s.ingredient_name, s.unit_name, s.warehouse_id,
  s.price as last_price, s.prev_price, s.d as last_at,
  case when s.prev_price > 0 then round((s.price - s.prev_price) / s.prev_price * 100, 1) end as pct_change,
  a.avg90, a.buys90,
  case when a.avg90 > 0 then round((s.price - a.avg90) / a.avg90 * 100, 1) end as pct_vs_avg90
from seq s
left join avg90 a on a.ingredient_name = s.ingredient_name
where s.rn = 1;
create index if not exists mv_ingredient_prices_idx on analytics.mv_ingredient_prices(ingredient_name);

-- ---- 4.6 stock valuation at the latest snapshot (2026-12-08 anchor) -----------------------------
drop materialized view if exists analytics.mv_stock_valuation cascade;
create materialized view analytics.mv_stock_valuation as
select s.snapshot_date, s.warehouse_id, s.ingredient_id, s.ingredient_name, s.group_name,
       s.unit, s.qty, s.last_price, s.fifo_price, round(s.value) as value, s.vat_rate
from fruitsys.daily_stock_snapshots s
where s.snapshot_date = (select max(snapshot_date) from fruitsys.daily_stock_snapshots);
create index if not exists mv_stock_valuation_idx on analytics.mv_stock_valuation(warehouse_id);

-- ---- 4.7 stock movements by month × type × warehouse (theoretical-consumption reconciliation) ---
drop materialized view if exists analytics.mv_stock_movements cascade;
create materialized view analytics.mv_stock_movements as
select
  date_trunc('month', timezone('Europe/Budapest', sd.at))::date as business_month,
  sd.type,
  coalesce(sdl.warehouse_id, sd.to_warehouse_id, sd.from_warehouse_id) as warehouse_id,
  round(sum(sdl.value_net))   as value_net,
  round(sum(sdl.qty), 2)      as qty,
  count(distinct sd.id)       as docs
from fruitsys.stock_docs sd
join fruitsys.stock_doc_lines sdl on sdl.doc_id = sd.id
group by 1, 2, 3;
create index if not exists mv_stock_movements_idx on analytics.mv_stock_movements(business_month, warehouse_id);

-- ================================================================================================
-- 5. analytics — data-quality rebuild (fills sync_ops.dq_flags: the "problem items" board)
-- ================================================================================================
create or replace function analytics.rebuild_dq_flags()
returns void language plpgsql security definer set search_path = analytics, sync_ops, fruitsys, ordering, public as $$
begin
  delete from sync_ops.dq_flags where source = 'analytics.rebuild';

  -- P0: single stock line valued over 2,000,000 Ft (unit-mismatch / price-entry blunder).
  insert into sync_ops.dq_flags (severity, kind, entity_type, entity_ref, warehouse_id, label, detail, value)
  select 'P0', 'huge_unit_value', 'stock_level', sl.ingredient_name, sl.warehouse_id, sl.ingredient_name,
         jsonb_build_object('qty', sl.qty, 'last_price', sl.last_price, 'unit', sl.unit, 'value', round(sl.value)),
         round(sl.value)
  from analytics.mv_stock_valuation sl
  where sl.value > 2000000;

  -- P1: negative stock on hand.
  insert into sync_ops.dq_flags (severity, kind, entity_type, entity_ref, warehouse_id, label, detail, value)
  select 'P1', 'negative_stock', 'stock_level', sl.ingredient_name, sl.warehouse_id, sl.ingredient_name,
         jsonb_build_object('qty', sl.qty, 'unit', sl.unit, 'value', round(sl.value)),
         sl.qty
  from analytics.mv_stock_valuation sl
  where sl.qty < 0;

  -- P1: suspiciously high per-unit purchase price (likely g↔kg unit mismatch) — over 100,000 Ft/unit.
  insert into sync_ops.dq_flags (severity, kind, entity_type, entity_ref, warehouse_id, label, detail, value)
  select 'P1', 'unit_price_suspect', 'stock_level', sl.ingredient_name, sl.warehouse_id, sl.ingredient_name,
         jsonb_build_object('last_price', sl.last_price, 'unit', sl.unit),
         sl.last_price
  from analytics.mv_stock_valuation sl
  where sl.last_price > 100000 and sl.value <= 2000000;

  -- P2: on the menu (priced, active) but no recipe/cost → theoretical cost unknown.
  insert into sync_ops.dq_flags (severity, kind, entity_type, entity_ref, restaurant_id, label, detail, value)
  select 'P2', 'sold_without_recipe', 'product', cc.name, cc.restaurant_id, cc.name,
         jsonb_build_object('category', cc.category, 'price', cc.price),
         cc.price
  from fruitsys.cost_calc cc
  where coalesce(cc.inactive, false) = false and cc.price > 0 and (cc.cost_net is null or cc.cost_net = 0);

  -- P0: a non-storno receipt with a total but no priced lines (amount does not add up).
  insert into sync_ops.dq_flags (severity, kind, entity_type, entity_ref, restaurant_id, business_date, label, detail, value)
  select 'P0', 'receipt_imbalance', 'receipt', rc.id::text, rc.restaurant_id,
         date(timezone('Europe/Budapest', w.opened_at)), 'Receipt #' || rc.id,
         jsonb_build_object('total', round(rc.total)), round(rc.total)
  from fruitsys.receipts rc
  join fruitsys.workdays w on w.id = rc.workday_id
  where not rc.is_storno and rc.total > 0
    and not exists (select 1 from fruitsys.receipt_lines rl
                    where rl.receipt_id = rc.id and rl.restaurant_id = rc.restaurant_id and not rl.is_sub);
end $$;

-- ================================================================================================
-- 6. analytics — dashboard RPCs (SECURITY DEFINER; enforce scope via ordering.my_role/my_location)
--    All money is integer HUF. p_net=true → Nettó (default), false → Bruttó.
-- ================================================================================================

-- ---- 6.1 Overview: 8 morning KPIs + per-store breakdown (single store vs group) -----------------
create or replace function analytics.overview(p_from date default null, p_to date default null, p_net boolean default true)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare
  v_from date; v_to date; v_rest int[]; v_wh int[]; v_res jsonb;
  v_rev numeric; v_prev numeric; v_rc bigint; v_storno bigint; v_guests numeric; v_purch numeric;
  v_prev_from date; v_prev_to date;
begin
  v_rest := analytics.scope_restaurants();
  v_wh   := analytics.scope_warehouses();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 29);
  v_prev_to := v_from - 1; v_prev_from := v_prev_to - (v_to - v_from);

  select coalesce(sum(case when p_net then net else gross end),0), coalesce(sum(receipts),0),
         coalesce(sum(storno_receipts),0), coalesce(sum(guests),0)
    into v_rev, v_rc, v_storno, v_guests
  from analytics.mv_sales_daily
  where business_date between v_from and v_to and restaurant_id = any(v_rest);

  select coalesce(sum(case when p_net then net else gross end),0) into v_prev
  from analytics.mv_sales_daily
  where business_date between v_prev_from and v_prev_to and restaurant_id = any(v_rest);

  select coalesce(sum(net),0) into v_purch
  from analytics.mv_purchases
  where business_month between date_trunc('month',v_from) and v_to and warehouse_id = any(v_wh);

  -- per-store rows (sales side = restaurants) for the single-store vs group toggle
  select coalesce(jsonb_agg(row_to_json(s)), '[]'::jsonb) into v_res from (
    select mr.restaurant_name as store, d.restaurant_id,
           round(sum(case when p_net then d.net else d.gross end)) as revenue,
           sum(d.receipts) as receipts, sum(d.storno_receipts) as storno,
           round(sum(d.guests)) as guests,
           case when sum(d.receipts) > 0
                then round(sum(case when p_net then d.net else d.gross end) / sum(d.receipts)) end as avg_check
    from analytics.mv_sales_daily d
    join sync_ops.map_restaurants mr on mr.fruitsys_restaurant_id = d.restaurant_id
    where d.business_date between v_from and v_to and d.restaurant_id = any(v_rest)
    group by mr.restaurant_name, d.restaurant_id
    order by revenue desc nulls last
  ) s;

  return jsonb_build_object(
    'from', v_from, 'to', v_to, 'net', p_net,
    'kpis', jsonb_build_object(
      'revenue',      round(v_rev),
      'revenue_prev', round(v_prev),
      'revenue_delta_pct', case when v_prev>0 then round((v_rev-v_prev)/v_prev*100,1) end,
      'receipts',     v_rc,
      'avg_check',    case when v_rc>0 then round(v_rev/v_rc) end,
      'guests',       round(v_guests),
      'storno_rate',  case when (v_rc+v_storno)>0 then round(v_storno::numeric/(v_rc+v_storno)*100,2) end,
      'purchases',    round(v_purch),
      'food_cost_pct',case when v_rev>0 then round(v_purch/v_rev*100,1) end,
      'food_cost_light', case
        when v_rev<=0 then 'na'
        when v_purch/v_rev*100 >= 38 then 'red'
        when v_purch/v_rev*100 >= 35 then 'amber'
        else 'green' end
    ),
    'stores', v_res
  );
end $$;

-- ---- 6.2 Sales trend (day/week/month buckets) + per-store series --------------------------------
create or replace function analytics.sales_trend(p_from date default null, p_to date default null,
  p_bucket text default 'day', p_net boolean default true)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_from date; v_to date; v_rest int[]; v_res jsonb;
begin
  v_rest := analytics.scope_restaurants();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 89);
  select coalesce(jsonb_agg(row_to_json(t) order by (t.bucket)), '[]'::jsonb) into v_res from (
    select case p_bucket
             when 'month' then date_trunc('month', business_date)::date
             when 'week'  then date_trunc('week',  business_date)::date
             else business_date end as bucket,
           round(sum(case when p_net then net else gross end)) as revenue,
           sum(receipts) as receipts,
           round(sum(guests)) as guests
    from analytics.mv_sales_daily
    where business_date between v_from and v_to and restaurant_id = any(v_rest)
    group by 1
  ) t;
  return jsonb_build_object('from', v_from, 'to', v_to, 'bucket', p_bucket, 'series', v_res);
end $$;

-- ---- 6.3 Best sellers -----------------------------------------------------------------------------
create or replace function analytics.top_items(p_from date default null, p_to date default null, p_limit int default 20)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_from date; v_to date; v_rest int[]; v_res jsonb;
begin
  v_rest := analytics.scope_restaurants();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 89);
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_res from (
    select item, round(sum(qty),1) as qty, round(sum(gross)) as gross, sum(lines) as lines
    from analytics.mv_sales_items
    where business_month between date_trunc('month',v_from) and v_to and restaurant_id = any(v_rest)
    group by item order by gross desc nulls last limit greatest(p_limit,1)
  ) t;
  return jsonb_build_object('from', v_from, 'to', v_to, 'items', v_res);
end $$;

-- ---- 6.4 Hour-of-day distribution ---------------------------------------------------------------
create or replace function analytics.hourly(p_from date default null, p_to date default null)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_from date; v_to date; v_rest int[]; v_res jsonb;
begin
  v_rest := analytics.scope_restaurants();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 89);
  select coalesce(jsonb_agg(row_to_json(t) order by t.hour), '[]'::jsonb) into v_res from (
    select hour, sum(receipts) as receipts, round(sum(gross)) as gross
    from analytics.mv_sales_hourly
    where business_date between v_from and v_to and restaurant_id = any(v_rest)
    group by hour
  ) t;
  return jsonb_build_object('from', v_from, 'to', v_to, 'hours', v_res);
end $$;

-- ---- 6.5 Purchasing: trend + supplier split + price-spike alerts --------------------------------
create or replace function analytics.purchasing(p_from date default null, p_to date default null)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_from date; v_to date; v_wh int[]; v_trend jsonb; v_sup jsonb; v_alerts jsonb;
begin
  v_wh   := analytics.scope_warehouses();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 364);

  select coalesce(jsonb_agg(row_to_json(t) order by t.business_month), '[]'::jsonb) into v_trend from (
    select business_month, round(sum(net)) as net, sum(docs) as docs
    from analytics.mv_purchases
    where business_month between date_trunc('month',v_from) and v_to and warehouse_id = any(v_wh)
    group by business_month
  ) t;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_sup from (
    select supplier_name, round(sum(net)) as net, sum(docs) as docs
    from analytics.mv_purchases
    where business_month between date_trunc('month',v_from) and v_to and warehouse_id = any(v_wh)
    group by supplier_name order by net desc nulls last limit 15
  ) t;

  -- SKU price-rise alerts: step-up >10% vs last buy, or >20% vs 90-day average.
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_alerts from (
    select ingredient_name, unit_name, last_price, prev_price, pct_change, avg90, pct_vs_avg90, last_at,
      case when coalesce(pct_vs_avg90,0) >= 20 or coalesce(pct_change,0) >= 20 then 'P1' else 'P2' end as severity
    from analytics.mv_ingredient_prices
    where (coalesce(pct_change,0) >= 10 or coalesce(pct_vs_avg90,0) >= 20)
      and (analytics.is_admin() or warehouse_id = any(v_wh))
    order by greatest(coalesce(pct_change,0), coalesce(pct_vs_avg90,0)) desc
    limit 50
  ) t;

  return jsonb_build_object('from', v_from, 'to', v_to, 'trend', v_trend, 'suppliers', v_sup, 'alerts', v_alerts);
end $$;

-- ---- 6.6 Inventory valuation + movement reconciliation ------------------------------------------
create or replace function analytics.inventory_overview(p_all boolean default false)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_wh int[]; v_by_wh jsonb; v_by_grp jsonb; v_moves jsonb; v_total numeric; v_date date;
begin
  -- Core 5 analysed warehouses by default; admins may switch to all 11 (p_all=true).
  v_wh := case when p_all and analytics.is_admin()
            then array(select fruitsys_warehouse_id from sync_ops.map_locations)
            else analytics.scope_warehouses() end;
  select max(snapshot_date) into v_date from fruitsys.daily_stock_snapshots;
  select coalesce(sum(value),0) into v_total from analytics.mv_stock_valuation where warehouse_id = any(v_wh);

  select coalesce(jsonb_agg(row_to_json(t) order by t.value desc), '[]'::jsonb) into v_by_wh from (
    select v.warehouse_id, ml.warehouse_name, round(sum(v.value)) as value,
           count(*) as lines, count(*) filter (where v.qty < 0) as negative_lines
    from analytics.mv_stock_valuation v
    left join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = v.warehouse_id
    where v.warehouse_id = any(v_wh)
    group by v.warehouse_id, ml.warehouse_name
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.value desc), '[]'::jsonb) into v_by_grp from (
    select coalesce(group_name,'—') as group_name, round(sum(value)) as value, count(*) as lines
    from analytics.mv_stock_valuation where warehouse_id = any(v_wh)
    group by group_name order by sum(value) desc nulls last limit 20
  ) t;

  -- Reconciliation: net movement value by document type over the last 12 months (theoretical draw-down).
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_moves from (
    select type, round(sum(value_net)) as value_net, sum(docs) as docs
    from analytics.mv_stock_movements where warehouse_id = any(v_wh)
    group by type order by sum(abs(value_net)) desc
  ) t;

  return jsonb_build_object('snapshot_date', v_date, 'total_value', round(v_total),
    'by_warehouse', v_by_wh, 'by_group', v_by_grp, 'movements', v_moves);
end $$;

-- ---- 6.7 Problem items (P0/P1/P2) from the data-quality board -----------------------------------
create or replace function analytics.dq_list(p_severity text default null)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_wh int[]; v_rest int[]; v_counts jsonb; v_rows jsonb;
begin
  v_wh := analytics.scope_warehouses(); v_rest := analytics.scope_restaurants();
  select jsonb_object_agg(severity, c) into v_counts from (
    select severity, count(*) c from sync_ops.dq_flags
    where (analytics.is_admin() or warehouse_id = any(v_wh) or restaurant_id = any(v_rest))
    group by severity
  ) s;
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_rows from (
    select severity, kind, entity_type, label, warehouse_id, restaurant_id, value, detail, business_date
    from sync_ops.dq_flags
    where (p_severity is null or severity = p_severity)
      and (analytics.is_admin() or warehouse_id = any(v_wh) or restaurant_id = any(v_rest))
    order by severity, value desc nulls last
    limit 500
  ) t;
  return jsonb_build_object('counts', coalesce(v_counts,'{}'::jsonb), 'rows', v_rows);
end $$;

-- ---- 6.8 Daily audit panel R1–R4 (Time Out Market downgraded to info in R1/R3) ------------------
create or replace function analytics.audit(p_date date default null)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_date date; v_rest int[]; v_wh int[]; v_rows jsonb;
begin
  v_rest := analytics.scope_restaurants(); v_wh := analytics.scope_warehouses();
  v_date := coalesce(p_date, (select max(business_date) from analytics.mv_sales_daily));

  with checks as (
    -- R1: every analysed restaurant booked revenue on the audit day (TOM has no POS → info).
    select 'R1' as rule, 'Revenue present per store' as title, mr.restaurant_name as subject,
      case when coalesce(d.gross,0) > 0 then 'ok' else 'P1' end as severity,
      coalesce(round(d.gross),0)::text || ' Ft gross' as detail
    from sync_ops.map_restaurants mr
    left join analytics.mv_sales_daily d on d.restaurant_id = mr.fruitsys_restaurant_id and d.business_date = v_date
    where mr.include_in_analytics and mr.fruitsys_restaurant_id = any(v_rest)
    union all
    -- R2: SKU purchase-price spikes (>20% vs 90-day average).
    select 'R2', 'Purchase price spikes', ip.ingredient_name,
      case when coalesce(ip.pct_vs_avg90,0) >= 20 then 'P1' else 'ok' end,
      'last ' || ip.last_price || ' vs 90d avg ' || coalesce(ip.avg90,0) || ' (' || coalesce(ip.pct_vs_avg90,0) || '%)'
    from analytics.mv_ingredient_prices ip
    where coalesce(ip.pct_vs_avg90,0) >= 20 and (analytics.is_admin() or ip.warehouse_id = any(v_wh))
    union all
    -- R3: stock health — negative / absurd valuation (external-POS warehouse TOM downgraded to info).
    select 'R3', 'Stock health', ml.warehouse_name,
      case when ml.is_external_pos then 'info'
           when v.value > 2000000 or v.qty < 0 then 'P0'
           else 'ok' end,
      v.ingredient_name || ': qty ' || v.qty || ', value ' || round(v.value) || ' Ft'
    from analytics.mv_stock_valuation v
    join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = v.warehouse_id
    where (v.value > 2000000 or v.qty < 0) and v.warehouse_id = any(v_wh)
    union all
    -- R4: menu items priced but missing recipe/cost.
    select 'R4', 'Menu without recipe/cost', cc.name,
      'P2', cc.category || ' @ ' || round(cc.price) || ' Ft'
    from fruitsys.cost_calc cc
    where coalesce(cc.inactive,false)=false and cc.price>0 and (cc.cost_net is null or cc.cost_net=0)
      and cc.restaurant_id = any(v_rest)
  )
  select coalesce(jsonb_agg(row_to_json(c)), '[]'::jsonb) into v_rows
  from (select * from checks order by rule, (severity='ok'), subject limit 500) c;

  return jsonb_build_object('date', v_date, 'checks', v_rows);
end $$;

-- ---- 6.9 reference: which warehouses/restaurants the caller may see, for the UI toggles ----------
create or replace function analytics.scope_info()
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_wh jsonb; v_rest jsonb;
begin
  select coalesce(jsonb_agg(row_to_json(t) order by t.fruitsys_warehouse_id), '[]'::jsonb) into v_wh from (
    select fruitsys_warehouse_id, warehouse_name, include_in_analytics, is_external_pos, is_central_kitchen
    from sync_ops.map_locations
    where analytics.is_admin() or fruitsys_warehouse_id = any(analytics.scope_warehouses())
  ) t;
  select coalesce(jsonb_agg(row_to_json(t) order by t.fruitsys_restaurant_id), '[]'::jsonb) into v_rest from (
    select fruitsys_restaurant_id, restaurant_name
    from sync_ops.map_restaurants
    where analytics.is_admin() or fruitsys_restaurant_id = any(analytics.scope_restaurants())
  ) t;
  return jsonb_build_object('is_admin', analytics.is_admin(),
    'max_date', (select max(business_date) from analytics.mv_sales_daily),
    'min_date', (select min(business_date) from analytics.mv_sales_daily),
    'warehouses', v_wh, 'restaurants', v_rest);
end $$;

-- ================================================================================================
-- 7. analytics.refresh_all() — rebuild every materialized view + the data-quality board
-- ================================================================================================
create or replace function analytics.refresh_all()
returns void language plpgsql security definer set search_path = analytics, sync_ops, public as $$
begin
  refresh materialized view analytics.mv_sales_daily;
  refresh materialized view analytics.mv_sales_items;
  refresh materialized view analytics.mv_sales_hourly;
  refresh materialized view analytics.mv_purchases;
  refresh materialized view analytics.mv_ingredient_prices;
  refresh materialized view analytics.mv_stock_valuation;
  refresh materialized view analytics.mv_stock_movements;
  perform analytics.rebuild_dq_flags();
end $$;

-- ================================================================================================
-- 8. Grants
-- ================================================================================================

-- 8a. App users reach analytics only through the SECURITY DEFINER RPCs above (never the matviews,
--     which read hidden fruitsys). PostgREST exposes analytics via PGRST_DB_SCHEMAS=ordering,public,analytics.
--     Postgres grants EXECUTE to PUBLIC by default, so revoke that first and hand execute only to
--     authenticated — anon (unauthenticated) gets no analytics access at all.
grant usage on schema analytics to authenticated;
revoke all on all functions in schema analytics from public;
revoke usage on schema analytics from anon;
grant execute on function
  analytics.overview(date,date,boolean), analytics.sales_trend(date,date,text,boolean),
  analytics.top_items(date,date,int), analytics.hourly(date,date),
  analytics.purchasing(date,date), analytics.inventory_overview(boolean),
  analytics.dq_list(text), analytics.audit(date), analytics.scope_info()
to authenticated;

-- 8b. Least-privilege direct-PG sync role: read/write ONLY sync_ops, fruitsys_raw, fruitsys, analytics.
--     Never ordering or public. (Role already exists on the VPS with a password; keep it as-is.)
do $$ begin create role fruitsys_sync login; exception when duplicate_object then null; end $$;

grant usage on schema sync_ops, fruitsys_raw, fruitsys, analytics to fruitsys_sync;

grant select, insert, update, delete on all tables in schema sync_ops    to fruitsys_sync;
grant select, insert, update, delete on all tables in schema fruitsys_raw to fruitsys_sync;
grant select, insert, update, delete on all tables in schema fruitsys     to fruitsys_sync;
grant select on all tables in schema analytics to fruitsys_sync;  -- matviews/views are read-only

grant usage, select, update on all sequences in schema sync_ops    to fruitsys_sync;
grant usage, select, update on all sequences in schema fruitsys_raw to fruitsys_sync;
grant usage, select, update on all sequences in schema fruitsys     to fruitsys_sync;
grant usage, select, update on all sequences in schema analytics    to fruitsys_sync;

grant execute on function analytics.refresh_all(), analytics.rebuild_dq_flags() to fruitsys_sync;

alter default privileges in schema sync_ops    grant select, insert, update, delete on tables to fruitsys_sync;
alter default privileges in schema fruitsys_raw grant select, insert, update, delete on tables to fruitsys_sync;
alter default privileges in schema fruitsys     grant select, insert, update, delete on tables to fruitsys_sync;
alter default privileges in schema analytics    grant select on tables to fruitsys_sync;
alter default privileges in schema sync_ops    grant usage, select, update on sequences to fruitsys_sync;
alter default privileges in schema fruitsys_raw grant usage, select, update on sequences to fruitsys_sync;
alter default privileges in schema fruitsys     grant usage, select, update on sequences to fruitsys_sync;
alter default privileges in schema analytics    grant usage, select, update on sequences to fruitsys_sync;

-- Belt-and-braces: make sure the sync role can never write ordering/public.
revoke all on all tables in schema ordering from fruitsys_sync;
revoke all on all tables in schema public   from fruitsys_sync;

-- 8c. Postgres owns the SECURITY DEFINER functions, so they can read fruitsys/sync_ops regardless of
--     the caller. fruitsys itself is NOT in PGRST_DB_SCHEMAS, so it stays off the REST API.
