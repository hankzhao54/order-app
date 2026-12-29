-- 022: Price-surge v2 (Item 56) — unit-normalized, outlier-isolated, cost-impact-ranked alerts
-- ================================================================================================
-- Rebuilds analytics.mv_ingredient_prices, adds analytics.mv_price_outliers, and upgrades
-- analytics.purchasing() + analytics.audit() (R2) + analytics.refresh_all() per the 7 approved
-- audit rules:
--
--   1. Unit normalization first:
--        * mass   : g -> kg (price * 1000, qty / 1000), dkg -> kg (price * 100, qty / 100), kg -> kg
--        * volume : ml -> l (price * 1000, qty / 1000), dl -> l (price * 10, qty / 10), l/liter -> l
--        * count  : db / darab / pcs -> db
--        * special packaging units (e.g. 550ml, 454g, 2,27kg, 8liter, 10liter olaj, 24rekesz)
--          are NEVER mixed across different pack sizes or base units; compared only within the
--          exact same normalized packaging unit. Real standardized unit is always exposed.
--   2. Robust comparison basis:
--        * current price  = qty-weighted average price on the latest valid purchase day
--                           SUM(line_total_net) / SUM(norm_qty)
--        * baseline price = median (percentile_cont(0.5)) of prior 120-day valid purchase-day
--                           weighted unit prices (excluding current day, requiring >= 2 prior days)
--   3. Same-supplier hike vs supplier-switch diff:
--        * Prefer comparing against the same supplier's prior 120-day history (when >= 2 prior
--          purchase days exist for that supplier).
--        * Otherwise compare against all-supplier prior 120-day history and tag
--          supplier_changed = true when current main supplier != prior baseline main supplier.
--   4. Recency, materiality, and hike thresholds:
--        * latest valid purchase within 45 days of anchor date (greatest of max purchase/sales day)
--        * 90-day cumulative clean spend >= 30,000 Ft
--        * price increase >= 10%
--   5. Strict 5x outlier isolation (NEVER relaxed):
--        * Any purchase line whose normalized unit price is >= 5x or <= 0.2x the ingredient+unit
--          reference median (percentile_disc(0.5) over recent 180d, falling back to all history)
--          is isolated into analytics.mv_price_outliers ("Suspect unit prices — needs check").
--        * Outliers NEVER enter current price, baseline median, 90-day spend/qty, or alerts.
--   6. Exclude internal / semi-finished production receipts:
--        * Filters out supplier Rendezvény (case/accent-insensitive) and ingredient names carrying
--          internal semi-finished markers (_KK, _TI, _BI).
--   7. Rank by estimated 90-day extra spend:
--        * est_cost_impact = ROUND((last_price - baseline_price) * qty90) descending.
--
-- Compatibility & security:
--   * Compatible both standalone on inventory-v1 and after PR #17 (019) / PR #19 (021):
--     - Replaces analytics.purchasing with signature (p_from date, p_to date, p_days int)
--       after dropping legacy (date, date) overload to prevent PostgREST PGRST203 ambiguity.
--     - Idempotently defines analytics.v_purchases_daily (exact match to 019/021).
--     - Delegates date-window resolution to analytics.resolve_date_window() when 021 is installed.
--   * 5-role isolation:
--     - admin / finance_audit -> Core-5 group view (via fast materialized views).
--     - store_manager         -> strictly isolated to their single mapped warehouse (never leaks
--                                other stores or Central Kitchen prices/spend).
--     - other roles           -> 42501 via analytics.scope_warehouses() / require_read_access().
--     - anon / public         -> EXECUTE revoked.
--   * All created/replaced objects are owned by postgres with internal helpers locked down.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. Idempotent day-exact purchases view (matches 019 / 021 byte-for-byte)
-- ------------------------------------------------------------------------------------------------
create or replace view analytics.v_purchases_daily as
  select (timezone('Europe/Budapest', sd.at))::date as business_date,
         sd.to_warehouse_id                         as warehouse_id,
         sd.supplier_id,
         coalesce(sd.supplier_name, '—')            as supplier_name,
         sum(sd.total_net)                          as net,
         sum(sd.total_gross)                        as gross,
         count(*)                                   as docs
  from fruitsys.stock_docs sd
  where sd.type = 'bevetelezes'
  group by 1, 2, 3, 4;

alter view analytics.v_purchases_daily owner to postgres;
revoke all on analytics.v_purchases_daily from public, anon, authenticated, service_role;
grant select on analytics.v_purchases_daily to fruitsys_sync;

-- ------------------------------------------------------------------------------------------------
-- 2. Pure immutable helpers: unit normalization & internal-doc exclusion
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.normalize_purchase_unit(p_raw_unit text)
returns table (std_unit text, qty_factor numeric, price_factor numeric)
language sql immutable strict
set search_path = analytics, public
as $$
  with u as (
    select lower(trim(p_raw_unit)) as raw
  )
  select
    case raw
      when 'g'     then 'kg'
      when 'dkg'   then 'kg'
      when 'kg'    then 'kg'
      when 'ml'    then 'l'
      when 'dl'    then 'l'
      when 'l'     then 'l'
      when 'liter' then 'l'
      when 'db'    then 'db'
      when 'darab' then 'db'
      when 'pcs'   then 'db'
      else raw
    end as std_unit,
    case raw
      when 'g'   then 0.001::numeric
      when 'dkg' then 0.01::numeric
      when 'ml'  then 0.001::numeric
      when 'dl'  then 0.1::numeric
      else 1.0::numeric
    end as qty_factor,
    case raw
      when 'g'   then 1000.0::numeric
      when 'dkg' then 100.0::numeric
      when 'ml'  then 1000.0::numeric
      when 'dl'  then 10.0::numeric
      else 1.0::numeric
    end as price_factor
  from u;
$$;

alter function analytics.normalize_purchase_unit(text) owner to postgres;
revoke all on function analytics.normalize_purchase_unit(text) from public, anon, authenticated, service_role;

create or replace function analytics.is_excluded_purchase_line(p_supplier text, p_ingredient text)
returns boolean
language sql immutable
set search_path = analytics, public
as $$
  select
    lower(trim(coalesce(p_supplier, ''))) in ('rendezvény', 'rendezveny')
    or coalesce(p_ingredient, '') ~* '_(KK|TI|BI)(\y|_)';
$$;

alter function analytics.is_excluded_purchase_line(text, text) owner to postgres;
revoke all on function analytics.is_excluded_purchase_line(text, text) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. Scoped computation helpers (single source of truth for both matviews & store_manager scope)
-- ------------------------------------------------------------------------------------------------

-- 3a. 5x outlier lines for a given set of warehouses
create or replace function analytics.compute_price_outliers(p_wh int[])
returns table (
  doc_id          int,
  ingredient_name text,
  std_unit        text,
  raw_unit_name   text,
  purchase_date   date,
  warehouse_id    int,
  warehouse_name  text,
  supplier_name   text,
  qty             numeric,
  norm_qty        numeric,
  unit_price_net  numeric,
  norm_price      numeric,
  median_price    numeric,
  ratio           numeric,
  line_total_net  numeric,
  anchor_date     date
)
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with base as materialized (
    select
      sdl.doc_id,
      sdl.ingredient_name,
      date(timezone('Europe/Budapest', sd.at)) as purchase_date,
      coalesce(sd.to_warehouse_id, sdl.warehouse_id) as warehouse_id,
      coalesce(ml.warehouse_name, sdl.warehouse_name) as warehouse_name,
      nullif(trim(coalesce(sd.supplier_name, '')), '') as supplier_name,
      sdl.unit_name as raw_unit_name,
      u.std_unit,
      sdl.qty,
      sdl.qty * u.qty_factor as norm_qty,
      sdl.unit_price_net,
      sdl.unit_price_net * u.price_factor as norm_price,
      coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) as line_total_net
    from fruitsys.stock_doc_lines sdl
    join fruitsys.stock_docs sd on sd.id = sdl.doc_id
    left join sync_ops.map_locations ml
      on ml.fruitsys_warehouse_id = coalesce(sd.to_warehouse_id, sdl.warehouse_id)
    cross join lateral analytics.normalize_purchase_unit(sdl.unit_name) u
    where sd.type = 'bevetelezes'
      and coalesce(sd.to_warehouse_id, sdl.warehouse_id) = any(p_wh)
      and sdl.qty is not null and sdl.qty > 0
      and sdl.unit_price_net is not null and sdl.unit_price_net > 0
      and coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) > 0
      and coalesce(trim(sdl.ingredient_name), '') <> ''
      and coalesce(trim(sdl.unit_name), '') <> ''
      and not analytics.is_excluded_purchase_line(sd.supplier_name, sdl.ingredient_name)
  ),
  anchor as (
    select greatest(
      coalesce((select max(b.purchase_date) from base b), current_date),
      coalesce((select max(business_date) from analytics.mv_sales_daily),
               (select max(b.purchase_date) from base b), current_date)
    ) as max_d
  ),
  med_ref as materialized (
    select
      b.ingredient_name,
      b.std_unit,
      case
        when count(*) filter (where b.purchase_date >= a.max_d - 180) >= 3
        then (percentile_disc(0.5) within group (order by b.norm_price)
              filter (where b.purchase_date >= a.max_d - 180))::numeric
        else (percentile_disc(0.5) within group (order by b.norm_price))::numeric
      end as ref_median,
      count(*) as total_lines
    from base b
    cross join anchor a
    group by b.ingredient_name, b.std_unit
  )
  select
    b.doc_id,
    b.ingredient_name,
    b.std_unit,
    b.raw_unit_name,
    b.purchase_date,
    b.warehouse_id,
    b.warehouse_name,
    b.supplier_name,
    round(b.qty, 3) as qty,
    round(b.norm_qty, 3) as norm_qty,
    round(b.unit_price_net, 2) as unit_price_net,
    round(b.norm_price, 2) as norm_price,
    round(m.ref_median, 2) as median_price,
    round(b.norm_price / nullif(m.ref_median, 0), 2) as ratio,
    round(b.line_total_net) as line_total_net,
    a.max_d as anchor_date
  from base b
  join med_ref m
    on m.ingredient_name = b.ingredient_name
   and m.std_unit = b.std_unit
  cross join anchor a
  where m.total_lines >= 3
    and (b.norm_price >= m.ref_median * 5.0 or b.norm_price <= m.ref_median / 5.0);
$$;

alter function analytics.compute_price_outliers(int[]) owner to postgres;
revoke all on function analytics.compute_price_outliers(int[]) from public, anon, authenticated, service_role;

-- 3b. Price-surge metrics for a given set of warehouses
create or replace function analytics.compute_ingredient_prices(p_wh int[])
returns table (
  ingredient_name   text,
  std_unit          text,
  warehouse_ids     int[],
  last_at           date,
  last_price        numeric,
  baseline_price    numeric,
  pct_change        numeric,
  spend90           numeric,
  qty90             numeric,
  est_cost_impact   numeric,
  prior_days        int,
  last_supplier     text,
  baseline_supplier text,
  supplier_changed  boolean,
  is_alert          boolean,
  severity          text,
  anchor_date       date
)
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with base as materialized (
    select
      sdl.ingredient_name,
      date(timezone('Europe/Budapest', sd.at)) as d,
      coalesce(sd.to_warehouse_id, sdl.warehouse_id) as warehouse_id,
      nullif(trim(coalesce(sd.supplier_name, '')), '') as supplier_name,
      u.std_unit,
      sdl.qty * u.qty_factor as norm_qty,
      sdl.unit_price_net * u.price_factor as norm_price,
      coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) as line_total_net
    from fruitsys.stock_doc_lines sdl
    join fruitsys.stock_docs sd on sd.id = sdl.doc_id
    cross join lateral analytics.normalize_purchase_unit(sdl.unit_name) u
    where sd.type = 'bevetelezes'
      and coalesce(sd.to_warehouse_id, sdl.warehouse_id) = any(p_wh)
      and sdl.qty is not null and sdl.qty > 0
      and sdl.unit_price_net is not null and sdl.unit_price_net > 0
      and coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) > 0
      and coalesce(trim(sdl.ingredient_name), '') <> ''
      and coalesce(trim(sdl.unit_name), '') <> ''
      and not analytics.is_excluded_purchase_line(sd.supplier_name, sdl.ingredient_name)
  ),
  anchor as (
    select greatest(
      coalesce((select max(b.d) from base b), current_date),
      coalesce((select max(business_date) from analytics.mv_sales_daily),
               (select max(b.d) from base b), current_date)
    ) as max_d
  ),
  med_ref as materialized (
    select
      b.ingredient_name,
      b.std_unit,
      case
        when count(*) filter (where b.d >= a.max_d - 180) >= 3
        then (percentile_disc(0.5) within group (order by b.norm_price)
              filter (where b.d >= a.max_d - 180))::numeric
        else (percentile_disc(0.5) within group (order by b.norm_price))::numeric
      end as ref_median,
      count(*) as total_lines
    from base b
    cross join anchor a
    group by b.ingredient_name, b.std_unit
  ),
  -- Rule 5: strictly exclude >= 5x or <= 0.2x outlier lines from all price & spend calculations
  clean_lines as materialized (
    select b.*
    from base b
    join med_ref m
      on m.ingredient_name = b.ingredient_name
     and m.std_unit = b.std_unit
    where not (
      m.total_lines >= 3
      and (b.norm_price >= m.ref_median * 5.0 or b.norm_price <= m.ref_median / 5.0)
    )
  ),
  -- Rule 2: quantity-weighted daily average price per (ingredient, std_unit, day)
  daily_all as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      c.d,
      sum(c.line_total_net) / nullif(sum(c.norm_qty), 0) as wavg_price,
      sum(c.norm_qty) as day_qty,
      sum(c.line_total_net) as day_spend
    from clean_lines c
    group by c.ingredient_name, c.std_unit, c.d
  ),
  -- Per-supplier daily weighted average price for same-supplier comparison (Rule 3)
  daily_sup as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      c.supplier_name,
      c.d,
      sum(c.line_total_net) / nullif(sum(c.norm_qty), 0) as wavg_price,
      sum(c.line_total_net) as sup_spend
    from clean_lines c
    where c.supplier_name is not null
    group by c.ingredient_name, c.std_unit, c.supplier_name, c.d
  ),
  latest_day_raw as materialized (
    select distinct on (da.ingredient_name, da.std_unit)
      da.ingredient_name,
      da.std_unit,
      da.d as last_at,
      da.wavg_price as last_price
    from daily_all da
    order by da.ingredient_name, da.std_unit, da.d desc
  ),
  latest_sup as materialized (
    select distinct on (l.ingredient_name, l.std_unit)
      l.ingredient_name,
      l.std_unit,
      ds.supplier_name as last_supplier
    from latest_day_raw l
    join daily_sup ds
      on ds.ingredient_name = l.ingredient_name
     and ds.std_unit = l.std_unit
     and ds.d = l.last_at
    order by l.ingredient_name, l.std_unit, ds.sup_spend desc, ds.supplier_name
  ),
  latest_day as materialized (
    select
      l.ingredient_name,
      l.std_unit,
      l.last_at,
      l.last_price,
      ls.last_supplier
    from latest_day_raw l
    left join latest_sup ls
      on ls.ingredient_name = l.ingredient_name
     and ls.std_unit = l.std_unit
  ),
  wh_agg as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      array_agg(distinct c.warehouse_id order by c.warehouse_id) as warehouse_ids
    from clean_lines c
    group by c.ingredient_name, c.std_unit
  ),
  -- Rule 4 & Rule 7: 90-day clean spend and normalized quantity
  win90 as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      sum(c.line_total_net) as spend90,
      sum(c.norm_qty) as qty90
    from clean_lines c
    cross join anchor a
    where c.d >= a.max_d - 90
    group by c.ingredient_name, c.std_unit
  ),
  -- Rule 2: prior 120d median across all suppliers (excluding current day)
  prior_all as materialized (
    select
      l.ingredient_name,
      l.std_unit,
      count(*)::int as prior_days,
      (percentile_cont(0.5) within group (order by da.wavg_price))::numeric as baseline_all
    from latest_day l
    join daily_all da
      on da.ingredient_name = l.ingredient_name
     and da.std_unit = l.std_unit
     and da.d < l.last_at
     and da.d >= l.last_at - 120
    group by l.ingredient_name, l.std_unit
  ),
  -- Dominant supplier in prior 120d window (by spend)
  prior_main_sup as materialized (
    select distinct on (l.ingredient_name, l.std_unit)
      l.ingredient_name,
      l.std_unit,
      ds.supplier_name as prior_main_supplier
    from latest_day l
    join daily_sup ds
      on ds.ingredient_name = l.ingredient_name
     and ds.std_unit = l.std_unit
     and ds.d < l.last_at
     and ds.d >= l.last_at - 120
    group by l.ingredient_name, l.std_unit, ds.supplier_name
    order by l.ingredient_name, l.std_unit, sum(ds.sup_spend) desc, ds.supplier_name
  ),
  -- Rule 3: same-supplier prior 120d median (preferred whenever >= 2 valid prior days exist)
  prior_same_sup as materialized (
    select
      l.ingredient_name,
      l.std_unit,
      count(*)::int as same_sup_days,
      (percentile_cont(0.5) within group (order by ds.wavg_price))::numeric as baseline_same_sup
    from latest_day l
    join daily_sup ds
      on ds.ingredient_name = l.ingredient_name
     and ds.std_unit = l.std_unit
     and ds.supplier_name = l.last_supplier
     and ds.d < l.last_at
     and ds.d >= l.last_at - 120
    where l.last_supplier is not null
    group by l.ingredient_name, l.std_unit
  ),
  combined as (
    select
      l.ingredient_name,
      l.std_unit,
      wa.warehouse_ids,
      l.last_at,
      l.last_price,
      case
        when coalesce(ps.same_sup_days, 0) >= 2 then ps.baseline_same_sup
        else pa.baseline_all
      end as baseline_price,
      case
        when coalesce(ps.same_sup_days, 0) >= 2 then ps.same_sup_days
        else coalesce(pa.prior_days, 0)
      end as prior_days,
      l.last_supplier,
      case
        when coalesce(ps.same_sup_days, 0) >= 2 then l.last_supplier
        else pms.prior_main_supplier
      end as baseline_supplier,
      case
        when coalesce(ps.same_sup_days, 0) >= 2 then false
        when l.last_supplier is not null
         and pms.prior_main_supplier is not null
         and l.last_supplier <> pms.prior_main_supplier
        then true
        else false
      end as supplier_changed,
      coalesce(w.spend90, 0) as spend90,
      coalesce(w.qty90, 0) as qty90,
      a.max_d as anchor_date
    from latest_day l
    cross join anchor a
    left join wh_agg wa
      on wa.ingredient_name = l.ingredient_name and wa.std_unit = l.std_unit
    left join prior_all pa
      on pa.ingredient_name = l.ingredient_name and pa.std_unit = l.std_unit
    left join prior_same_sup ps
      on ps.ingredient_name = l.ingredient_name and ps.std_unit = l.std_unit
    left join prior_main_sup pms
      on pms.ingredient_name = l.ingredient_name and pms.std_unit = l.std_unit
    left join win90 w
      on w.ingredient_name = l.ingredient_name and w.std_unit = l.std_unit
  ),
  scored as (
    select
      c.ingredient_name,
      c.std_unit,
      c.warehouse_ids,
      c.last_at,
      round(c.last_price, 2) as last_price,
      round(c.baseline_price, 2) as baseline_price,
      case
        when c.baseline_price is not null and c.baseline_price > 0
        then round((c.last_price - c.baseline_price) / c.baseline_price * 100.0, 1)
      end as pct_change,
      round(c.spend90) as spend90,
      round(c.qty90, 2) as qty90,
      case
        when c.baseline_price is not null and c.baseline_price > 0
        then round((c.last_price - c.baseline_price) * c.qty90)
      end as est_cost_impact,
      c.prior_days,
      c.last_supplier,
      c.baseline_supplier,
      c.supplier_changed,
      c.anchor_date
    from combined c
  )
  select
    s.ingredient_name,
    s.std_unit,
    s.warehouse_ids,
    s.last_at,
    s.last_price,
    s.baseline_price,
    s.pct_change,
    s.spend90,
    s.qty90,
    s.est_cost_impact,
    s.prior_days,
    s.last_supplier,
    s.baseline_supplier,
    s.supplier_changed,
    (
      s.last_at >= s.anchor_date - 45
      and s.spend90 >= 30000
      and s.prior_days >= 2
      and coalesce(s.pct_change, 0) >= 10.0
    ) as is_alert,
    case
      when coalesce(s.pct_change, 0) >= 20.0 or coalesce(s.est_cost_impact, 0) >= 50000
      then 'P1'
      else 'P2'
    end as severity,
    s.anchor_date
  from scored s;
$$;

alter function analytics.compute_ingredient_prices(int[]) owner to postgres;
revoke all on function analytics.compute_ingredient_prices(int[]) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 4. Materialized views for Core-5 group view (fast path for admin & finance_audit)
-- ------------------------------------------------------------------------------------------------
drop materialized view if exists analytics.mv_ingredient_prices cascade;
create materialized view analytics.mv_ingredient_prices as
select *
from analytics.compute_ingredient_prices(
  array(select fruitsys_warehouse_id from sync_ops.map_locations where include_in_analytics)
);

alter materialized view analytics.mv_ingredient_prices owner to postgres;
revoke all on analytics.mv_ingredient_prices from public, anon, authenticated, service_role;
grant select on analytics.mv_ingredient_prices to fruitsys_sync;

create index if not exists mv_ingredient_prices_alert_idx
  on analytics.mv_ingredient_prices (is_alert, est_cost_impact desc)
  where is_alert;
create index if not exists mv_ingredient_prices_name_idx
  on analytics.mv_ingredient_prices (ingredient_name, std_unit);

drop materialized view if exists analytics.mv_price_outliers cascade;
create materialized view analytics.mv_price_outliers as
select *
from analytics.compute_price_outliers(
  array(select fruitsys_warehouse_id from sync_ops.map_locations where include_in_analytics)
);

alter materialized view analytics.mv_price_outliers owner to postgres;
revoke all on analytics.mv_price_outliers from public, anon, authenticated, service_role;
grant select on analytics.mv_price_outliers to fruitsys_sync;

create index if not exists mv_price_outliers_date_idx
  on analytics.mv_price_outliers (purchase_date desc, line_total_net desc);
create index if not exists mv_price_outliers_wh_idx
  on analytics.mv_price_outliers (warehouse_id, purchase_date desc);

-- ------------------------------------------------------------------------------------------------
-- 5. analytics.purchasing(p_from, p_to, p_days) — upgraded alerts + isolated 5x outliers
--    Drops legacy (date, date) overload to prevent PostgREST PGRST203 overload ambiguity.
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.purchasing(date, date);
drop function if exists analytics.purchasing(date, date, int);

create or replace function analytics.purchasing(
  p_from date default null,
  p_to   date default null,
  p_days int  default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from       date;
  v_to         date;
  v_wh         int[];
  v_rest       int[];
  v_is_group   boolean;
  v_trend      jsonb;
  v_sup        jsonb;
  v_alerts     jsonb;
  v_outliers   jsonb;
  v_anchor     date;
  v_alert_cnt  int := 0;
  v_same_cnt   int := 0;
  v_switch_cnt int := 0;
  v_out_cnt    int := 0;
begin
  -- Enforces 5-role access gate via require_read_access()
  v_wh       := analytics.scope_warehouses();
  v_rest     := analytics.scope_restaurants();
  v_is_group := ordering.my_role()::text in ('admin', 'finance_audit');

  -- Date window resolution: delegate to PR #19 (021) helper when installed; fallback cleanly otherwise.
  if to_regprocedure('analytics.resolve_date_window(date,date,integer,integer,integer[])') is not null then
    execute 'select v_from, v_to from analytics.resolve_date_window($1, $2, $3, 365, $4)'
      into v_from, v_to
      using p_from, p_to, p_days, v_rest;
  else
    v_to := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
    if p_from is not null then
      v_from := p_from;
    elsif p_days is not null and p_days > 0 then
      v_from := v_to - (p_days - 1);
    else
      v_from := v_to - 364;
    end if;
  end if;

  -- Monthly goods-in trend (day-exact within [v_from, v_to])
  select coalesce(jsonb_agg(row_to_json(t) order by t.business_month), '[]'::jsonb)
    into v_trend
  from (
    select date_trunc('month', business_date)::date as business_month,
           round(sum(net)) as net,
           sum(docs)       as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to
      and warehouse_id = any(v_wh)
    group by date_trunc('month', business_date)::date
  ) t;

  -- Top suppliers (day-exact within [v_from, v_to])
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb)
    into v_sup
  from (
    select supplier_name,
           round(sum(net)) as net,
           sum(docs)       as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to
      and warehouse_id = any(v_wh)
    group by supplier_name
    order by net desc nulls last
    limit 15
  ) t;

  -- Price-rise alerts (Rules 1..7) & 5x outliers (Rule 5)
  -- Group readers (admin, finance_audit) hit the Core-5 materialized views;
  -- store_manager computes strictly within its single mapped warehouse.
  if v_is_group then
    select max(anchor_date) into v_anchor from analytics.mv_ingredient_prices;

    select
      coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb),
      count(*)::int,
      count(*) filter (where not t.supplier_changed)::int,
      count(*) filter (where t.supplier_changed)::int
      into v_alerts, v_alert_cnt, v_same_cnt, v_switch_cnt
    from (
      select
        ingredient_name,
        std_unit,
        baseline_price,
        last_price,
        pct_change,
        est_cost_impact,
        spend90,
        qty90,
        last_at,
        prior_days,
        last_supplier,
        baseline_supplier,
        supplier_changed,
        severity
      from analytics.mv_ingredient_prices
      where is_alert
      order by est_cost_impact desc nulls last, pct_change desc nulls last
      limit 50
    ) t;

    select
      coalesce(jsonb_agg(row_to_json(o)), '[]'::jsonb),
      count(*)::int
      into v_outliers, v_out_cnt
    from (
      select
        doc_id,
        ingredient_name,
        std_unit,
        raw_unit_name,
        purchase_date,
        warehouse_id,
        warehouse_name,
        supplier_name,
        qty,
        norm_qty,
        unit_price_net,
        norm_price,
        median_price,
        ratio,
        line_total_net
      from analytics.mv_price_outliers
      where purchase_date >= anchor_date - 90
      order by purchase_date desc, line_total_net desc nulls last
      limit 50
    ) o;
  else
    with scoped_prices as materialized (
      select * from analytics.compute_ingredient_prices(v_wh)
    ),
    alert_rows as (
      select
        ingredient_name,
        std_unit,
        baseline_price,
        last_price,
        pct_change,
        est_cost_impact,
        spend90,
        qty90,
        last_at,
        prior_days,
        last_supplier,
        baseline_supplier,
        supplier_changed,
        severity
      from scoped_prices
      where is_alert
      order by est_cost_impact desc nulls last, pct_change desc nulls last
      limit 50
    )
    select
      (select max(anchor_date) from scoped_prices),
      coalesce((select jsonb_agg(row_to_json(a)) from alert_rows a), '[]'::jsonb),
      (select count(*)::int from alert_rows),
      (select count(*)::int from alert_rows where not supplier_changed),
      (select count(*)::int from alert_rows where supplier_changed)
      into v_anchor, v_alerts, v_alert_cnt, v_same_cnt, v_switch_cnt;

    select
      coalesce(jsonb_agg(row_to_json(o)), '[]'::jsonb),
      count(*)::int
      into v_outliers, v_out_cnt
    from (
      select
        doc_id,
        ingredient_name,
        std_unit,
        raw_unit_name,
        purchase_date,
        warehouse_id,
        warehouse_name,
        supplier_name,
        qty,
        norm_qty,
        unit_price_net,
        norm_price,
        median_price,
        ratio,
        line_total_net
      from analytics.compute_price_outliers(v_wh)
      where purchase_date >= anchor_date - 90
      order by purchase_date desc, line_total_net desc nulls last
      limit 50
    ) o;
  end if;

  return jsonb_build_object(
    'from',        v_from,
    'to',          v_to,
    'anchor_date', v_anchor,
    'trend',       v_trend,
    'suppliers',   v_sup,
    'alerts',      v_alerts,
    'outliers',    v_outliers,
    'alert_meta',  jsonb_build_object(
      'anchor_date',           v_anchor,
      'recency_days',          45,
      'baseline_days',         120,
      'spend_window_days',     90,
      'min_spend_ft',          30000,
      'min_pct_change',        10,
      'outlier_factor',        5,
      'alert_count',           v_alert_cnt,
      'same_supplier_count',   v_same_cnt,
      'supplier_switch_count', v_switch_cnt,
      'outlier_count',         v_out_cnt
    )
  );
end $$;

alter function analytics.purchasing(date, date, int) owner to postgres;
revoke all on function analytics.purchasing(date, date, int) from public, anon;
grant execute on function analytics.purchasing(date, date, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 6. analytics.audit() — keep R2 aligned with the new unit-normalized mv_ingredient_prices
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.audit(p_date date default null)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_date     date;
  v_rest     int[];
  v_wh       int[];
  v_is_group boolean;
  v_rows     jsonb;
begin
  v_rest     := analytics.scope_restaurants();
  v_wh       := analytics.scope_warehouses();
  v_is_group := ordering.my_role()::text in ('admin', 'finance_audit');
  v_date     := coalesce(p_date, (select max(business_date) from analytics.mv_sales_daily));

  with checks as (
    -- R1: every analysed restaurant booked revenue on the audit day (TOM has no POS -> info).
    select 'R1' as rule, 'Revenue present per store' as title, mr.restaurant_name as subject,
      case when coalesce(d.gross, 0) > 0 then 'ok' else 'P1' end as severity,
      coalesce(round(d.gross), 0)::text || ' Ft gross' as detail
    from sync_ops.map_restaurants mr
    left join analytics.mv_sales_daily d
      on d.restaurant_id = mr.fruitsys_restaurant_id and d.business_date = v_date
    where mr.include_in_analytics and mr.fruitsys_restaurant_id = any(v_rest)
    union all
    -- R2: verified SKU purchase-price surges (v2 unit-normalized, outlier-isolated)
    select 'R2', 'Purchase price spikes', ip.ingredient_name,
      ip.severity,
      round(ip.baseline_price)::text || ' -> ' || round(ip.last_price)::text
        || ' Ft/' || ip.std_unit || ' (+' || ip.pct_change || '%, +'
        || coalesce(round(ip.est_cost_impact), 0)::text || ' Ft/90d)'
    from analytics.mv_ingredient_prices ip
    where v_is_group and ip.is_alert and not ip.supplier_changed
    union all
    select 'R2', 'Purchase price spikes', ip.ingredient_name,
      ip.severity,
      round(ip.baseline_price)::text || ' -> ' || round(ip.last_price)::text
        || ' Ft/' || ip.std_unit || ' (+' || ip.pct_change || '%, +'
        || coalesce(round(ip.est_cost_impact), 0)::text || ' Ft/90d)'
    from analytics.compute_ingredient_prices(v_wh) ip
    where (not v_is_group) and ip.is_alert and not ip.supplier_changed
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
    where coalesce(cc.inactive, false) = false and cc.price > 0 and (cc.cost_net is null or cc.cost_net = 0)
      and cc.restaurant_id = any(v_rest)
  )
  select coalesce(jsonb_agg(row_to_json(c)), '[]'::jsonb) into v_rows
  from (select * from checks order by rule, (severity = 'ok'), subject limit 500) c;

  return jsonb_build_object('date', v_date, 'checks', v_rows);
end $$;

alter function analytics.audit(date) owner to postgres;
revoke all on function analytics.audit(date) from public, anon;
grant execute on function analytics.audit(date) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 7. analytics.refresh_all() — include mv_price_outliers alongside mv_ingredient_prices
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.refresh_all()
returns void
language plpgsql security definer
set search_path = analytics, sync_ops, public
as $$
begin
  refresh materialized view analytics.mv_sales_daily;
  refresh materialized view analytics.mv_sales_items;
  refresh materialized view analytics.mv_sales_hourly;
  refresh materialized view analytics.mv_purchases;
  refresh materialized view analytics.mv_ingredient_prices;
  refresh materialized view analytics.mv_price_outliers;
  refresh materialized view analytics.mv_stock_valuation;
  refresh materialized view analytics.mv_stock_movements;
  perform analytics.rebuild_dq_flags();
end $$;

alter function analytics.refresh_all() owner to postgres;
revoke all on function analytics.refresh_all() from public, anon, authenticated;
grant execute on function analytics.refresh_all() to fruitsys_sync;
