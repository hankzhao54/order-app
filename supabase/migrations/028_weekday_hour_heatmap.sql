-- ================================================================================================
-- 028_weekday_hour_heatmap.sql
-- Weekday x Hour Heatmap & Peak Diagnosis for the Business Overview -> Sales dashboard.
--
-- Data facts verified read-only against live VPS fruitsys.receipts (241,723 rows, 2023-09..2026-12):
--   * Negative totals: 100% of negative-total receipts are voided storno offsetting legs
--     (is_storno = true; all-time 2,332 negative + 2,332 positive + 26 zero, net sum = 0 Ft;
--     0 negative receipts with is_storno = false). Excluding `is_storno = true` cleanly drops
--     both legs without double-deduction and matches analytics.mv_sales_daily.
--   * closed_at < opened_at: 102 rows in 90d (-00:34:46 .. -00:00:08), all pre-scheduled
--     Wolt/Foodora delivery orders where opened_at (kezdoido) is the scheduled pickup/service slot
--     and closed_at is when the POS printed/settled the ticket minutes earlier.
--   * opened_at date != business_date (incl. multi-day spans up to 35 days): 105 rows in 90d
--     (~0.33% of gross revenue), monthly house/staff tabs (area = 'Haz', e.g. Repi / Személyzeti)
--     opened earlier and settled at month-end, plus rare after-midnight service (00:00-02:59).
--   * Window attribution reuses the Overview business day (workdays.opened_at in Europe/Budapest)
--     so heatmap grand totals reconcile with Overview; cell weekday/hour and meal period use
--     timezone('Europe/Budapest', receipts.opened_at) (DST-aware).
--   * Revenue Nettó / Bruttó formula mirrors analytics.mv_sales_daily exactly (Bruttó = total,
--     which includes service_fee and excludes tip; Nettó = exact VAT-bracket sum from extra,
--     falling back to total / 1.27).
--   * Operating-day averages divide each store's totals by that store's actual operating days
--     (receipts > 0) for that weekday (never counting closed days and never dividing a multi-store
--     group total by store count), then sum across scoped stores.
--   * Meal periods (Budapest opened_at):
--       lunch     = 11:00 - 15:00  [660, 900)
--       afternoon = 15:00 - 17:30  [900, 1050)
--       dinner    = 17:30 - 24:00  [1050, 1440)
--       other     = 00:00 - 11:00  [0, 660)  (before 11:00 / after-midnight)
--     Largest-remainder integer rounding guarantees lunch + afternoon + dinner + other = totals.
--
-- Ownership & grants:
--   * All objects created/replaced here are owned by `postgres` (never superuser supabase_admin).
--   * Materialized view revokes all from public/anon/authenticated/service_role; grants SELECT to
--     fruitsys_sync; added to analytics.refresh_all() (executable by fruitsys_sync).
--   * Public RPC analytics.weekday_hour_heatmap() grants EXECUTE to `authenticated` ONLY and
--     enforces role & store scope via analytics.scope_restaurants() (rejecting unauthorized roles
--     and cross-store p_restaurant_id requests with SQLSTATE 42501).
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST afterwards:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/028_weekday_hour_heatmap.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Materialized view: analytics.mv_sales_slot_daily
--    Pre-aggregates non-storno receipts by (business_date, restaurant_id, opened_dow, opened_hour,
--    meal_period) so 90d and All-time heatmap queries run in milliseconds without scanning raw
--    receipts at request time.
-- ------------------------------------------------------------------------------------------------
drop materialized view if exists analytics.mv_sales_slot_daily cascade;

create materialized view analytics.mv_sales_slot_daily as
with base as (
  select
    rc.restaurant_id,
    date(timezone('Europe/Budapest', w.opened_at)) as business_date,
    timezone('Europe/Budapest', rc.opened_at)      as opened_bp,
    rc.total,
    rc.guests,
    coalesce((
      select sum(
        e.value::numeric / (
          1 + (
            case
              when pg_input_is_valid(split_part(e.key, '_', 3), 'numeric')
                then split_part(e.key, '_', 3)
              else substring(e.key from '_(\d+)$')
            end
          )::numeric / 100.0
        )
      )
      from jsonb_each_text(rc.extra) e
      where e.key like 'afa%'
        and pg_input_is_valid(e.value, 'numeric')
        and (
          pg_input_is_valid(split_part(e.key, '_', 3), 'numeric')
          or substring(e.key from '_(\d+)$') is not null
        )
    ), 0) as net_calc
  from fruitsys.receipts rc
  join fruitsys.workdays w
    on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
  where not rc.is_storno
),
calc as (
  select
    restaurant_id,
    business_date,
    extract(isodow from opened_bp)::smallint as opened_dow,
    extract(hour from opened_bp)::smallint   as opened_hour,
    (extract(hour from opened_bp)::int * 60 + extract(minute from opened_bp)::int) as opened_mod,
    total as gross_val,
    case when net_calc > 0 then net_calc else total / 1.27 end as net_val,
    guests,
    (guests is not null and guests > 0) as has_guests,
    (date(opened_bp) <> business_date)  as is_cross_day
  from base
)
select
  business_date,
  restaurant_id,
  opened_dow,
  opened_hour,
  case
    when opened_mod < 660  then 'other'
    when opened_mod < 900  then 'lunch'
    when opened_mod < 1050 then 'afternoon'
    else 'dinner'
  end                                                         as meal_period,
  count(*)::int                                               as receipts,
  coalesce(sum(gross_val), 0)                                 as gross,
  coalesce(sum(net_val), 0)                                   as net,
  coalesce(sum(guests) filter (where has_guests), 0)          as guests,
  count(*) filter (where has_guests)::int                     as receipts_with_guests,
  coalesce(sum(gross_val) filter (where has_guests), 0)       as gross_with_guests,
  coalesce(sum(net_val) filter (where has_guests), 0)         as net_with_guests,
  count(*) filter (where not has_guests)::int                 as missing_guest_receipts,
  count(*) filter (where is_cross_day)::int                   as cross_day_receipts,
  coalesce(sum(gross_val) filter (where is_cross_day), 0)     as cross_day_gross,
  coalesce(sum(net_val) filter (where is_cross_day), 0)       as cross_day_net
from calc
group by 1, 2, 3, 4, 5;

create index if not exists mv_sales_slot_daily_bd_rest_idx
  on analytics.mv_sales_slot_daily (business_date, restaurant_id);

alter materialized view analytics.mv_sales_slot_daily owner to postgres;
revoke all on analytics.mv_sales_slot_daily from public, anon, authenticated, service_role;
grant select on analytics.mv_sales_slot_daily to fruitsys_sync;

-- ------------------------------------------------------------------------------------------------
-- 2. Register mv_sales_slot_daily in analytics.refresh_all() (daily 04:30 fruitsys_sync refresh)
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
  refresh materialized view analytics.mv_sales_slot_daily;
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

-- ------------------------------------------------------------------------------------------------
-- 3. Public RPC: analytics.weekday_hour_heatmap()
--    Enforces backend role & store scoping via analytics.scope_restaurants().
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.weekday_hour_heatmap(
  p_from          date    default null,
  p_to            date    default null,
  p_net           boolean default true,
  p_days          int     default null,
  p_restaurant_id int     default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_allowed        int[];
  v_rest           int[];
  v_rest_name      text;
  v_from           date;
  v_to             date;
  v_latest         date;
  v_cal_days       int;
  v_total_rc       bigint;
  v_total_rev      numeric;
  v_total_net      numeric;
  v_total_gross    numeric;
  v_total_guests   numeric;
  v_total_rc_wg    bigint;
  v_total_rev_wg   numeric;
  v_total_miss_g   bigint;
  v_total_open_d   int;
  v_cross_rc       bigint;
  v_cross_rev      numeric;
  v_hour_thresh    int;
  v_start_hour     int;
  v_end_hour       int;
  v_folded_hours   int[];
  v_folded_rc      bigint;
  v_folded_rev     numeric;
  v_hours_json     jsonb;
  v_cells_json     jsonb;
  v_other_json     jsonb;
  v_weekdays_json  jsonb;
  v_workday_avg    jsonb;
  v_weekend_avg    jsonb;
  v_periods_json   jsonb;
  v_min_dow_days   int;
  v_has_low_sample boolean;
  v_has_empty_dow  boolean;
begin
  -- Role & store scope gate (raises 42501 for disallowed roles / unauthenticated callers).
  v_allowed := analytics.scope_restaurants();

  if p_restaurant_id is not null then
    if not (p_restaurant_id = any(v_allowed)) then
      raise exception 'restaurant % is outside caller scope', p_restaurant_id
        using errcode = '42501';
    end if;
    v_rest := array[p_restaurant_id];
  else
    v_rest := v_allowed;
  end if;

  if cardinality(v_rest) = 1 then
    select mr.restaurant_name into v_rest_name
    from sync_ops.map_restaurants mr
    where mr.fruitsys_restaurant_id = v_rest[1];
  else
    v_rest_name := null;
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

  v_latest   := analytics.latest_complete_business_date(v_rest);
  v_cal_days := case when v_from is not null and v_to is not null then (v_to - v_from) + 1 else 0 end;

  -- Grand totals for the selected window and store scope
  select
    coalesce(sum(s.receipts), 0),
    coalesce(sum(case when p_net then s.net else s.gross end), 0),
    coalesce(sum(s.net), 0),
    coalesce(sum(s.gross), 0),
    coalesce(sum(s.guests), 0),
    coalesce(sum(s.receipts_with_guests), 0),
    coalesce(sum(case when p_net then s.net_with_guests else s.gross_with_guests end), 0),
    coalesce(sum(s.missing_guest_receipts), 0),
    count(distinct s.business_date)::int,
    coalesce(sum(s.cross_day_receipts), 0),
    coalesce(sum(case when p_net then s.cross_day_net else s.cross_day_gross end), 0)
  into
    v_total_rc, v_total_rev, v_total_net, v_total_gross, v_total_guests,
    v_total_rc_wg, v_total_rev_wg, v_total_miss_g, v_total_open_d,
    v_cross_rc, v_cross_rev
  from analytics.mv_sales_slot_daily s
  where s.business_date between v_from and v_to
    and s.restaurant_id = any(v_rest);

  -- Dynamic operating hours: trim sparse outlier edge hours (< max(2, 0.2% of receipts)) so stray
  -- tickets never stretch the grid, while folding them into `other_cells` so zero revenue is lost.
  v_hour_thresh := case
    when v_total_rc >= 100 then greatest(2, ceil(v_total_rc * 0.002)::int)
    else 1
  end;

  with hr_tot as (
    select s.opened_hour::int as hr, sum(s.receipts) as rc
    from analytics.mv_sales_slot_daily s
    where s.business_date between v_from and v_to
      and s.restaurant_id = any(v_rest)
    group by s.opened_hour
  )
  select
    coalesce(min(hr) filter (where rc >= v_hour_thresh), min(hr)),
    coalesce(max(hr) filter (where rc >= v_hour_thresh), max(hr))
  into v_start_hour, v_end_hour
  from hr_tot;

  if v_start_hour is not null and v_end_hour is not null then
    select coalesce(jsonb_agg(h order by h), '[]'::jsonb) into v_hours_json
    from generate_series(v_start_hour, v_end_hour) as h;

    select
      coalesce(array_agg(distinct s.opened_hour::int order by s.opened_hour::int), array[]::int[]),
      coalesce(sum(s.receipts), 0),
      coalesce(sum(case when p_net then s.net else s.gross end), 0)
    into v_folded_hours, v_folded_rc, v_folded_rev
    from analytics.mv_sales_slot_daily s
    where s.business_date between v_from and v_to
      and s.restaurant_id = any(v_rest)
      and (s.opened_hour < v_start_hour or s.opened_hour > v_end_hour);
  else
    v_hours_json   := '[]'::jsonb;
    v_folded_hours := array[]::int[];
    v_folded_rc    := 0;
    v_folded_rev   := 0;
  end if;

  -- Heatmap cells for core hours (dow 1..7 x hour v_start_hour..v_end_hour)
  if v_start_hour is not null and v_end_hour is not null then
    with scoped as (
      select
        s.business_date,
        s.restaurant_id,
        s.opened_dow::int as dow,
        s.opened_hour::int as hr,
        s.receipts,
        case when p_net then s.net else s.gross end as rev,
        s.guests,
        s.receipts_with_guests as rc_wg,
        case when p_net then s.net_with_guests else s.gross_with_guests end as rev_wg,
        s.missing_guest_receipts as miss_g
      from analytics.mv_sales_slot_daily s
      where s.business_date between v_from and v_to
        and s.restaurant_id = any(v_rest)
    ),
    store_dow_days as (
      select restaurant_id,
             extract(isodow from business_date)::int as dow,
             count(distinct business_date)::int as open_days
      from scoped
      group by 1, 2
    ),
    grp_dow_days as (
      select extract(isodow from business_date)::int as dow,
             count(distinct business_date)::int as open_days
      from scoped
      group by 1
    ),
    dow_any_rc as (
      select dow, sum(receipts) as rc
      from scoped
      group by 1
    ),
    store_cell as (
      select
        sc.restaurant_id,
        sc.dow,
        sc.hr,
        sum(sc.rev) as rev,
        sum(sc.receipts) as rc,
        sum(sc.guests) as guests,
        sum(sc.rev_wg) as rev_wg,
        sum(sc.miss_g) as miss_g,
        greatest(coalesce(sd.open_days, 0), 1) as eff_days
      from scoped sc
      left join store_dow_days sd
        on sd.restaurant_id = sc.restaurant_id and sd.dow = sc.dow
      where sc.hr between v_start_hour and v_end_hour
      group by sc.restaurant_id, sc.dow, sc.hr, sd.open_days
    ),
    agg_cell as (
      select
        dow,
        hr,
        sum(rev) as rev_total,
        sum(rev / eff_days) as rev_avg,
        sum(rc)::bigint as rc_total,
        sum(rc::numeric / eff_days) as rc_avg,
        sum(guests) as guests_total,
        sum(guests / eff_days) as guests_avg,
        sum(rev_wg) as rev_wg,
        sum(miss_g)::bigint as miss_g
      from store_cell
      group by dow, hr
    ),
    grid as (
      select d as dow, h as hr
      from generate_series(1, 7) d
      cross join generate_series(v_start_hour, v_end_hour) h
    )
    select coalesce(jsonb_agg(jsonb_build_object(
      'dow',                    g.dow,
      'hour',                   g.hr,
      'open_days',              coalesce(gd.open_days, 0),
      'has_data',               (coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0),
      'revenue_total',          case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ac.rev_total, 0)) else null end,
      'revenue_avg',            case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ac.rev_avg, 0)) else null end,
      'receipts_total',         case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then coalesce(ac.rc_total, 0) else null end,
      'receipts_avg',           case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ac.rc_avg, 0), 1) else null end,
      'guests_total',           case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ac.guests_total, 0)) else null end,
      'guests_avg',             case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ac.guests_avg, 0), 1) else null end,
      'avg_check',              case when coalesce(ac.rc_total, 0) > 0
                                     then round(ac.rev_total / ac.rc_total) else null end,
      'rev_per_guest',          case when coalesce(ac.guests_total, 0) > 0
                                     then round(ac.rev_wg / ac.guests_total) else null end,
      'missing_guest_receipts', coalesce(ac.miss_g, 0)
    ) order by g.dow, g.hr), '[]'::jsonb)
    into v_cells_json
    from grid g
    left join grp_dow_days gd on gd.dow = g.dow
    left join dow_any_rc dr   on dr.dow = g.dow
    left join agg_cell ac     on ac.dow = g.dow and ac.hr = g.hr;
  else
    v_cells_json := '[]'::jsonb;
  end if;

  -- Folded off-hours column (populated only when sparse hours exist outside [v_start_hour, v_end_hour])
  if cardinality(v_folded_hours) > 0 then
    with scoped as (
      select
        s.business_date,
        s.restaurant_id,
        s.opened_dow::int as dow,
        s.opened_hour::int as hr,
        s.receipts,
        case when p_net then s.net else s.gross end as rev,
        s.guests,
        case when p_net then s.net_with_guests else s.gross_with_guests end as rev_wg,
        s.missing_guest_receipts as miss_g
      from analytics.mv_sales_slot_daily s
      where s.business_date between v_from and v_to
        and s.restaurant_id = any(v_rest)
    ),
    store_dow_days as (
      select restaurant_id,
             extract(isodow from business_date)::int as dow,
             count(distinct business_date)::int as open_days
      from scoped
      group by 1, 2
    ),
    grp_dow_days as (
      select extract(isodow from business_date)::int as dow,
             count(distinct business_date)::int as open_days
      from scoped
      group by 1
    ),
    dow_any_rc as (
      select dow, sum(receipts) as rc
      from scoped
      group by 1
    ),
    store_other as (
      select
        sc.restaurant_id,
        sc.dow,
        sum(sc.rev) as rev,
        sum(sc.receipts) as rc,
        sum(sc.guests) as guests,
        sum(sc.rev_wg) as rev_wg,
        sum(sc.miss_g) as miss_g,
        greatest(coalesce(sd.open_days, 0), 1) as eff_days
      from scoped sc
      left join store_dow_days sd
        on sd.restaurant_id = sc.restaurant_id and sd.dow = sc.dow
      where sc.hr < v_start_hour or sc.hr > v_end_hour
      group by sc.restaurant_id, sc.dow, sd.open_days
    ),
    agg_other as (
      select
        dow,
        sum(rev) as rev_total,
        sum(rev / eff_days) as rev_avg,
        sum(rc)::bigint as rc_total,
        sum(rc::numeric / eff_days) as rc_avg,
        sum(guests) as guests_total,
        sum(guests / eff_days) as guests_avg,
        sum(rev_wg) as rev_wg,
        sum(miss_g)::bigint as miss_g
      from store_other
      group by dow
    )
    select coalesce(jsonb_agg(jsonb_build_object(
      'dow',                    d,
      'open_days',              coalesce(gd.open_days, 0),
      'has_data',               (coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0),
      'revenue_total',          case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ao.rev_total, 0)) else null end,
      'revenue_avg',            case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ao.rev_avg, 0)) else null end,
      'receipts_total',         case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then coalesce(ao.rc_total, 0) else null end,
      'receipts_avg',           case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ao.rc_avg, 0), 1) else null end,
      'guests_total',           case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ao.guests_total, 0)) else null end,
      'guests_avg',             case when coalesce(gd.open_days, 0) > 0 or coalesce(dr.rc, 0) > 0
                                     then round(coalesce(ao.guests_avg, 0), 1) else null end,
      'avg_check',              case when coalesce(ao.rc_total, 0) > 0
                                     then round(ao.rev_total / ao.rc_total) else null end,
      'rev_per_guest',          case when coalesce(ao.guests_total, 0) > 0
                                     then round(ao.rev_wg / ao.guests_total) else null end,
      'missing_guest_receipts', coalesce(ao.miss_g, 0)
    ) order by d), '[]'::jsonb)
    into v_other_json
    from generate_series(1, 7) d
    left join grp_dow_days gd on gd.dow = d
    left join dow_any_rc dr   on dr.dow = d
    left join agg_other ao    on ao.dow = d;
  else
    v_other_json := '[]'::jsonb;
  end if;

  -- Weekday comparison (Mon=1 .. Sun=7) + Workday (Mon-Fri) & Weekend (Sat-Sun) averages
  with scoped as (
    select
      s.business_date,
      s.restaurant_id,
      s.opened_dow::int as dow,
      s.receipts,
      case when p_net then s.net else s.gross end as rev,
      s.guests,
      case when p_net then s.net_with_guests else s.gross_with_guests end as rev_wg,
      s.missing_guest_receipts as miss_g
    from analytics.mv_sales_slot_daily s
    where s.business_date between v_from and v_to
      and s.restaurant_id = any(v_rest)
  ),
  store_dow_days as (
    select restaurant_id,
           extract(isodow from business_date)::int as dow,
           count(distinct business_date)::int as open_days
    from scoped
    group by 1, 2
  ),
  grp_dow_days as (
    select extract(isodow from business_date)::int as dow,
           count(distinct business_date)::int as open_days
    from scoped
    group by 1
  ),
  store_dow_totals as (
    select
      sc.restaurant_id,
      sc.dow,
      sum(sc.rev) as rev,
      sum(sc.receipts) as rc,
      sum(sc.guests) as guests,
      sum(sc.rev_wg) as rev_wg,
      sum(sc.miss_g) as miss_g,
      greatest(coalesce(sd.open_days, 0), 1) as eff_days
    from scoped sc
    left join store_dow_days sd
      on sd.restaurant_id = sc.restaurant_id and sd.dow = sc.dow
    group by sc.restaurant_id, sc.dow, sd.open_days
  ),
  agg_dow as (
    select
      dow,
      sum(rev) as rev_total,
      sum(rev / eff_days) as rev_avg,
      sum(rc)::bigint as rc_total,
      sum(rc::numeric / eff_days) as rc_avg,
      sum(guests) as guests_total,
      sum(guests / eff_days) as guests_avg,
      sum(rev_wg) as rev_wg,
      sum(miss_g)::bigint as miss_g
    from store_dow_totals
    group by dow
  ),
  wd_rows as (
    select
      d as dow,
      coalesce(gd.open_days, 0) as open_days,
      (coalesce(gd.open_days, 0) > 0 or coalesce(ad.rc_total, 0) > 0) as has_data,
      (coalesce(gd.open_days, 0) > 0 and coalesce(gd.open_days, 0) < 2)
        or (coalesce(gd.open_days, 0) = 0 and coalesce(ad.rc_total, 0) > 0) as low_sample,
      ad.rev_total, ad.rev_avg, ad.rc_total, ad.rc_avg,
      ad.guests_total, ad.guests_avg, ad.rev_wg, ad.miss_g
    from generate_series(1, 7) d
    left join grp_dow_days gd on gd.dow = d
    left join agg_dow ad      on ad.dow = d
  ),
  -- Workday (Mon-Fri) and Weekend (Sat-Sun) per-store operating-day averages
  store_grp_days as (
    select
      restaurant_id,
      count(distinct business_date) filter (where extract(isodow from business_date) between 1 and 5)::int as wd_days,
      count(distinct business_date) filter (where extract(isodow from business_date) between 6 and 7)::int as we_days
    from scoped
    group by restaurant_id
  ),
  store_grp_totals as (
    select
      sc.restaurant_id,
      sum(sc.rev) filter (where sc.dow between 1 and 5) as wd_rev,
      sum(sc.receipts) filter (where sc.dow between 1 and 5) as wd_rc,
      sum(sc.guests) filter (where sc.dow between 1 and 5) as wd_guests,
      sum(sc.rev) filter (where sc.dow between 6 and 7) as we_rev,
      sum(sc.receipts) filter (where sc.dow between 6 and 7) as we_rc,
      sum(sc.guests) filter (where sc.dow between 6 and 7) as we_guests,
      coalesce(sgd.wd_days, 0) as wd_days,
      coalesce(sgd.we_days, 0) as we_days
    from scoped sc
    left join store_grp_days sgd on sgd.restaurant_id = sc.restaurant_id
    group by sc.restaurant_id, sgd.wd_days, sgd.we_days
  ),
  grp_open_counts as (
    select
      count(distinct business_date) filter (where extract(isodow from business_date) between 1 and 5)::int as wd_open,
      count(distinct business_date) filter (where extract(isodow from business_date) between 6 and 7)::int as we_open
    from scoped
  )
  select
    coalesce(jsonb_agg(jsonb_build_object(
      'dow',                    r.dow,
      'open_days',              r.open_days,
      'has_data',               r.has_data,
      'low_sample',             r.low_sample,
      'revenue_total',          case when r.has_data then round(coalesce(r.rev_total, 0)) else null end,
      'revenue_avg',            case when r.has_data then round(coalesce(r.rev_avg, 0)) else null end,
      'receipts_total',         case when r.has_data then coalesce(r.rc_total, 0) else null end,
      'receipts_avg',           case when r.has_data then round(coalesce(r.rc_avg, 0), 1) else null end,
      'guests_total',           case when r.has_data then round(coalesce(r.guests_total, 0)) else null end,
      'guests_avg',             case when r.has_data then round(coalesce(r.guests_avg, 0), 1) else null end,
      'avg_check',              case when coalesce(r.rc_total, 0) > 0 then round(r.rev_total / r.rc_total) else null end,
      'rev_per_guest',          case when coalesce(r.guests_total, 0) > 0 then round(r.rev_wg / r.guests_total) else null end,
      'missing_guest_receipts', coalesce(r.miss_g, 0)
    ) order by r.dow), '[]'::jsonb),
    coalesce(min(r.open_days) filter (where r.has_data), 0),
    coalesce(bool_or(r.low_sample), false),
    coalesce(bool_or(not r.has_data), false),
    (
      select jsonb_build_object(
        'open_days',    coalesce(goc.wd_open, 0),
        'revenue_avg',  case when coalesce(goc.wd_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.wd_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.wd_rev, 0) / greatest(t.wd_days, 1)) from store_grp_totals t where t.wd_days > 0 or coalesce(t.wd_rc, 0) > 0), 0))
                             else null end,
        'receipts_avg', case when coalesce(goc.wd_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.wd_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.wd_rc, 0)::numeric / greatest(t.wd_days, 1)) from store_grp_totals t where t.wd_days > 0 or coalesce(t.wd_rc, 0) > 0), 0), 1)
                             else null end,
        'guests_avg',   case when coalesce(goc.wd_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.wd_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.wd_guests, 0) / greatest(t.wd_days, 1)) from store_grp_totals t where t.wd_days > 0 or coalesce(t.wd_rc, 0) > 0), 0), 1)
                             else null end
      ) from grp_open_counts goc
    ),
    (
      select jsonb_build_object(
        'open_days',    coalesce(goc.we_open, 0),
        'revenue_avg',  case when coalesce(goc.we_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.we_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.we_rev, 0) / greatest(t.we_days, 1)) from store_grp_totals t where t.we_days > 0 or coalesce(t.we_rc, 0) > 0), 0))
                             else null end,
        'receipts_avg', case when coalesce(goc.we_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.we_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.we_rc, 0)::numeric / greatest(t.we_days, 1)) from store_grp_totals t where t.we_days > 0 or coalesce(t.we_rc, 0) > 0), 0), 1)
                             else null end,
        'guests_avg',   case when coalesce(goc.we_open, 0) > 0 or exists (select 1 from store_grp_totals t where coalesce(t.we_rc, 0) > 0)
                             then round(coalesce((select sum(coalesce(t.we_guests, 0) / greatest(t.we_days, 1)) from store_grp_totals t where t.we_days > 0 or coalesce(t.we_rc, 0) > 0), 0), 1)
                             else null end
      ) from grp_open_counts goc
    )
  into v_weekdays_json, v_min_dow_days, v_has_low_sample, v_has_empty_dow, v_workday_avg, v_weekend_avg
  from wd_rows r;

  -- Meal periods (lunch 11:00-15:00, afternoon 15:00-17:30, dinner 17:30-24:00, other <11:00)
  -- Largest-remainder integer rounding guarantees sum(meal_periods) == totals exactly.
  with periods(ord, period) as (
    values (1, 'lunch'), (2, 'afternoon'), (3, 'dinner'), (4, 'other')
  ),
  raw_p as (
    select
      p.ord,
      p.period,
      coalesce(sum(case when p_net then s.net else s.gross end), 0) as rev_exact,
      coalesce(sum(s.receipts), 0)::bigint as rc,
      coalesce(sum(s.guests), 0) as guests_exact,
      coalesce(sum(case when p_net then s.net_with_guests else s.gross_with_guests end), 0) as rev_wg,
      coalesce(sum(s.missing_guest_receipts), 0)::bigint as miss_g
    from periods p
    left join analytics.mv_sales_slot_daily s
      on s.meal_period = p.period
     and s.business_date between v_from and v_to
     and s.restaurant_id = any(v_rest)
    group by p.ord, p.period
  ),
  rev_lr as (
    select
      r.*,
      floor(r.rev_exact)::bigint as rev_fl,
      (r.rev_exact - floor(r.rev_exact)) as rev_frac,
      row_number() over (order by (r.rev_exact - floor(r.rev_exact)) desc, r.rev_exact desc, r.ord asc) as rev_rn,
      (round(v_total_rev)::bigint - sum(floor(r.rev_exact)::bigint) over ()) as rev_rem,
      floor(r.guests_exact)::bigint as g_fl,
      row_number() over (order by (r.guests_exact - floor(r.guests_exact)) desc, r.guests_exact desc, r.ord asc) as g_rn,
      (round(v_total_guests)::bigint - sum(floor(r.guests_exact)::bigint) over ()) as g_rem
    from raw_p r
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'period',                 r.period,
    'revenue',                r.rev_fl + case when r.rev_rn <= r.rev_rem then 1 else 0 end,
    'revenue_share_pct',      case when v_total_rev > 0 then round(r.rev_exact / v_total_rev * 100, 1) else 0 end,
    'receipts',               r.rc,
    'receipts_share_pct',     case when v_total_rc > 0 then round(r.rc::numeric / v_total_rc * 100, 1) else 0 end,
    'guests',                 r.g_fl + case when r.g_rn <= r.g_rem then 1 else 0 end,
    'guests_share_pct',       case when v_total_guests > 0 then round(r.guests_exact / v_total_guests * 100, 1) else 0 end,
    'avg_check',              case when r.rc > 0 then round(r.rev_exact / r.rc) else null end,
    'rev_per_guest',          case when r.guests_exact > 0 then round(r.rev_wg / r.guests_exact) else null end,
    'missing_guest_receipts', r.miss_g
  ) order by r.ord), '[]'::jsonb)
  into v_periods_json
  from rev_lr r;

  return jsonb_build_object(
    'from',                 v_from,
    'to',                   v_to,
    'net',                  p_net,
    'latest_complete_date', v_latest,
    'hours',                v_hours_json,
    'cells',                v_cells_json,
    'other_cells',          v_other_json,
    'weekdays',             v_weekdays_json,
    'workday_avg',          v_workday_avg,
    'weekend_avg',          v_weekend_avg,
    'meal_periods',         v_periods_json,
    'totals', jsonb_build_object(
      'revenue',                round(v_total_rev),
      'revenue_net',            round(v_total_net),
      'revenue_gross',          round(v_total_gross),
      'receipts',               v_total_rc,
      'guests',                 round(v_total_guests),
      'avg_check',              case when v_total_rc > 0 then round(v_total_rev / v_total_rc) else null end,
      'rev_per_guest',          case when v_total_guests > 0 then round(v_total_rev_wg / v_total_guests) else null end,
      'receipts_with_guests',   v_total_rc_wg,
      'missing_guest_receipts', v_total_miss_g,
      'missing_guest_pct',      case when v_total_rc > 0 then round(v_total_miss_g::numeric / v_total_rc * 100, 1) else 0 end,
      'open_days',              v_total_open_d,
      'calendar_days',          v_cal_days
    ),
    'meta', jsonb_build_object(
      'start_hour',              v_start_hour,
      'end_hour',                v_end_hour,
      'folded_hours',            to_jsonb(coalesce(v_folded_hours, array[]::int[])),
      'folded_receipts',         v_folded_rc,
      'folded_revenue',          round(v_folded_rev),
      'cross_day_receipts',      v_cross_rc,
      'cross_day_revenue',       round(v_cross_rev),
      'cross_day_share_pct',     case when v_total_rev > 0 then round(v_cross_rev / v_total_rev * 100, 2) else 0 end,
      'min_weekday_open_days',   v_min_dow_days,
      'has_low_sample_weekdays', v_has_low_sample,
      'has_empty_weekdays',      v_has_empty_dow,
      'restaurant_id',           p_restaurant_id,
      'restaurant_name',         v_rest_name,
      'store_count',             cardinality(v_rest)
    )
  );
end $$;

alter function analytics.weekday_hour_heatmap(date, date, boolean, int, int) owner to postgres;
revoke all on function analytics.weekday_hour_heatmap(date, date, boolean, int, int) from public, anon;
grant execute on function analytics.weekday_hour_heatmap(date, date, boolean, int, int) to authenticated;
