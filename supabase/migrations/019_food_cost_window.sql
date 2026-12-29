-- ================================================================================================
-- 019_food_cost_window.sql
-- Fix the "food cost %" (食材成本率) so goods-in uses the SAME Budapest date window as sales,
-- and flag the ratio as "data incomplete" when a regular-purchasing warehouse has not recorded a
-- bevetelezés for longer than a configurable number of days inside the window.
--
-- Background: analytics.overview()/purchasing() summed analytics.mv_purchases, which is grouped by
-- business_MONTH (date_trunc('month', at)). With `business_month between date_trunc('month',v_from)
-- and v_to` a 30-day window (e.g. 2026-11-28..2026-12-27) pulled TWO whole months of purchases while
-- sales stayed at 30 days, inflating the ratio. This migration switches both functions to a day-grain
-- source (analytics.v_purchases_daily) filtered on business_date between v_from and v_to (both ends
-- inclusive, each document counted once). Net basis, document selection (type='bevetelezes') and the
-- "no dedup / no closed filter" rule are unchanged from mv_purchases — see PR notes.
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST afterwards:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/019_food_cost_window.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
--
-- Safe to re-run. Does NOT touch mv_purchases, refresh_all(), the inventory page, or any inventory
-- function (migration 018, a parallel branch, owns those). All new objects are owned by `postgres`
-- (never the supabase_admin superuser) and never grant EXECUTE/SELECT to anon or PUBLIC.
-- ================================================================================================

-- ------------------------------------------------------------------------------------------------
-- 1. Configurable thresholds for the data-incompleteness flag.
-- ------------------------------------------------------------------------------------------------
create table if not exists analytics.settings (
  key   text primary key,
  value numeric not null,
  note  text
);
alter table analytics.settings owner to postgres;
-- supabase_admin has an ALTER DEFAULT PRIVILEGES rule granting anon/authenticated/service_role SELECT
-- on anything it creates in schema analytics; strip it — config is reached only via the RPCs below.
revoke all on analytics.settings from public, anon, authenticated, service_role;

insert into analytics.settings(key, value, note) values
  ('food_cost_stale_days', 14,
   'Days a regular-purchasing warehouse may go without a bevetelezés (counting operating days only) '
   'before the food-cost ratio is flagged "data incomplete". Boss decision 2026-12-29.'),
  ('food_cost_missing_share', 0.25,
   'If this share of the window''s operating days fall in >stale_days purchase gaps, flag the whole '
   'window (secondary guard so a large historical hole still trips, while small old gaps only show in text).'),
  ('food_cost_active_min_days', 24,
   'Minimum distinct purchase-days in the 365 days ending at the window end for a warehouse to count '
   'as a "regular direct purchaser" and be eligible for the incompleteness check.')
on conflict (key) do nothing;

-- ------------------------------------------------------------------------------------------------
-- 2. Day-grain purchases source (same net/gross basis & doc selection as analytics.mv_purchases,
--    but keyed on the Budapest business DATE instead of the month). Sums are left unrounded so the
--    caller can round once over the exact window (matches round(sum(total_net)) over the raw docs).
--    Not a materialized view: 6k rows total → a direct aggregate is sub-ms and adds nothing to
--    analytics.refresh_all(). Reachable only through the SECURITY DEFINER RPCs (like the matviews).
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
-- Strip the supabase_admin→analytics default grant (anon/authenticated/service_role=SELECT): this view
-- reads hidden fruitsys and must be reachable ONLY through the SECURITY DEFINER RPCs, like the matviews.
revoke all on analytics.v_purchases_daily from public, anon, authenticated, service_role;
grant select on analytics.v_purchases_daily to fruitsys_sync;  -- mirror mv_* (read-only sync role)

-- ------------------------------------------------------------------------------------------------
-- 3. Data-completeness helper.
--    Returns {incomplete, stale_days, missing_share_threshold, window_days, stores:[...]} where
--    `stores` lists the regular warehouses that make the window incomplete (name + last doc date).
--
--    A warehouse is "regular" if it bought on >= food_cost_active_min_days distinct days in the 365
--    days ending at p_to (computed per window period, so historical views judge against their own
--    era — not today). Warehouses with no regular direct-purchasing habit (e.g. Tigris, Time Out,
--    which are supplied by transfer) are never flagged.
--
--    A window day is "missing" when the mapped store was OPEN that day (had receipts; warehouses with
--    no mapped restaurant, i.e. the central kitchen, count every day as operating) AND there was no
--    purchase that day AND more than stale_days have passed since the last purchase (measured on the
--    full timeline, so short windows inside a long stale stretch still register). Closed days (no
--    sales — holidays) are therefore never counted, with no holiday special-casing.
--
--    The window is flagged incomplete for a warehouse when EITHER the most recent day is still stale
--    and no purchase has been recorded after the window end (the "recent tail" — current data not yet
--    synced), OR the missing operating days are >= missing_share of operating days (a large hole).
--    Old, bounded gaps that stay under that share do not flag long windows — they only surface in the
--    per-store last-doc detail — so 12-month / all-history views are not permanently stuck.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.purchase_completeness(p_wh int[], p_from date, p_to date)
returns jsonb
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with cfg as (
    select coalesce((select value from analytics.settings where key = 'food_cost_stale_days'), 14)       as n,
           coalesce((select value from analytics.settings where key = 'food_cost_missing_share'), 0.25)   as p,
           coalesce((select value from analytics.settings where key = 'food_cost_active_min_days'), 24)   as amin
  ),
  regular as (  -- regular direct purchasers in scope, judged over the 365d ending at the window end
    select sd.to_warehouse_id as wh
    from fruitsys.stock_docs sd
    where sd.type = 'bevetelezes'
      and sd.to_warehouse_id = any(p_wh)
      and (timezone('Europe/Budapest', sd.at))::date between p_to - 364 and p_to
    group by sd.to_warehouse_id
    having count(distinct (timezone('Europe/Budapest', sd.at))::date) >= (select amin from cfg)
  ),
  wh_rest as (
    select ml.fruitsys_warehouse_id as wh, mr.fruitsys_restaurant_id as rest, ml.warehouse_name
    from sync_ops.map_locations ml
    left join sync_ops.map_restaurants mr on mr.location_id = ml.location_id
  ),
  pdays as (  -- every distinct purchase day per regular warehouse (full timeline, for staleness/tail)
    select distinct sd.to_warehouse_id as wh, (timezone('Europe/Budapest', sd.at))::date as d
    from fruitsys.stock_docs sd
    join regular r on r.wh = sd.to_warehouse_id
    where sd.type = 'bevetelezes'
  ),
  cal as (
    select r.wh, g::date as d
    from regular r, generate_series(p_from, p_to, interval '1 day') g
  ),
  daym as (
    select c.wh, c.d,
      exists (select 1 from pdays p where p.wh = c.wh and p.d = c.d) as purchased,
      (select max(p.d) from pdays p where p.wh = c.wh and p.d <= c.d) as prev_p,
      coalesce(
        (select sd2.receipts > 0
           from analytics.mv_sales_daily sd2
           join wh_rest wr on wr.wh = c.wh and wr.rest = sd2.restaurant_id
          where sd2.business_date = c.d),
        (select wr.rest is null from wh_rest wr where wr.wh = c.wh)
      ) as open
    from cal c
  ),
  flags as (
    select wh, d, open, purchased, prev_p,
      (open and not purchased and (prev_p is null or (d - prev_p) > (select n from cfg))) as missing
    from daym
  ),
  perwh as (
    select f.wh,
      count(*) filter (where open)    as open_days,
      count(*) filter (where missing) as missing_days,
      (select max(p.d) from pdays p where p.wh = f.wh and p.d <= p_to) as last_doc,
      bool_or(missing and d = p_to
              and not exists (select 1 from pdays p where p.wh = f.wh and p.d > p_to)) as tail_recent
    from flags f
    group by f.wh
  ),
  scored as (
    select pw.*, wr.warehouse_name,
      (pw.tail_recent
       or (pw.open_days > 0 and pw.missing_days::numeric / pw.open_days >= (select p from cfg))) as flagged
    from perwh pw
    join wh_rest wr on wr.wh = pw.wh
  )
  select jsonb_build_object(
    'incomplete', coalesce(bool_or(flagged), false),
    'stale_days', (select n from cfg),
    'missing_share_threshold', (select p from cfg),
    'window_days', (p_to - p_from + 1),
    'stores', coalesce(jsonb_agg(jsonb_build_object(
        'warehouse_id',   wh,
        'warehouse_name', warehouse_name,
        'last_doc',       last_doc,
        'missing_days',   missing_days,
        'open_days',      open_days,
        'reason',         case when tail_recent then 'recent' else 'share' end
      ) order by wh) filter (where flagged), '[]'::jsonb)
  )
  from scored;
$$;
alter function analytics.purchase_completeness(int[], date, date) owner to postgres;
revoke all on function analytics.purchase_completeness(int[], date, date) from public;
-- Internal helper: reached only via the owner-context RPCs below. No anon/authenticated grant.

-- ------------------------------------------------------------------------------------------------
-- 4. Overview — goods-in now uses the same [v_from, v_to] window as sales; add the incompleteness
--    flag. Scope (scope_restaurants / scope_warehouses), role gating and grants are unchanged.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.overview(p_from date default null, p_to date default null, p_net boolean default true)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare
  v_from date; v_to date; v_rest int[]; v_wh int[]; v_res jsonb;
  v_rev numeric; v_prev numeric; v_rc bigint; v_storno bigint; v_guests numeric; v_purch numeric;
  v_prev_from date; v_prev_to date;
  v_dq jsonb; v_complete boolean;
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

  -- Goods-in on the SAME day window as sales (one round over the exact window; each doc counted once).
  select coalesce(round(sum(net)),0) into v_purch
  from analytics.v_purchases_daily
  where business_date between v_from and v_to and warehouse_id = any(v_wh);

  -- Is the goods-in data complete enough to trust the ratio this window?
  v_dq := analytics.purchase_completeness(v_wh, v_from, v_to);
  v_complete := not coalesce((v_dq->>'incomplete')::boolean, false);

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
      -- Neutral "data incomplete" state suppresses the traffic light but keeps the ratio number.
      'food_cost_complete', v_complete,
      'food_cost_dq', v_dq,
      'food_cost_light', case
        when not v_complete then 'incomplete'
        when v_rev<=0 then 'na'
        when v_purch/v_rev*100 >= 38 then 'red'
        when v_purch/v_rev*100 >= 35 then 'amber'
        else 'green' end
    ),
    'stores', v_res
  );
end $$;

-- ------------------------------------------------------------------------------------------------
-- 5. Purchasing — suppliers and trend now cover exactly [v_from, v_to] (Budapest doc date) instead
--    of whole months from date_trunc('month', v_from). The trend is still bucketed by month (a trend
--    chart), so edge months may be partial; the UI labels this. Price alerts are unchanged.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.purchasing(p_from date default null, p_to date default null)
returns jsonb language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
declare v_from date; v_to date; v_wh int[]; v_trend jsonb; v_sup jsonb; v_alerts jsonb;
begin
  v_wh   := analytics.scope_warehouses();
  v_to   := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
  v_from := coalesce(p_from, v_to - 364);

  -- Monthly trend, but built from day-grain rows strictly inside the window (edge months partial).
  select coalesce(jsonb_agg(row_to_json(t) order by t.business_month), '[]'::jsonb) into v_trend from (
    select date_trunc('month', business_date)::date as business_month,
           round(sum(net)) as net, sum(docs) as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to and warehouse_id = any(v_wh)
    group by date_trunc('month', business_date)::date
  ) t;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_sup from (
    select supplier_name, round(sum(net)) as net, sum(docs) as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to and warehouse_id = any(v_wh)
    group by supplier_name order by net desc nulls last limit 15
  ) t;

  -- SKU price-rise alerts: step-up >10% vs last buy, or >20% vs 90-day average. (Unchanged.)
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

-- Grants for overview()/purchasing() are preserved by CREATE OR REPLACE (authenticated=EXECUTE, no anon).
