-- ================================================================================================
-- 034_daily_sales_table.sql
-- Daily Sales Detail Table RPC for Business Overview -> Sales (营业与销售 -> 每日营业明细表).
--
-- Design & Reconciliation Guarantees:
--   * Zero changes to fruitsys.*, analytics.mv_sales_daily, analytics.mv_sales_slot_daily, or
--     analytics.refresh_all() (0s added refresh cost; zero conflict with PR #29 migrations 031-033).
--   * Single source of truth for business day, revenue (Nettó/Bruttó), valid receipts, guests,
--     discounts (gross, incl. internal tabs), and unified paired storno counts:
--       - analytics.mv_sales_daily  (identical source to analytics.overview())
--       - analytics.mv_sales_slot_daily  (identical source to analytics.weekday_hour_heatmap()
--         for per-guest spend: revenue & guests counted ONLY on receipts with guests > 0)
--       - fruitsys.workdays  (exact closed/unclosed workday status per store & business day)
--   * Exact additivity:
--       - In Group view, expanding a day shows all scoped stores; revenue, receipts, guests,
--         discounts, and storno counts across the 4 stores sum exactly to the Group row.
--       - Window Totals row equals analytics.overview() for revenue, receipts, guests, storno
--         count, and unified 030 storno rate, and equals analytics.weekday_hour_heatmap() for
--         per-guest spend.
--       - Ratios (per-guest spend, storno rate) are ALWAYS recomputed from summed numerators and
--         denominators — never averaged across daily ratios.
--   * Day status separation (never shows 0 Ft for closed / no-data / empty unclosed days):
--       - 'open'     : all workdays closed & valid receipts > 0 (participates in daily average)
--       - 'unclosed' : at least one workday has closed_at IS NULL (marked incomplete; excluded
--                      from daily average & WoW baseline; partial numbers shown if receipts > 0)
--       - 'closed'   : within store synced range [min_date, max_date], no open workday, 0 valid
--                      receipts (e.g. Christmas closure; excluded from daily average & WoW)
--       - 'no_data'  : outside store synced range (before store opening or after latest sync;
--                      excluded from daily average & WoW)
--   * WoW (vs same weekday 7 days prior):
--       - Fetches [v_from - 7, v_to] so the first 7 days of any window (incl. 1d Yesterday)
--         reconcile against prior-week data outside the selected window.
--       - Returns NULL when either the current day or the comparison day (d - 7) is not 'open'
--         or when prior revenue <= 0.
--       - In Group view, flags wow_store_mismatch = true whenever the set of open store IDs
--         differs between day d and day d - 7 (e.g. 1/4 stores open vs 4/4 stores open).
--   * Backend-enforced RBAC & export control:
--       - Grants EXECUTE to `authenticated` ONLY (revoked from public, anon, service_role).
--       - Owned by `postgres` (never superuser supabase_admin).
--       - Enforces analytics.scope_restaurants(): admin & finance_audit may view/export Group or
--         any single store; store_manager is pinned to their own store (cross-store p_restaurant_id
--         raises SQLSTATE 42501; p_include_stores never leaks other stores); all other roles and
--         anonymous callers are rejected with 42501.
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST afterwards:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/034_daily_sales_table.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

create or replace function analytics.daily_sales_table(
  p_from           date    default null,
  p_to             date    default null,
  p_net            boolean default true,
  p_days           int     default null,
  p_restaurant_id  int     default null,
  p_include_stores boolean default true
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_allowed      int[];
  v_rest         int[];
  v_rest_name    text;
  v_is_group     boolean;
  v_emit_stores  boolean;
  v_from         date;
  v_to           date;
  v_ext_from     date;
  v_latest       date;
  v_cal_days     int;
  v_result       jsonb;
begin
  -- Role & store scope gate (raises 42501 for disallowed roles / unauthenticated callers).
  v_allowed := analytics.scope_restaurants();

  if p_restaurant_id is not null then
    if not (p_restaurant_id = any(v_allowed)) then
      raise exception 'Restaurant % is outside your permitted scope', p_restaurant_id
        using errcode = '42501';
    end if;
    v_rest := array[p_restaurant_id];
  else
    v_rest := v_allowed;
  end if;

  v_is_group    := (coalesce(cardinality(v_rest), 0) > 1);
  v_emit_stores := (v_is_group and coalesce(p_include_stores, true));

  if coalesce(cardinality(v_rest), 0) = 1 then
    select mr.restaurant_name into v_rest_name
    from sync_ops.map_restaurants mr
    where mr.fruitsys_restaurant_id = v_rest[1]
    limit 1;
  else
    v_rest_name := null;
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 30, v_rest) w;

  v_latest := analytics.latest_complete_business_date(v_rest);

  if v_from is null or v_to is null or coalesce(cardinality(v_rest), 0) = 0 then
    return jsonb_build_object(
      'from',                 v_from,
      'to',                   v_to,
      'net',                  p_net,
      'latest_complete_date', v_latest,
      'rows',                 '[]'::jsonb,
      'totals', jsonb_build_object(
        'revenue',                0,
        'revenue_net',            0,
        'revenue_gross',          0,
        'receipts',               0,
        'guests',                 0,
        'guests_exact',           0,
        'rev_per_guest',          null,
        'discount',               0,
        'storno_receipts',        0,
        'storno_rate',            null,
        'receipts_with_guests',   0,
        'missing_guest_receipts', 0,
        'missing_guest_pct',      0
      ),
      'daily_avg', jsonb_build_object(
        'open_days',       0,
        'revenue',         null,
        'receipts',        null,
        'guests',          null,
        'rev_per_guest',   null,
        'discount',        null,
        'storno_receipts', null,
        'storno_rate',     null
      ),
      'meta', jsonb_build_object(
        'calendar_days',              0,
        'open_days',                  0,
        'closed_days',                0,
        'unclosed_days',              0,
        'no_data_days',               0,
        'is_group',                   v_is_group,
        'store_count',                coalesce(cardinality(v_rest), 0),
        'restaurant_id',              p_restaurant_id,
        'restaurant_name',            v_rest_name,
        'discount_basis',             'gross',
        'discount_includes_internal', true,
        'per_guest_basis',            'heatmap_all_valid_with_guests'
      )
    );
  end if;

  v_ext_from := v_from - 7;
  v_cal_days := (v_to - v_from) + 1;

  with
  scoped_stores as (
    select
      u.rid                                                   as restaurant_id,
      coalesce(mr.restaurant_name, 'Store #' || u.rid::text) as restaurant_name
    from unnest(v_rest) as u(rid)
    left join sync_ops.map_restaurants mr
      on mr.fruitsys_restaurant_id = u.rid
  ),
  -- Per-store synced history bounds (to distinguish 'closed' inside history from 'no_data' outside).
  store_bounds as materialized (
    with raw_bounds as (
      select m.restaurant_id, min(m.business_date) as min_d, max(m.business_date) as max_d
      from analytics.mv_sales_daily m
      where m.restaurant_id = any(v_rest)
      group by m.restaurant_id
      union all
      select w.restaurant_id,
             min(date(timezone('Europe/Budapest', w.opened_at))) as min_d,
             max(date(timezone('Europe/Budapest', w.opened_at))) as max_d
      from fruitsys.workdays w
      where w.restaurant_id = any(v_rest)
      group by w.restaurant_id
    )
    select
      s.restaurant_id,
      min(rb.min_d) as min_date,
      max(rb.max_d) as max_date
    from scoped_stores s
    left join raw_bounds rb on rb.restaurant_id = s.restaurant_id
    group by s.restaurant_id
  ),
  -- Workday closed/unclosed status over [v_from - 7, v_to].
  wd_ext as (
    select
      date(timezone('Europe/Budapest', w.opened_at)) as business_date,
      w.restaurant_id,
      bool_or(w.closed_at is null)                   as has_open
    from fruitsys.workdays w
    where w.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_ext_from and v_to
    group by 1, 2
  ),
  -- Daily sales facts over [v_from - 7, v_to] directly from analytics.mv_sales_daily.
  daily_ext as (
    select
      m.business_date,
      m.restaurant_id,
      m.receipts,
      m.storno_receipts,
      m.gross,
      m.net,
      m.discount,
      m.guests
    from analytics.mv_sales_daily m
    where m.restaurant_id = any(v_rest)
      and m.business_date between v_ext_from and v_to
  ),
  -- Per-guest spend components over [v_from, v_to] directly from analytics.mv_sales_slot_daily
  -- (exact same definition as analytics.weekday_hour_heatmap(): valid receipts with guests > 0).
  slot_win as (
    select
      sl.business_date,
      sl.restaurant_id,
      coalesce(sum(sl.guests), 0)                                               as guests_wg,
      coalesce(sum(sl.receipts_with_guests), 0)::bigint                         as rc_wg,
      coalesce(sum(case when p_net then sl.net_with_guests else sl.gross_with_guests end), 0) as rev_wg,
      coalesce(sum(sl.missing_guest_receipts), 0)::bigint                       as miss_g
    from analytics.mv_sales_slot_daily sl
    where sl.restaurant_id = any(v_rest)
      and sl.business_date between v_from and v_to
    group by 1, 2
  ),
  cal_ext as (
    select g::date as business_date
    from generate_series(v_ext_from, v_to, interval '1 day') as g
  ),
  -- Per-store daily facts across [v_from - 7, v_to] (materialized once for linear-time LAG).
  store_day_ext as materialized (
    select
      c.business_date,
      s.restaurant_id,
      s.restaurant_name,
      case
        when coalesce(w.has_open, false) then 'unclosed'
        when coalesce(m.receipts, 0) > 0 then 'open'
        when sb.min_date is null or c.business_date < sb.min_date or c.business_date > sb.max_date then 'no_data'
        else 'closed'
      end                                                                       as status,
      coalesce(m.receipts, 0)::bigint                                           as raw_receipts,
      coalesce(m.storno_receipts, 0)::bigint                                    as raw_storno,
      coalesce(m.net, 0)                                                        as raw_net,
      coalesce(m.gross, 0)                                                      as raw_gross,
      case when p_net then coalesce(m.net, 0) else coalesce(m.gross, 0) end     as raw_rev,
      coalesce(m.discount, 0)                                                   as raw_discount,
      coalesce(m.guests, 0)                                                     as raw_guests,
      coalesce(sl.guests_wg, 0)                                                 as guests_wg,
      coalesce(sl.rc_wg, 0)::bigint                                             as rc_wg,
      coalesce(sl.rev_wg, 0)                                                    as rev_wg,
      coalesce(sl.miss_g, 0)::bigint                                            as miss_g
    from cal_ext c
    cross join scoped_stores s
    join store_bounds sb on sb.restaurant_id = s.restaurant_id
    left join wd_ext w   on w.business_date = c.business_date and w.restaurant_id = s.restaurant_id
    left join daily_ext m on m.business_date = c.business_date and m.restaurant_id = s.restaurant_id
    left join slot_win sl on sl.business_date = c.business_date and sl.restaurant_id = s.restaurant_id
  ),
  -- Per-store rows with dense-calendar O(N) LAG(..., 7) for store-level WoW (d vs d - 7).
  store_day_lag as (
    select
      s.*,
      lag(s.status, 7)  over (partition by s.restaurant_id order by s.business_date) as prv_status,
      lag(s.raw_rev, 7) over (partition by s.restaurant_id order by s.business_date) as prv_rev
    from store_day_ext s
    where v_emit_stores
  ),
  store_day_win as (
    select
      cur.business_date,
      cur.restaurant_id,
      cur.restaurant_name,
      cur.status,
      (cur.status = 'open' or (cur.status = 'unclosed' and cur.raw_receipts > 0)) as show_metrics,
      cur.raw_receipts,
      cur.raw_storno,
      cur.raw_net,
      cur.raw_gross,
      cur.raw_rev,
      cur.raw_discount,
      cur.raw_guests,
      cur.guests_wg,
      cur.rc_wg,
      cur.rev_wg,
      cur.miss_g,
      case
        when cur.status = 'open' and cur.prv_status = 'open' and cur.prv_rev > 0
          then round((cur.raw_rev - cur.prv_rev) / cur.prv_rev * 100, 1)
        else null
      end                                                                       as wow_pct,
      case when cur.prv_status = 'open' then round(cur.prv_rev) else null end   as wow_prev_revenue,
      cur.prv_status                                                            as wow_prev_status
    from store_day_lag cur
    where cur.business_date between v_from and v_to
  ),
  -- Group (or single-store) daily rollup across [v_from - 7, v_to].
  grp_day_ext as (
    select
      s.business_date,
      extract(isodow from s.business_date)::int                                 as dow,
      case
        when bool_or(s.status = 'unclosed') then 'unclosed'
        when bool_or(s.status = 'open')     then 'open'
        when bool_or(s.status = 'closed')   then 'closed'
        else 'no_data'
      end                                                                       as status,
      coalesce(array_agg(s.restaurant_id order by s.restaurant_id) filter (where s.status = 'open'), array[]::int[]) as open_store_ids,
      count(*) filter (where s.status = 'open')::int                            as open_store_count,
      count(*) filter (where s.status = 'unclosed')::int                        as unclosed_store_count,
      count(*) filter (where s.status = 'closed')::int                          as closed_store_count,
      count(*) filter (where s.status = 'no_data')::int                         as no_data_store_count,
      sum(s.raw_receipts)::bigint                                               as raw_receipts,
      sum(s.raw_storno)::bigint                                                 as raw_storno,
      sum(s.raw_net)                                                            as raw_net,
      sum(s.raw_gross)                                                          as raw_gross,
      sum(s.raw_rev)                                                            as raw_rev,
      sum(s.raw_discount)                                                       as raw_discount,
      sum(s.raw_guests)                                                         as raw_guests,
      sum(s.guests_wg)                                                          as guests_wg,
      sum(s.rc_wg)::bigint                                                      as rc_wg,
      sum(s.rev_wg)                                                             as rev_wg,
      sum(s.miss_g)::bigint                                                     as miss_g
    from store_day_ext s
    group by s.business_date
  ),
  grp_day_lag as (
    select
      g.*,
      lag(g.status, 7)           over (order by g.business_date) as prv_status,
      lag(g.raw_rev, 7)          over (order by g.business_date) as prv_rev,
      lag(g.open_store_ids, 7)   over (order by g.business_date) as prv_open_store_ids,
      lag(g.open_store_count, 7) over (order by g.business_date) as prv_open_store_count
    from grp_day_ext g
  ),
  grp_day_win as (
    select
      cur.business_date,
      cur.dow,
      cur.status,
      (cur.status = 'open' or (cur.status = 'unclosed' and cur.raw_receipts > 0)) as show_metrics,
      cur.open_store_ids,
      cur.open_store_count,
      cur.unclosed_store_count,
      cur.closed_store_count,
      cur.no_data_store_count,
      cur.raw_receipts,
      cur.raw_storno,
      cur.raw_net,
      cur.raw_gross,
      cur.raw_rev,
      cur.raw_discount,
      cur.raw_guests,
      cur.guests_wg,
      cur.rc_wg,
      cur.rev_wg,
      cur.miss_g,
      case
        when cur.status = 'open' and cur.prv_status = 'open' and cur.prv_rev > 0
          then round((cur.raw_rev - cur.prv_rev) / cur.prv_rev * 100, 1)
        else null
      end                                                                       as wow_pct,
      case when cur.prv_status = 'open' then round(cur.prv_rev) else null end   as wow_prev_revenue,
      cur.prv_status                                                            as wow_prev_status,
      (v_is_group and cur.status = 'open' and cur.prv_status = 'open'
       and cur.open_store_ids <> cur.prv_open_store_ids)                        as wow_store_mismatch,
      coalesce(cur.prv_open_store_count, 0)                                     as wow_prev_open_store_count
    from grp_day_lag cur
    where cur.business_date between v_from and v_to
  ),
  -- Per-day nested store breakdown JSON (only populated in multi-store Group view when requested).
  stores_by_day as (
    select
      sd.business_date,
      jsonb_agg(jsonb_build_object(
        'restaurant_id',          sd.restaurant_id,
        'restaurant_name',        sd.restaurant_name,
        'status',                 sd.status,
        'revenue',                case when sd.show_metrics then round(sd.raw_rev) else null end,
        'wow_pct',                sd.wow_pct,
        'wow_prev_revenue',       sd.wow_prev_revenue,
        'wow_prev_status',        sd.wow_prev_status,
        'receipts',               case when sd.show_metrics then sd.raw_receipts else null end,
        'guests',                 case when sd.show_metrics then sd.raw_guests else null end,
        'rev_per_guest',          case when sd.show_metrics and sd.guests_wg > 0
                                       then round(sd.rev_wg / sd.guests_wg) else null end,
        'discount',               case when sd.show_metrics then round(sd.raw_discount) else null end,
        'storno_receipts',        case when sd.show_metrics then sd.raw_storno
                                       when sd.raw_storno > 0 then sd.raw_storno else null end,
        'storno_rate',            case when sd.show_metrics and (sd.raw_receipts + sd.raw_storno) > 0
                                       then round(sd.raw_storno::numeric / (sd.raw_receipts + sd.raw_storno) * 100, 2)
                                       else null end,
        'missing_guest_receipts', case when sd.show_metrics then sd.miss_g else 0 end
      ) order by sd.restaurant_id asc) as stores_json
    from store_day_win sd
    where v_emit_stores
    group by sd.business_date
  ),
  agg_totals as (
    select
      coalesce(sum(raw_rev), 0)                                                 as rev,
      coalesce(sum(raw_net), 0)                                                 as rev_net,
      coalesce(sum(raw_gross), 0)                                               as rev_gross,
      coalesce(sum(raw_receipts), 0)::bigint                                    as rc,
      coalesce(sum(raw_guests), 0)                                              as guests_exact,
      coalesce(sum(guests_wg), 0)                                               as guests_wg,
      coalesce(sum(rev_wg), 0)                                                  as rev_wg,
      coalesce(sum(rc_wg), 0)::bigint                                           as rc_wg,
      coalesce(sum(miss_g), 0)::bigint                                          as miss_g,
      coalesce(sum(raw_discount), 0)                                            as disc,
      coalesce(sum(raw_storno), 0)::bigint                                      as storno,
      -- Complete open days ONLY (excludes closed, no_data, and unclosed days) for daily average
      count(*) filter (where status = 'open')::int                              as open_days,
      count(*) filter (where status = 'closed')::int                            as closed_days,
      count(*) filter (where status = 'unclosed')::int                          as unclosed_days,
      count(*) filter (where status = 'no_data')::int                           as no_data_days,
      coalesce(sum(raw_rev)      filter (where status = 'open'), 0)             as open_rev,
      coalesce(sum(raw_receipts) filter (where status = 'open'), 0)::bigint     as open_rc,
      coalesce(sum(raw_guests)   filter (where status = 'open'), 0)             as open_guests,
      coalesce(sum(guests_wg)    filter (where status = 'open'), 0)             as open_guests_wg,
      coalesce(sum(rev_wg)       filter (where status = 'open'), 0)             as open_rev_wg,
      coalesce(sum(raw_discount) filter (where status = 'open'), 0)             as open_disc,
      coalesce(sum(raw_storno)   filter (where status = 'open'), 0)::bigint     as open_storno
    from grp_day_win
  )
  select jsonb_build_object(
    'from',                 v_from,
    'to',                   v_to,
    'net',                  p_net,
    'latest_complete_date', v_latest,
    'rows', coalesce((
      select jsonb_agg(jsonb_build_object(
        'business_date',             g.business_date,
        'dow',                       g.dow,
        'status',                    g.status,
        'open_store_count',          g.open_store_count,
        'unclosed_store_count',      g.unclosed_store_count,
        'closed_store_count',        g.closed_store_count,
        'no_data_store_count',       g.no_data_store_count,
        'revenue',                   case when g.show_metrics then round(g.raw_rev) else null end,
        'wow_pct',                   g.wow_pct,
        'wow_prev_revenue',          g.wow_prev_revenue,
        'wow_prev_status',           g.wow_prev_status,
        'wow_store_mismatch',        g.wow_store_mismatch,
        'wow_prev_open_store_count', g.wow_prev_open_store_count,
        'receipts',                  case when g.show_metrics then g.raw_receipts else null end,
        'guests',                    case when g.show_metrics then g.raw_guests else null end,
        'rev_per_guest',             case when g.show_metrics and g.guests_wg > 0
                                          then round(g.rev_wg / g.guests_wg) else null end,
        'discount',                  case when g.show_metrics then round(g.raw_discount) else null end,
        'storno_receipts',           case when g.show_metrics then g.raw_storno
                                          when g.raw_storno > 0 then g.raw_storno else null end,
        'storno_rate',               case when g.show_metrics and (g.raw_receipts + g.raw_storno) > 0
                                          then round(g.raw_storno::numeric / (g.raw_receipts + g.raw_storno) * 100, 2)
                                          else null end,
        'missing_guest_receipts',    case when g.show_metrics then g.miss_g else 0 end,
        'stores',                    case when v_emit_stores then coalesce(sb.stores_json, '[]'::jsonb) else '[]'::jsonb end
      ) order by g.business_date desc)
      from grp_day_win g
      left join stores_by_day sb on sb.business_date = g.business_date
    ), '[]'::jsonb),
    'totals', jsonb_build_object(
      'revenue',                round(t.rev),
      'revenue_net',            round(t.rev_net),
      'revenue_gross',          round(t.rev_gross),
      'receipts',               t.rc,
      'guests',                 round(t.guests_exact),
      'guests_exact',           round(t.guests_exact, 2),
      'rev_per_guest',          case when t.guests_wg > 0 then round(t.rev_wg / t.guests_wg) else null end,
      'discount',               round(t.disc),
      'storno_receipts',        t.storno,
      'storno_rate',            case when (t.rc + t.storno) > 0
                                     then round(t.storno::numeric / (t.rc + t.storno) * 100, 2) else null end,
      'receipts_with_guests',   t.rc_wg,
      'missing_guest_receipts', t.miss_g,
      'missing_guest_pct',      case when t.rc > 0 then round(t.miss_g::numeric / t.rc * 100, 1) else 0 end
    ),
    'daily_avg', jsonb_build_object(
      'open_days',       t.open_days,
      'revenue',         case when t.open_days > 0 then round(t.open_rev / t.open_days) else null end,
      'receipts',        case when t.open_days > 0 then round(t.open_rc::numeric / t.open_days, 1) else null end,
      'guests',          case when t.open_days > 0 then round(t.open_guests / t.open_days, 1) else null end,
      'rev_per_guest',   case when t.open_guests_wg > 0 then round(t.open_rev_wg / t.open_guests_wg) else null end,
      'discount',        case when t.open_days > 0 then round(t.open_disc / t.open_days) else null end,
      'storno_receipts', case when t.open_days > 0 then round(t.open_storno::numeric / t.open_days, 1) else null end,
      'storno_rate',     case when (t.open_rc + t.open_storno) > 0
                              then round(t.open_storno::numeric / (t.open_rc + t.open_storno) * 100, 2) else null end
    ),
    'meta', jsonb_build_object(
      'calendar_days',              v_cal_days,
      'open_days',                  t.open_days,
      'closed_days',                t.closed_days,
      'unclosed_days',              t.unclosed_days,
      'no_data_days',               t.no_data_days,
      'is_group',                   v_is_group,
      'store_count',                cardinality(v_rest),
      'restaurant_id',              p_restaurant_id,
      'restaurant_name',            v_rest_name,
      'discount_basis',             'gross',
      'discount_includes_internal', true,
      'per_guest_basis',            'heatmap_all_valid_with_guests'
    )
  )
  into v_result
  from agg_totals t;

  return v_result;
end $$;

alter function analytics.daily_sales_table(date, date, boolean, int, int, boolean) owner to postgres;
revoke all on function analytics.daily_sales_table(date, date, boolean, int, int, boolean) from public, anon, authenticated, service_role;
grant execute on function analytics.daily_sales_table(date, date, boolean, int, int, boolean) to authenticated;
