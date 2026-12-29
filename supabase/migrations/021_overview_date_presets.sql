-- ================================================================================================
-- 021_overview_date_presets.sql
-- Item 53: Support 1d ("Yesterday") / 7d / 14d / 30d / 90d date presets across the analytics
-- dashboards, anchored strictly to the latest synced COMPLETE (closed) business day so an in-flight
-- partial today never causes a fake drop.
--
-- Compatibility with PR #17 (019_food_cost_window.sql):
--   * Idempotently ensures analytics.settings, analytics.v_purchases_daily and
--     analytics.purchase_completeness() exist with the exact same definitions/ownership/grants as
--     019 so this migration works cleanly both standalone (001..017 + 021) and after 018/019/020.
--   * Preserves all 019 food-cost window alignment, data-incomplete flags, and role scoping.
--   * Adds explicit single-day reference state (food_cost_single_day=true, food_cost_complete=false,
--     food_cost_light='incomplete') when the window is 1 day (Yesterday), since a single day may
--     have no goods-in delivery and must not show a misleading green/amber/red light.
--   * Adds optional p_days parameter (default null) to overview, sales_trend, top_items, hourly,
--     and purchasing while preserving positional/named backwards compatibility for all existing
--     calls (old overloads are dropped first to avoid PostgREST PGRST203 overload ambiguity).
--   * Upgrades top_items() to day-level precision for short windows (<= 31 days) so 1d/7d/14d/30d
--     best sellers match the exact selected date window instead of the whole calendar month.
--
-- Ownership & grants:
--   * Every object created/replaced here is owned by `postgres` (never superuser supabase_admin).
--   * Internal tables/views/helpers revoke all privileges from public, anon, authenticated,
--     service_role (stripping any supabase_admin default privileges).
--   * Dashboard RPCs grant EXECUTE only to `authenticated` (never `anon` or `public`), and enforce
--     5-role scoping via analytics.require_read_access() / scope_restaurants() / scope_warehouses().
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST afterwards:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/021_overview_date_presets.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. Idempotent PR #17 (019) prerequisites — safe whether 019 has already run or not.
-- ------------------------------------------------------------------------------------------------
create table if not exists analytics.settings (
  key   text primary key,
  value numeric not null,
  note  text
);
alter table analytics.settings owner to postgres;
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
  regular as (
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
  pdays as (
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
revoke all on function analytics.purchase_completeness(int[], date, date) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Latest synced COMPLETE business day anchor (Europe/Budapest).
--    Strictly excludes today's still-open partial business day and any day with unclosed workdays
--    within the caller's restaurant scope, falling back gracefully if workdays metadata is sparse.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.latest_complete_business_date(p_rest int[] default null)
returns date
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with today_bp as (
    select (timezone('Europe/Budapest', now()))::date as d
  ),
  scoped_rest as (
    select case
      when p_rest is not null and cardinality(p_rest) > 0 then p_rest
      else array(select fruitsys_restaurant_id from sync_ops.map_restaurants where include_in_analytics)
    end as ids
  ),
  sales_days as (
    select distinct sd.business_date as d
    from analytics.mv_sales_daily sd, scoped_rest sr
    where sd.restaurant_id = any(sr.ids)
  ),
  workday_status as (
    select date(timezone('Europe/Budapest', w.opened_at)) as d,
           bool_or(w.closed_at is not null)             as has_closed,
           bool_or(w.closed_at is null)                 as has_open
    from fruitsys.workdays w, scoped_rest sr
    where w.restaurant_id = any(sr.ids)
    group by 1
  )
  select coalesce(
    -- Preferred: latest synced day strictly before Budapest today with all scoped workdays closed.
    (select max(s.d)
       from sales_days s
       join workday_status ws on ws.d = s.d
       cross join today_bp t
      where s.d < t.d and ws.has_closed and not ws.has_open),
    -- Fallback 1: latest synced day < today with at least one closed workday in scope.
    (select max(s.d)
       from sales_days s
       join workday_status ws on ws.d = s.d
       cross join today_bp t
      where s.d < t.d and ws.has_closed),
    -- Fallback 2: latest synced day < today.
    (select max(s.d)
       from sales_days s
       cross join today_bp t
      where s.d < t.d),
    -- Fallback 3: latest synced day (only if the DB holds exclusively today's data).
    (select max(s.d) from sales_days s)
  );
$$;
alter function analytics.latest_complete_business_date(int[]) owner to postgres;
revoke all on function analytics.latest_complete_business_date(int[]) from public, anon, authenticated, service_role;

create or replace function analytics.max_business_date()
returns date
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  select analytics.latest_complete_business_date(null);
$$;
alter function analytics.max_business_date() owner to postgres;
revoke all on function analytics.max_business_date() from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. Shared date-window resolver supporting both explicit [p_from, p_to] and p_days (1/7/14/30/90).
--    When p_to is omitted, anchors to analytics.latest_complete_business_date(p_rest).
--    When p_from is omitted, derives v_to - (p_days - 1) (or p_default_days - 1).
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.resolve_date_window(
  p_from         date,
  p_to           date,
  p_days         int,
  p_default_days int,
  p_rest         int[] default null
)
returns table(v_from date, v_to date)
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  d_to   date;
  d_from date;
begin
  if p_days is not null and p_days < 1 then
    raise exception 'p_days must be >= 1 (got %)', p_days using errcode = '22023';
  end if;

  d_to := coalesce(p_to, analytics.latest_complete_business_date(p_rest));
  if d_to is null then
    return query select p_from, p_to;
    return;
  end if;

  if p_from is not null then
    d_from := p_from;
  elsif p_days is not null then
    d_from := d_to - (p_days - 1);
  else
    d_from := d_to - (greatest(coalesce(p_default_days, 30), 1) - 1);
  end if;

  if d_from > d_to then
    raise exception 'p_from (%) cannot be after p_to (%)', d_from, d_to using errcode = '22023';
  end if;

  return query select d_from, d_to;
end $$;
alter function analytics.resolve_date_window(date, date, int, int, int[]) owner to postgres;
revoke all on function analytics.resolve_date_window(date, date, int, int, int[]) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 4. scope_info() — enforces role gate up front and anchors max_date / latest_complete_date to
--    the latest synced complete business day for the caller's restaurant scope.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.scope_info()
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_wh_ids   int[];
  v_rest_ids int[];
  v_wh       jsonb;
  v_rest     jsonb;
  v_max      date;
  v_min      date;
begin
  perform analytics.require_read_access();
  v_wh_ids   := analytics.scope_warehouses();
  v_rest_ids := analytics.scope_restaurants();

  select coalesce(jsonb_agg(row_to_json(t) order by t.fruitsys_warehouse_id), '[]'::jsonb) into v_wh from (
    select fruitsys_warehouse_id, warehouse_name, include_in_analytics, is_external_pos, is_central_kitchen
    from sync_ops.map_locations
    where analytics.is_admin() or fruitsys_warehouse_id = any(v_wh_ids)
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.fruitsys_restaurant_id), '[]'::jsonb) into v_rest from (
    select fruitsys_restaurant_id, restaurant_name
    from sync_ops.map_restaurants
    where analytics.is_admin() or fruitsys_restaurant_id = any(v_rest_ids)
  ) t;

  v_max := analytics.latest_complete_business_date(v_rest_ids);
  v_min := coalesce(
    (select min(business_date) from analytics.mv_sales_daily where restaurant_id = any(v_rest_ids)),
    (select min(business_date) from analytics.mv_sales_daily)
  );
  if v_min is not null and v_max is not null and v_min > v_max then
    v_min := v_max;
  end if;

  return jsonb_build_object(
    'is_admin',             analytics.is_admin(),
    'max_date',             v_max,
    'latest_complete_date', v_max,
    'min_date',             v_min,
    'warehouses',           v_wh,
    'restaurants',          v_rest
  );
end $$;
alter function analytics.scope_info() owner to postgres;
revoke all on function analytics.scope_info() from public, anon;
grant execute on function analytics.scope_info() to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 5. overview() — supports p_days (1/7/14/30/90) + explicit p_from/p_to, equal-length prior
--    comparison (1d vs prev 1d, 7d vs prev 7d, 14d vs prev 14d, ...), PR #17 day-exact goods-in
--    and data-incomplete flag, and single-day food-cost reference state (no misleading light).
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.overview(date, date, boolean);
create or replace function analytics.overview(
  p_from date    default null,
  p_to   date    default null,
  p_net  boolean default true,
  p_days int     default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from        date;
  v_to          date;
  v_prev_from   date;
  v_prev_to     date;
  v_window_days int;
  v_rest        int[];
  v_wh          int[];
  v_res         jsonb;
  v_rev         numeric;
  v_prev        numeric;
  v_rc          bigint;
  v_storno      bigint;
  v_guests      numeric;
  v_purch       numeric;
  v_dq          jsonb;
  v_single_day  boolean;
  v_complete    boolean;
begin
  v_rest := analytics.scope_restaurants();
  v_wh   := analytics.scope_warehouses();

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 30, v_rest) w;

  v_window_days := case when v_from is not null and v_to is not null then (v_to - v_from) + 1 else 0 end;
  v_prev_to     := case when v_from is not null then v_from - 1 else null end;
  v_prev_from   := case when v_prev_to is not null then v_prev_to - (v_to - v_from) else null end;

  select coalesce(sum(case when p_net then net else gross end), 0),
         coalesce(sum(receipts), 0),
         coalesce(sum(storno_receipts), 0),
         coalesce(sum(guests), 0)
    into v_rev, v_rc, v_storno, v_guests
  from analytics.mv_sales_daily
  where business_date between v_from and v_to and restaurant_id = any(v_rest);

  select coalesce(sum(case when p_net then net else gross end), 0)
    into v_prev
  from analytics.mv_sales_daily
  where business_date between v_prev_from and v_prev_to and restaurant_id = any(v_rest);

  -- Goods-in on the SAME day window as sales (PR #17 day-exact basis).
  select coalesce(round(sum(net)), 0) into v_purch
  from analytics.v_purchases_daily
  where business_date between v_from and v_to and warehouse_id = any(v_wh);

  -- Single-day window (Yesterday) is always reference-only for food cost % (a single day may have
  -- no delivery docs), and suppresses the traffic light alongside PR #17's staleness check.
  v_single_day := (v_window_days = 1);
  v_dq := case
    when v_from is not null and v_to is not null
      then analytics.purchase_completeness(v_wh, v_from, v_to)
    else jsonb_build_object('incomplete', false, 'stale_days', 14, 'missing_share_threshold', 0.25, 'window_days', 0, 'stores', '[]'::jsonb)
  end;
  v_complete := (not coalesce((v_dq->>'incomplete')::boolean, false)) and (not v_single_day);

  -- Per-store breakdown including equal-length previous-period revenue & delta for single-store view.
  select coalesce(jsonb_agg(row_to_json(s)), '[]'::jsonb) into v_res from (
    with curr as (
      select mr.restaurant_name as store, d.restaurant_id,
             round(sum(case when p_net then d.net else d.gross end)) as revenue,
             sum(d.receipts) as receipts,
             sum(d.storno_receipts) as storno,
             round(sum(d.guests)) as guests,
             case when sum(d.receipts) > 0
                  then round(sum(case when p_net then d.net else d.gross end) / sum(d.receipts)) end as avg_check
      from analytics.mv_sales_daily d
      join sync_ops.map_restaurants mr on mr.fruitsys_restaurant_id = d.restaurant_id
      where d.business_date between v_from and v_to and d.restaurant_id = any(v_rest)
      group by mr.restaurant_name, d.restaurant_id
    ),
    prev as (
      select d.restaurant_id,
             round(sum(case when p_net then d.net else d.gross end)) as revenue_prev
      from analytics.mv_sales_daily d
      where d.business_date between v_prev_from and v_prev_to and d.restaurant_id = any(v_rest)
      group by d.restaurant_id
    )
    select c.store, c.restaurant_id, c.revenue, c.receipts, c.storno, c.guests, c.avg_check,
           coalesce(p.revenue_prev, 0) as revenue_prev,
           case when coalesce(p.revenue_prev, 0) > 0
                then round((c.revenue - p.revenue_prev) / p.revenue_prev * 100, 1) end as revenue_delta_pct
    from curr c
    left join prev p on p.restaurant_id = c.restaurant_id
    order by c.revenue desc nulls last
  ) s;

  return jsonb_build_object(
    'from',        v_from,
    'to',          v_to,
    'prev_from',   v_prev_from,
    'prev_to',     v_prev_to,
    'window_days', v_window_days,
    'net',         p_net,
    'kpis', jsonb_build_object(
      'revenue',              round(v_rev),
      'revenue_prev',         round(v_prev),
      'revenue_delta_pct',    case when v_prev > 0 then round((v_rev - v_prev) / v_prev * 100, 1) end,
      'receipts',             v_rc,
      'avg_check',            case when v_rc > 0 then round(v_rev / v_rc) end,
      'guests',               round(v_guests),
      'storno_rate',          case when (v_rc + v_storno) > 0 then round(v_storno::numeric / (v_rc + v_storno) * 100, 2) end,
      'purchases',            round(v_purch),
      'food_cost_pct',        case when v_rev > 0 then round(v_purch / v_rev * 100, 1) end,
      'food_cost_complete',   v_complete,
      'food_cost_single_day', v_single_day,
      'food_cost_dq',         v_dq,
      'food_cost_light', case
        when not v_complete then 'incomplete'
        when v_rev <= 0 then 'na'
        when v_purch / v_rev * 100 >= 38 then 'red'
        when v_purch / v_rev * 100 >= 35 then 'amber'
        else 'green' end
    ),
    'stores', v_res
  );
end $$;
alter function analytics.overview(date, date, boolean, int) owner to postgres;
revoke all on function analytics.overview(date, date, boolean, int) from public, anon;
grant execute on function analytics.overview(date, date, boolean, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 6. sales_trend() — supports p_days (1/7/14/30/90) + complete-day default anchor.
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.sales_trend(date, date, text, boolean);
create or replace function analytics.sales_trend(
  p_from   date    default null,
  p_to     date    default null,
  p_bucket text    default 'day',
  p_net    boolean default true,
  p_days   int     default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from date;
  v_to   date;
  v_rest int[];
  v_res  jsonb;
begin
  v_rest := analytics.scope_restaurants();
  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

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
alter function analytics.sales_trend(date, date, text, boolean, int) owner to postgres;
revoke all on function analytics.sales_trend(date, date, text, boolean, int) from public, anon;
grant execute on function analytics.sales_trend(date, date, text, boolean, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 7. top_items() — supports p_days (1/7/14/30/90). Uses exact day-grain query over workdays +
--    receipts + receipt_lines for short windows (<= 31 days) so 1d/7d/14d/30d never leak full-month
--    totals from mv_sales_items; long windows keep using the monthly materialized view.
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.top_items(date, date, int);
create or replace function analytics.top_items(
  p_from  date default null,
  p_to    date default null,
  p_limit int  default 20,
  p_days  int  default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from date;
  v_to   date;
  v_rest int[];
  v_res  jsonb;
begin
  v_rest := analytics.scope_restaurants();
  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

  if v_from is not null and v_to is not null and (v_to - v_from) <= 31 then
    select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_res from (
      select rl.item,
             round(sum(rl.qty), 1)     as qty,
             round(sum(rl.line_total)) as gross,
             count(*)                  as lines
      from fruitsys.workdays w
      join fruitsys.receipts r
        on r.workday_id = w.id and r.restaurant_id = w.restaurant_id
      join fruitsys.receipt_lines rl
        on rl.receipt_id = r.id and rl.restaurant_id = r.restaurant_id
      where w.restaurant_id = any(v_rest)
        and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
        and not r.is_storno
        and not rl.is_sub
        and rl.item is not null
      group by rl.item
      order by gross desc nulls last
      limit greatest(p_limit, 1)
    ) t;
  else
    select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_res from (
      select item, round(sum(qty), 1) as qty, round(sum(gross)) as gross, sum(lines) as lines
      from analytics.mv_sales_items
      where business_month between date_trunc('month', v_from) and v_to
        and restaurant_id = any(v_rest)
      group by item
      order by gross desc nulls last
      limit greatest(p_limit, 1)
    ) t;
  end if;

  return jsonb_build_object('from', v_from, 'to', v_to, 'items', v_res);
end $$;
alter function analytics.top_items(date, date, int, int) owner to postgres;
revoke all on function analytics.top_items(date, date, int, int) from public, anon;
grant execute on function analytics.top_items(date, date, int, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 8. hourly() — supports p_days (1/7/14/30/90) + complete-day default anchor.
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.hourly(date, date);
create or replace function analytics.hourly(
  p_from date default null,
  p_to   date default null,
  p_days int  default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from date;
  v_to   date;
  v_rest int[];
  v_res  jsonb;
begin
  v_rest := analytics.scope_restaurants();
  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

  select coalesce(jsonb_agg(row_to_json(t) order by t.hour), '[]'::jsonb) into v_res from (
    select hour, sum(receipts) as receipts, round(sum(gross)) as gross
    from analytics.mv_sales_hourly
    where business_date between v_from and v_to and restaurant_id = any(v_rest)
    group by hour
  ) t;

  return jsonb_build_object('from', v_from, 'to', v_to, 'hours', v_res);
end $$;
alter function analytics.hourly(date, date, int) owner to postgres;
revoke all on function analytics.hourly(date, date, int) from public, anon;
grant execute on function analytics.hourly(date, date, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 9. purchasing() — supports p_days (1/7/14/30/90) + PR #17 day-exact v_purchases_daily.
-- ------------------------------------------------------------------------------------------------
drop function if exists analytics.purchasing(date, date);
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
  v_from   date;
  v_to     date;
  v_wh     int[];
  v_rest   int[];
  v_trend  jsonb;
  v_sup    jsonb;
  v_alerts jsonb;
begin
  v_wh   := analytics.scope_warehouses();
  v_rest := analytics.scope_restaurants();
  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 365, v_rest) w;

  select coalesce(jsonb_agg(row_to_json(t) order by t.business_month), '[]'::jsonb) into v_trend from (
    select date_trunc('month', business_date)::date as business_month,
           round(sum(net)) as net,
           sum(docs)       as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to and warehouse_id = any(v_wh)
    group by date_trunc('month', business_date)::date
  ) t;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_sup from (
    select supplier_name, round(sum(net)) as net, sum(docs) as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to and warehouse_id = any(v_wh)
    group by supplier_name
    order by net desc nulls last
    limit 15
  ) t;

  -- SKU price-rise alerts: step-up >10% vs last buy, or >20% vs 90-day average. (Unchanged.)
  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_alerts from (
    select ingredient_name, unit_name, last_price, prev_price, pct_change, avg90, pct_vs_avg90, last_at,
      case when coalesce(pct_vs_avg90, 0) >= 20 or coalesce(pct_change, 0) >= 20 then 'P1' else 'P2' end as severity
    from analytics.mv_ingredient_prices
    where (coalesce(pct_change, 0) >= 10 or coalesce(pct_vs_avg90, 0) >= 20)
      and (analytics.is_admin() or warehouse_id = any(v_wh))
    order by greatest(coalesce(pct_change, 0), coalesce(pct_vs_avg90, 0)) desc
    limit 50
  ) t;

  return jsonb_build_object('from', v_from, 'to', v_to, 'trend', v_trend, 'suppliers', v_sup, 'alerts', v_alerts);
end $$;
alter function analytics.purchasing(date, date, int) owner to postgres;
revoke all on function analytics.purchasing(date, date, int) from public, anon;
grant execute on function analytics.purchasing(date, date, int) to authenticated;
