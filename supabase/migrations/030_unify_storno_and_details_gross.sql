-- ================================================================================================
-- 030_unify_storno_and_details_gross.sql
-- Follow-up to 029_staff_risk_sales.sql (do NOT alter applied 029):
--
--   1. Site-wide unified storno counting (1 per paired storno event, 1 per unpaired storno row):
--      * Creates a single shared view `analytics.v_storno_events` implementing the exact storno
--        pairing rule (positive + negative legs paired on restaurant_id, workday_id, opened_at,
--        table_name, abs(total), pair_seq; zero-total pairs matched; unpaired rows preserved as
--        1 event with is_paired = false).
--      * Rebuilds `analytics.mv_sales_daily` using `analytics.v_storno_events` for
--        `storno_receipts` while keeping `receipts`, `gross`, `net`, `discount`, `service_fee`,
--        `tip`, and `guests` 100% identical to before. Preserves index `mv_sales_daily_idx`,
--        owner `postgres`, and `SELECT` grant to `fruitsys_sync`. Does NOT alter
--        `analytics.refresh_all()` (which already refreshes `analytics.mv_sales_daily`, leaving
--        migration 028 completely untouched).
--      * Updates `analytics.staff_risk_summary()` to consume `analytics.v_storno_events` (single
--        source of truth, zero duplicate pairing logic) and use the site-wide unified storno rate
--        formula for `totals.storno_rate`:
--            storno_events / (all_valid_receipts_incl_internal + storno_events) * 100
--        matching `analytics.overview()` identically across Group and every store.
--   2. Consistent gross tax basis in `analytics.staff_risk_details()`:
--      * Consumes `analytics.v_storno_events` and returns consistent GROSS (Bruttó / incl. VAT)
--        in both `original_amount` and `event_amount` for every row type (storno, large_discount,
--        full_discount, internal), so whole-receipt stornos always have original_amount =
--        event_amount regardless of p_net, and exposes `amount_basis: 'gross'`.
--
-- Ownership & grants:
--   * All objects owned by `postgres` (never supabase_admin).
--   * `analytics.v_storno_events` and `analytics.mv_sales_daily` revoke all from public, anon,
--     authenticated, service_role and grant SELECT to `fruitsys_sync`.
--   * Public RPCs grant EXECUTE to `authenticated` ONLY and enforce `analytics.scope_restaurants()`.
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST & refresh MV:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/030_unify_storno_and_details_gross.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Shared single-source-of-truth view: analytics.v_storno_events
--    One row per storno event (paired pos+neg = 1 row; zero-total pair = 1 row; unpaired = 1 row).
-- ------------------------------------------------------------------------------------------------
create or replace view analytics.v_storno_events as
with storno_raw as (
  select
    rc.restaurant_id,
    rc.id,
    rc.workday_id,
    date(timezone('Europe/Budapest', w.opened_at)) as business_date,
    rc.opened_at,
    rc.closed_at,
    coalesce(rc.total, 0)                          as total,
    coalesce(rc.discount, 0)                       as discount,
    rc.table_name,
    rc.area,
    coalesce(nullif(trim(rc.staff), ''), '')       as staff_name,
    coalesce(nullif(trim(rc.rung_by), ''), '')     as rung_by,
    rc.vip,
    rc.extra,
    analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) as internal_cat
  from fruitsys.receipts rc
  join fruitsys.workdays w
    on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
  where rc.is_storno
),
storno_tagged as (
  select
    r.*,
    case
      when r.total > 0 then 'pos'
      when r.total < 0 then 'neg'
      when r.discount > 0 then 'pos'
      when r.discount < 0 then 'neg'
      when (row_number() over (
        partition by r.restaurant_id, r.workday_id, r.opened_at, coalesce(r.table_name, '')
        order by r.id
      ) % 2) = 1 then 'pos'
      else 'neg'
    end as leg_side
  from storno_raw r
),
storno_pos as (
  select
    s.*,
    row_number() over (
      partition by s.restaurant_id, s.workday_id, s.opened_at, coalesce(s.table_name, ''), abs(s.total)
      order by s.id
    ) as pair_seq
  from storno_tagged s
  where s.leg_side = 'pos'
),
storno_neg as (
  select
    s.*,
    row_number() over (
      partition by s.restaurant_id, s.workday_id, s.opened_at, coalesce(s.table_name, ''), abs(s.total)
      order by s.id
    ) as pair_seq
  from storno_tagged s
  where s.leg_side = 'neg'
)
select
  coalesce(p.restaurant_id, n.restaurant_id)                     as restaurant_id,
  coalesce(p.id, n.id)                                           as receipt_id,
  coalesce(p.workday_id, n.workday_id)                           as workday_id,
  coalesce(p.business_date, n.business_date)                     as business_date,
  coalesce(p.opened_at, n.opened_at)                             as opened_at,
  coalesce(n.closed_at, p.closed_at)                             as event_at,
  extract(hour from timezone('Europe/Budapest', coalesce(n.closed_at, p.closed_at)))::int as close_hour,
  coalesce(p.table_name, n.table_name)                           as table_name,
  coalesce(p.area, n.area)                                       as area,
  coalesce(p.staff_name, n.staff_name, '')                       as staff_name,
  case
    when n.staff_name is not null and n.staff_name <> ''
         and n.staff_name is distinct from coalesce(p.staff_name, '')
    then n.staff_name
  end                                                            as storno_staff,
  coalesce(p.rung_by, n.rung_by, '')                             as rung_by,
  (p.id is not null and n.id is not null)                        as is_paired,
  coalesce(p.internal_cat, n.internal_cat)                       as internal_cat,
  (coalesce(p.internal_cat, n.internal_cat) is not null)         as is_internal,
  nullif(trim(coalesce(
    nullif(trim(p.vip), ''), nullif(trim(p.extra->>'vipszemely'), ''),
    nullif(trim(n.vip), ''), nullif(trim(n.extra->>'vipszemely'), ''), ''
  )), '')                                                        as vip_label,
  coalesce(p.total, abs(n.total))                                as orig_gross,
  case
    when p.id is not null then analytics._receipt_net(p.total, p.extra)
    else abs(analytics._receipt_net(n.total, n.extra))
  end                                                            as orig_net,
  coalesce(greatest(p.discount, 0), greatest(-n.discount, 0), 0) as orig_discount,
  -- Whole-receipt gross value for detail display (positive total, or waived gross on zero-total storno)
  case
    when coalesce(p.total, abs(n.total)) > 0 then coalesce(p.total, abs(n.total))
    else coalesce(greatest(p.discount, 0), greatest(-n.discount, 0), 0)
  end                                                            as detail_gross
from storno_pos p
full outer join storno_neg n
  on p.restaurant_id = n.restaurant_id
 and p.workday_id    = n.workday_id
 and p.opened_at     = n.opened_at
 and coalesce(p.table_name, '') = coalesce(n.table_name, '')
 and abs(p.total)    = abs(n.total)
 and p.pair_seq      = n.pair_seq;

alter view analytics.v_storno_events owner to postgres;
revoke all on analytics.v_storno_events from public, anon, authenticated, service_role;
grant select on analytics.v_storno_events to fruitsys_sync;

-- ------------------------------------------------------------------------------------------------
-- 2. Rebuild analytics.mv_sales_daily using analytics.v_storno_events for storno_receipts.
--    All non-storno columns (receipts, gross, net, discount, service_fee, tip, guests) preserve
--    the exact existing definitions and daily rounding bit-for-bit.
--    Verified: 0 dependent views on analytics.mv_sales_daily.
-- ------------------------------------------------------------------------------------------------
drop materialized view if exists analytics.mv_sales_daily;

create materialized view analytics.mv_sales_daily as
with r as (
  select
    rc.restaurant_id,
    rc.workday_id,
    rc.total,
    rc.discount,
    rc.service_fee,
    rc.tip,
    rc.guests,
    rc.is_storno,
    coalesce((
      select sum(e.value::numeric / (1::numeric + substring(e.key, '_(\d+)$'::text)::numeric / 100.0))
      from jsonb_each_text(rc.extra) e(key, value)
      where e.key like 'afa%'
        and substring(e.key, '_(\d+)$'::text) is not null
        and e.value ~ '^-?\d+(\.\d+)?$'
    ), 0::numeric) as net_calc
  from fruitsys.receipts rc
),
valid_daily as (
  select
    date(timezone('Europe/Budapest'::text, w.opened_at)) as business_date,
    r.restaurant_id,
    count(*) filter (where not r.is_storno) as receipts,
    round(coalesce(sum(r.total) filter (where not r.is_storno), 0::numeric)) as gross,
    round(coalesce(sum(
      case
        when r.is_storno then 0::numeric
        when r.net_calc > 0::numeric then r.net_calc
        else r.total / 1.27
      end
    ), 0::numeric)) as net,
    round(coalesce(sum(r.discount) filter (where not r.is_storno), 0::numeric)) as discount,
    round(coalesce(sum(r.service_fee) filter (where not r.is_storno), 0::numeric)) as service_fee,
    round(coalesce(sum(r.tip) filter (where not r.is_storno), 0::numeric)) as tip,
    coalesce(sum(r.guests) filter (where not r.is_storno), 0::numeric) as guests
  from r
  join fruitsys.workdays w
    on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
  group by date(timezone('Europe/Budapest'::text, w.opened_at)), r.restaurant_id
),
storno_daily as (
  select
    se.business_date,
    se.restaurant_id,
    count(*)::bigint as storno_receipts
  from analytics.v_storno_events se
  group by se.business_date, se.restaurant_id
)
select
  coalesce(v.business_date, s.business_date) as business_date,
  coalesce(v.restaurant_id, s.restaurant_id) as restaurant_id,
  coalesce(v.receipts, 0::bigint)            as receipts,
  coalesce(s.storno_receipts, 0::bigint)     as storno_receipts,
  coalesce(v.gross, 0::numeric)              as gross,
  coalesce(v.net, 0::numeric)                as net,
  coalesce(v.discount, 0::numeric)           as discount,
  coalesce(v.service_fee, 0::numeric)        as service_fee,
  coalesce(v.tip, 0::numeric)                as tip,
  coalesce(v.guests, 0::numeric)             as guests
from valid_daily v
full outer join storno_daily s
  on s.business_date = v.business_date and s.restaurant_id = v.restaurant_id;

create index if not exists mv_sales_daily_idx
  on analytics.mv_sales_daily (business_date, restaurant_id);

alter materialized view analytics.mv_sales_daily owner to postgres;
revoke all on analytics.mv_sales_daily from public, anon, authenticated, service_role;
grant select on analytics.mv_sales_daily to fruitsys_sync;

-- ------------------------------------------------------------------------------------------------
-- 3. Update analytics.staff_risk_summary() to consume analytics.v_storno_events and use the
--    site-wide unified storno_rate = storno_events / (all_valid_receipts + storno_events) * 100.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.staff_risk_summary(
  p_from          date    default null,
  p_to            date    default null,
  p_net           boolean default true,
  p_days          int     default null,
  p_restaurant_id int     default null,
  p_min_discount  numeric default 5000,
  p_min_sample    int     default 30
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
  v_min_disc       numeric := greatest(coalesce(p_min_discount, 5000), 0);
  v_min_sample     int     := greatest(coalesce(p_min_sample, 30), 1);
  v_result         jsonb;
begin
  v_allowed := analytics.scope_restaurants();

  if p_restaurant_id is not null then
    if not (p_restaurant_id = any(v_allowed)) then
      raise exception 'Restaurant % is outside your permitted scope', p_restaurant_id
        using errcode = '42501';
    end if;
    v_rest := array[p_restaurant_id];
    select mr.restaurant_name into v_rest_name
    from sync_ops.map_restaurants mr
    where mr.fruitsys_restaurant_id = p_restaurant_id
    limit 1;
  else
    v_rest := v_allowed;
    if coalesce(array_length(v_rest, 1), 0) = 1 then
      select mr.restaurant_name into v_rest_name
      from sync_ops.map_restaurants mr
      where mr.fruitsys_restaurant_id = v_rest[1]
      limit 1;
    end if;
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 30, v_rest) w;

  select max(d.business_date) into v_latest
  from analytics.mv_sales_daily d
  where d.restaurant_id = any(v_rest);

  if v_from is null or v_to is null or coalesce(array_length(v_rest, 1), 0) = 0 then
    return jsonb_build_object(
      'from', v_from,
      'to', v_to,
      'net', p_net,
      'latest_complete_date', v_latest,
      'restaurant_id', p_restaurant_id,
      'restaurant_name', v_rest_name,
      'meta', jsonb_build_object(
        'min_discount_ft', v_min_disc,
        'min_sample_receipts', v_min_sample,
        'all_shared_accounts', false,
        'individual_staff_count', 0,
        'shared_account_count', 0,
        'tip_recorded_receipts', 0,
        'tip_recorded_pct', 0,
        'tip_low_coverage', true,
        'service_fee_receipts', 0,
        'service_fee_amount', 0,
        'overview_storno_raw_rows', 0,
        'unpaired_storno_count', 0,
        'negative_discount_rows', 0,
        'missing_guest_receipts', 0
      ),
      'totals', jsonb_build_object(
        'receipts', 0, 'revenue', 0, 'revenue_gross', 0,
        'regular_receipts', 0, 'regular_revenue', 0, 'regular_gross', 0,
        'internal_receipts', 0, 'internal_revenue', 0, 'internal_gross', 0, 'internal_discount', 0,
        'guests', 0, 'avg_per_guest', null,
        'storno_pairs', 0, 'storno_unpaired', 0, 'storno_events', 0,
        'regular_storno_events', 0, 'internal_storno_events', 0,
        'storno_amount', 0, 'storno_amount_all', 0, 'storno_rate', null,
        'discount_receipts', 0, 'discount_amount', 0, 'discount_rate', null,
        'large_discount_count', 0, 'full_comp_regular_count', 0, 'full_comp_regular_amount', 0,
        'tip_amount', 0, 'tip_rate', null, 'service_fee_amount', 0
      ),
      'staff_rows', '[]'::jsonb,
      'internal_buckets', '[]'::jsonb,
      'hourly', '[]'::jsonb
    );
  end if;

  with valid_rc as (
    select
      rc.restaurant_id,
      rc.id,
      date(timezone('Europe/Budapest', w.opened_at))                        as business_date,
      rc.closed_at,
      extract(hour from timezone('Europe/Budapest', rc.closed_at))::int     as close_hour,
      coalesce(rc.total, 0)                                                 as gross_val,
      case when p_net then analytics._receipt_net(coalesce(rc.total, 0), rc.extra)
           else coalesce(rc.total, 0) end                                   as rev_val,
      greatest(coalesce(rc.discount, 0), 0)                                 as disc_pos,
      (coalesce(rc.discount, 0) < 0)                                        as has_neg_disc,
      greatest(coalesce(rc.service_fee, 0), 0)                              as sf_pos,
      greatest(coalesce(rc.tip, 0), 0)                                      as tip_pos,
      rc.guests,
      (rc.guests is not null and rc.guests > 0)                             as has_guests,
      coalesce(nullif(trim(rc.staff), ''), '')                              as staff_name,
      analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name)     as internal_cat,
      (analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) is not null) as is_internal,
      (analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) is null
       and (greatest(coalesce(rc.discount, 0), 0) >= v_min_disc
            or (coalesce(rc.total, 0) = 0 and coalesce(rc.discount, 0) > 0))) as is_large_disc,
      (analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) is null
       and coalesce(rc.total, 0) = 0 and coalesce(rc.discount, 0) > 0)       as is_full_comp_reg
    from fruitsys.receipts rc
    join fruitsys.workdays w
      on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
    where not rc.is_storno
      and rc.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
  ),
  storno_events as (
    select
      se.restaurant_id,
      se.staff_name,
      se.internal_cat,
      se.is_internal,
      se.is_paired,
      se.orig_gross,
      case when p_net then se.orig_net else se.orig_gross end as orig_rev,
      se.close_hour
    from analytics.v_storno_events se
    where se.restaurant_id = any(v_rest)
      and se.business_date between v_from and v_to
  ),
  agg_raw_storno as (
    select count(*)::int as raw_storno_rows
    from fruitsys.receipts rc
    join fruitsys.workdays w
      on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
    where rc.is_storno
      and rc.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
  ),
  staff_valid as (
    select
      v.restaurant_id,
      v.staff_name,
      count(*) filter (where not v.is_internal)::int                                    as receipts,
      coalesce(sum(v.rev_val) filter (where not v.is_internal), 0)                      as revenue_exact,
      coalesce(sum(v.gross_val) filter (where not v.is_internal), 0)                    as revenue_gross,
      coalesce(sum(v.guests) filter (where not v.is_internal and v.has_guests), 0)      as guests,
      count(*) filter (where not v.is_internal and v.has_guests)::int                   as receipts_with_guests,
      coalesce(sum(v.rev_val) filter (where not v.is_internal and v.has_guests), 0)     as rev_with_guests,
      count(*) filter (where not v.is_internal and v.disc_pos > 0)::int                 as discount_count,
      coalesce(sum(v.disc_pos) filter (where not v.is_internal), 0)                     as discount_amount,
      count(*) filter (where v.is_large_disc)::int                                      as large_discount_count,
      count(*) filter (where not v.is_internal and v.tip_pos > 0)::int                  as tip_count,
      coalesce(sum(v.tip_pos) filter (where not v.is_internal), 0)                      as tip_amount,
      coalesce(sum(v.sf_pos) filter (where not v.is_internal), 0)                       as service_fee_amount,
      count(*) filter (where v.internal_cat = 'comp_repi')::int                         as comp_count,
      coalesce(sum(v.disc_pos) filter (where v.internal_cat = 'comp_repi'), 0)          as comp_amount,
      count(*) filter (where v.internal_cat = 'points_pont')::int                       as points_count,
      coalesce(sum(v.disc_pos) filter (where v.internal_cat = 'points_pont'), 0)        as points_amount,
      count(*) filter (where v.internal_cat = 'staff_meal')::int                        as staff_meal_count,
      coalesce(sum(v.disc_pos) filter (where v.internal_cat = 'staff_meal'), 0)         as staff_meal_amount,
      count(*) filter (where v.internal_cat in ('waste_selejt', 'personal_tab'))::int   as other_internal_count,
      coalesce(sum(v.disc_pos) filter (where v.internal_cat in ('waste_selejt', 'personal_tab')), 0) as other_internal_amount
    from valid_rc v
    group by v.restaurant_id, v.staff_name
  ),
  staff_storno as (
    select
      se.restaurant_id,
      se.staff_name,
      count(*) filter (where not se.is_internal)::int                                   as storno_count,
      count(*) filter (where not se.is_internal and se.is_paired)::int                  as storno_paired,
      count(*) filter (where not se.is_internal and not se.is_paired)::int              as storno_unpaired,
      coalesce(sum(se.orig_rev) filter (where not se.is_internal), 0)                   as storno_amount
    from storno_events se
    group by se.restaurant_id, se.staff_name
  ),
  staff_keys as (
    select restaurant_id, staff_name from staff_valid
    union
    select restaurant_id, staff_name from staff_storno where storno_count > 0
  ),
  staff_joined as (
    select
      k.restaurant_id,
      coalesce(mr.restaurant_name, 'Store #' || k.restaurant_id::text)                  as restaurant_name,
      k.staff_name,
      analytics._is_shared_pos_account(k.staff_name)                                    as is_shared_account,
      (coalesce(sv.receipts, 0) < v_min_sample)                                         as low_sample,
      coalesce(sv.receipts, 0)                                                          as receipts,
      round(coalesce(sv.revenue_exact, 0))                                              as revenue,
      round(coalesce(sv.revenue_gross, 0))                                              as revenue_gross,
      coalesce(sv.guests, 0)                                                            as guests,
      coalesce(sv.receipts_with_guests, 0)                                              as receipts_with_guests,
      case when coalesce(sv.guests, 0) > 0
           then round(sv.rev_with_guests / sv.guests) end                               as avg_per_guest,
      coalesce(ss.storno_count, 0)                                                      as storno_count,
      coalesce(ss.storno_paired, 0)                                                     as storno_paired,
      coalesce(ss.storno_unpaired, 0)                                                   as storno_unpaired,
      round(coalesce(ss.storno_amount, 0))                                              as storno_amount,
      case when (coalesce(sv.receipts, 0) + coalesce(ss.storno_count, 0)) > 0
           then round(coalesce(ss.storno_count, 0)::numeric
                / (coalesce(sv.receipts, 0) + coalesce(ss.storno_count, 0)) * 100, 2)
      end                                                                               as storno_rate,
      coalesce(sv.discount_count, 0)                                                    as discount_count,
      round(coalesce(sv.discount_amount, 0))                                            as discount_amount,
      case when (coalesce(sv.revenue_gross, 0) + coalesce(sv.discount_amount, 0)) > 0
           then round(coalesce(sv.discount_amount, 0)
                / (coalesce(sv.revenue_gross, 0) + coalesce(sv.discount_amount, 0)) * 100, 2)
      end                                                                               as discount_rate,
      coalesce(sv.large_discount_count, 0)                                              as large_discount_count,
      coalesce(sv.comp_count, 0)                                                        as comp_count,
      round(coalesce(sv.comp_amount, 0))                                                as comp_amount,
      coalesce(sv.points_count, 0)                                                      as points_count,
      round(coalesce(sv.points_amount, 0))                                              as points_amount,
      coalesce(sv.staff_meal_count, 0)                                                  as staff_meal_count,
      round(coalesce(sv.staff_meal_amount, 0))                                          as staff_meal_amount,
      coalesce(sv.other_internal_count, 0)                                              as other_internal_count,
      round(coalesce(sv.other_internal_amount, 0))                                      as other_internal_amount,
      coalesce(sv.tip_count, 0)                                                         as tip_count,
      round(coalesce(sv.tip_amount, 0))                                                 as tip_amount,
      case when coalesce(sv.revenue_gross, 0) > 0
           then round(coalesce(sv.tip_amount, 0) / sv.revenue_gross * 100, 2)
      end                                                                               as tip_rate,
      round(coalesce(sv.service_fee_amount, 0))                                         as service_fee_amount
    from staff_keys k
    left join staff_valid sv on sv.restaurant_id = k.restaurant_id and sv.staff_name = k.staff_name
    left join staff_storno ss on ss.restaurant_id = k.restaurant_id and ss.staff_name = k.staff_name
    left join sync_ops.map_restaurants mr on mr.fruitsys_restaurant_id = k.restaurant_id
    where coalesce(sv.receipts, 0) > 0
       or coalesce(ss.storno_count, 0) > 0
       or coalesce(sv.comp_count, 0) > 0
       or coalesce(sv.points_count, 0) > 0
       or coalesce(sv.staff_meal_count, 0) > 0
       or coalesce(sv.other_internal_count, 0) > 0
  ),
  internal_buckets as (
    select
      c.cat                                                                             as category,
      count(v.id)::int                                                                  as receipts,
      round(coalesce(sum(v.rev_val), 0))                                                as revenue,
      round(coalesce(sum(v.gross_val), 0))                                              as revenue_gross,
      round(coalesce(sum(v.disc_pos), 0))                                               as discount_amount,
      round(coalesce(sum(v.gross_val + v.disc_pos), 0))                                 as face_value,
      coalesce((select count(*)::int from storno_events se where se.internal_cat = c.cat), 0) as storno_count
    from (values
      (1, 'comp_repi'),
      (2, 'points_pont'),
      (3, 'staff_meal'),
      (4, 'waste_selejt'),
      (5, 'personal_tab')
    ) as c(ord, cat)
    left join valid_rc v on v.internal_cat = c.cat
    group by c.ord, c.cat
    order by c.ord
  ),
  hourly_valid as (
    select
      v.close_hour                                                                      as hour,
      count(*)::int                                                                     as receipts,
      coalesce(sum(v.gross_val), 0)                                                     as gross,
      count(*) filter (where v.disc_pos > 0)::int                                       as discount_count,
      count(*) filter (where v.is_large_disc)::int                                      as large_discount_count,
      coalesce(sum(v.disc_pos), 0)                                                      as discount_amount
    from valid_rc v
    where not v.is_internal
    group by v.close_hour
  ),
  hourly_storno as (
    select
      se.close_hour                                                                     as hour,
      count(*)::int                                                                     as storno_count,
      coalesce(sum(se.orig_rev), 0)                                                     as storno_amount
    from storno_events se
    where not se.is_internal
    group by se.close_hour
  ),
  hourly_all as (
    select
      h.hour,
      coalesce(hv.receipts, 0)                                                          as receipts,
      coalesce(hs.storno_count, 0)                                                      as storno_count,
      round(coalesce(hs.storno_amount, 0))                                              as storno_amount,
      case when (coalesce(hv.receipts, 0) + coalesce(hs.storno_count, 0)) > 0
           then round(coalesce(hs.storno_count, 0)::numeric
                / (coalesce(hv.receipts, 0) + coalesce(hs.storno_count, 0)) * 100, 2)
      end                                                                               as storno_rate,
      coalesce(hv.discount_count, 0)                                                    as discount_count,
      coalesce(hv.large_discount_count, 0)                                              as large_discount_count,
      round(coalesce(hv.discount_amount, 0))                                            as discount_amount,
      case when coalesce(hv.receipts, 0) > 0
           then round(coalesce(hv.discount_count, 0)::numeric / hv.receipts * 100, 2)
      end                                                                               as discount_rate,
      case when (coalesce(hv.gross, 0) + coalesce(hv.discount_amount, 0)) > 0
           then round(coalesce(hv.discount_amount, 0)
                / (coalesce(hv.gross, 0) + coalesce(hv.discount_amount, 0)) * 100, 2)
      end                                                                               as discount_value_rate,
      (coalesce(hv.receipts, 0) < v_min_sample)                                         as low_sample
    from (select hour from hourly_valid union select hour from hourly_storno) h
    left join hourly_valid hv on hv.hour = h.hour
    left join hourly_storno hs on hs.hour = h.hour
    order by h.hour
  ),
  agg_valid as (
    select
      count(*)::int                                                                     as total_receipts,
      round(coalesce(sum(rev_val), 0))                                                  as total_revenue,
      round(coalesce(sum(gross_val), 0))                                                as total_gross,
      count(*) filter (where not is_internal)::int                                      as reg_receipts,
      round(coalesce(sum(rev_val) filter (where not is_internal), 0))                   as reg_revenue,
      round(coalesce(sum(gross_val) filter (where not is_internal), 0))                 as reg_gross,
      count(*) filter (where is_internal)::int                                          as int_receipts,
      round(coalesce(sum(rev_val) filter (where is_internal), 0))                       as int_revenue,
      round(coalesce(sum(gross_val) filter (where is_internal), 0))                     as int_gross,
      round(coalesce(sum(disc_pos) filter (where is_internal), 0))                      as int_discount,
      coalesce(sum(guests) filter (where not is_internal and has_guests), 0)            as reg_guests,
      coalesce(sum(rev_val) filter (where not is_internal and has_guests), 0)           as reg_rev_wg,
      count(*) filter (where not is_internal and not has_guests)::int                   as missing_guests,
      count(*) filter (where not is_internal and disc_pos > 0)::int                     as reg_disc_rc,
      round(coalesce(sum(disc_pos) filter (where not is_internal), 0))                  as reg_disc_amt,
      count(*) filter (where is_large_disc)::int                                        as reg_large_disc_cnt,
      count(*) filter (where is_full_comp_reg)::int                                     as full_comp_reg_cnt,
      round(coalesce(sum(disc_pos) filter (where is_full_comp_reg), 0))                 as full_comp_reg_amt,
      count(*) filter (where not is_internal and tip_pos > 0)::int                      as tip_rc,
      round(coalesce(sum(tip_pos) filter (where not is_internal), 0))                   as tip_amt,
      count(*) filter (where not is_internal and sf_pos > 0)::int                       as sf_rc,
      round(coalesce(sum(sf_pos) filter (where not is_internal), 0))                    as sf_amt,
      count(*) filter (where has_neg_disc)::int                                         as neg_disc_rows
    from valid_rc
  ),
  agg_storno as (
    select
      count(*) filter (where is_paired)::int                                            as storno_pairs,
      count(*) filter (where not is_paired)::int                                        as storno_unpaired,
      count(*)::int                                                                     as storno_events,
      count(*) filter (where not is_internal)::int                                      as reg_storno_events,
      count(*) filter (where is_internal)::int                                          as int_storno_events,
      round(coalesce(sum(orig_rev) filter (where not is_internal), 0))                  as reg_storno_amt,
      round(coalesce(sum(orig_rev), 0))                                                 as all_storno_amt
    from storno_events
  ),
  staff_counts as (
    select
      count(*) filter (where not is_shared_account)::int as ind_cnt,
      count(*) filter (where is_shared_account)::int     as shared_cnt
    from staff_joined
  )
  select jsonb_build_object(
    'from', v_from,
    'to', v_to,
    'net', p_net,
    'latest_complete_date', v_latest,
    'restaurant_id', p_restaurant_id,
    'restaurant_name', v_rest_name,
    'meta', jsonb_build_object(
      'min_discount_ft', v_min_disc,
      'min_sample_receipts', v_min_sample,
      'all_shared_accounts', (sc.ind_cnt = 0 and sc.shared_cnt > 0),
      'individual_staff_count', sc.ind_cnt,
      'shared_account_count', sc.shared_cnt,
      'tip_recorded_receipts', av.tip_rc,
      'tip_recorded_pct', case when av.reg_receipts > 0
                               then round(av.tip_rc::numeric / av.reg_receipts * 100, 1)
                               else 0 end,
      'tip_low_coverage', (av.reg_receipts = 0 or (av.tip_rc::numeric / nullif(av.reg_receipts, 0) * 100) < 30),
      'service_fee_receipts', av.sf_rc,
      'service_fee_amount', av.sf_amt,
      'overview_storno_raw_rows', ars.raw_storno_rows,
      'unpaired_storno_count', ast.storno_unpaired,
      'negative_discount_rows', av.neg_disc_rows,
      'missing_guest_receipts', av.missing_guests
    ),
    'totals', jsonb_build_object(
      'receipts', av.total_receipts,
      'revenue', av.total_revenue,
      'revenue_gross', av.total_gross,
      'regular_receipts', av.reg_receipts,
      'regular_revenue', av.reg_revenue,
      'regular_gross', av.reg_gross,
      'internal_receipts', av.int_receipts,
      'internal_revenue', av.int_revenue,
      'internal_gross', av.int_gross,
      'internal_discount', av.int_discount,
      'guests', round(av.reg_guests),
      'avg_per_guest', case when av.reg_guests > 0 then round(av.reg_rev_wg / av.reg_guests) end,
      'storno_pairs', ast.storno_pairs,
      'storno_unpaired', ast.storno_unpaired,
      'storno_events', ast.storno_events,
      'regular_storno_events', ast.reg_storno_events,
      'internal_storno_events', ast.int_storno_events,
      'storno_amount', ast.all_storno_amt,
      'storno_amount_all', ast.all_storno_amt,
      -- Site-wide unified storno_rate matching analytics.overview():
      --   storno_events / (all_valid_receipts_incl_internal + storno_events) * 100
      'storno_rate', case when (av.total_receipts + ast.storno_events) > 0
                          then round(ast.storno_events::numeric / (av.total_receipts + ast.storno_events) * 100, 2)
                     end,
      'discount_receipts', av.reg_disc_rc,
      'discount_amount', av.reg_disc_amt,
      'discount_rate', case when (av.reg_gross + av.reg_disc_amt) > 0
                            then round(av.reg_disc_amt / (av.reg_gross + av.reg_disc_amt) * 100, 2)
                       end,
      'large_discount_count', av.reg_large_disc_cnt,
      'full_comp_regular_count', av.full_comp_reg_cnt,
      'full_comp_regular_amount', av.full_comp_reg_amt,
      'tip_amount', av.tip_amt,
      'tip_rate', case when av.reg_gross > 0 then round(av.tip_amt / av.reg_gross * 100, 2) end,
      'service_fee_amount', av.sf_amt
    ),
    'staff_rows', coalesce((
      select jsonb_agg(row_to_json(sr) order by sr.is_shared_account asc, sr.low_sample asc, sr.revenue desc, sr.receipts desc)
      from staff_joined sr
    ), '[]'::jsonb),
    'internal_buckets', coalesce((
      select jsonb_agg(row_to_json(ib))
      from internal_buckets ib
    ), '[]'::jsonb),
    'hourly', coalesce((
      select jsonb_agg(row_to_json(ha) order by ha.hour)
      from hourly_all ha
    ), '[]'::jsonb)
  )
  into v_result
  from agg_valid av
  cross join agg_storno ast
  cross join agg_raw_storno ars
  cross join staff_counts sc;

  return v_result;
end $$;

alter function analytics.staff_risk_summary(date, date, boolean, int, int, numeric, int) owner to postgres;
revoke all on function analytics.staff_risk_summary(date, date, boolean, int, int, numeric, int) from public, anon, authenticated, service_role;
grant execute on function analytics.staff_risk_summary(date, date, boolean, int, int, numeric, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 4. Update analytics.staff_risk_details() to consume analytics.v_storno_events and enforce
--    consistent GROSS (Bruttó / incl. VAT) basis across every row & both amount columns.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.staff_risk_details(
  p_from             date    default null,
  p_to               date    default null,
  p_net              boolean default true,
  p_days             int     default null,
  p_restaurant_id    int     default null,
  p_kind             text    default 'all',
  p_min_discount     numeric default 5000,
  p_include_internal boolean default false,
  p_limit            int     default 50,
  p_offset           int     default 0
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_allowed    int[];
  v_rest       int[];
  v_from       date;
  v_to         date;
  v_min_disc   numeric := greatest(coalesce(p_min_discount, 5000), 0);
  v_kind       text    := lower(coalesce(nullif(trim(p_kind), ''), 'all'));
  v_limit      int     := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_offset     int     := greatest(coalesce(p_offset, 0), 0);
  v_total      int;
  v_rows       jsonb;
begin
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

  if v_kind not in ('all', 'storno', 'large_discount', 'internal') then
    v_kind := 'all';
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 30, v_rest) w;

  if v_from is null or v_to is null or coalesce(array_length(v_rest, 1), 0) = 0 then
    return jsonb_build_object(
      'from', v_from, 'to', v_to, 'net', p_net, 'amount_basis', 'gross',
      'kind', v_kind, 'min_discount_ft', v_min_disc, 'total', 0,
      'limit', v_limit, 'offset', v_offset, 'has_more', false, 'rows', '[]'::jsonb
    );
  end if;

  with storno_rows as (
    select
      'storno'::text                                                                as event_type,
      case when se.is_paired then 'paired' else 'unpaired' end                      as sub_type,
      se.receipt_id,
      se.restaurant_id,
      se.business_date,
      se.opened_at,
      se.event_at,
      se.table_name,
      se.area,
      se.staff_name,
      se.storno_staff,
      se.rung_by,
      -- Consistent gross basis for whole-receipt stornos: original_amount === event_amount.
      round(se.detail_gross)                                                        as original_amount,
      round(se.detail_gross)                                                        as event_amount,
      round(se.orig_gross)                                                          as final_gross,
      null::numeric                                                                 as discount_pct,
      se.is_paired,
      se.internal_cat                                                               as internal_category,
      se.vip_label
    from analytics.v_storno_events se
    where v_kind in ('all', 'storno')
      and se.restaurant_id = any(v_rest)
      and se.business_date between v_from and v_to
  ),
  non_storno_raw as (
    select
      rc.restaurant_id,
      rc.id,
      date(timezone('Europe/Budapest', w.opened_at)) as business_date,
      rc.opened_at,
      rc.closed_at,
      coalesce(rc.total, 0)                          as total,
      coalesce(rc.discount, 0)                       as discount,
      rc.table_name,
      rc.area,
      coalesce(nullif(trim(rc.staff), ''), '')       as staff_name,
      coalesce(nullif(trim(rc.rung_by), ''), '')     as rung_by,
      rc.vip,
      rc.extra,
      analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) as internal_cat
    from fruitsys.receipts rc
    join fruitsys.workdays w
      on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
    where not rc.is_storno
      and v_kind in ('all', 'large_discount', 'internal')
      and rc.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
      and (
        rc.discount >= v_min_disc
        or (rc.total = 0 and rc.discount > 0)
        or (
          (v_kind = 'internal' or p_include_internal)
          and (
            coalesce(rc.extra->>'szemelyzet', '') = '1'
            or nullif(trim(coalesce(rc.vip, '')), '') is not null
            or nullif(trim(coalesce(rc.extra->>'vipszemely', '')), '') is not null
          )
        )
      )
  ),
  discount_rows as (
    select
      case when r.total = 0 and r.discount > 0 then 'full_discount' else 'large_discount' end as event_type,
      'regular'::text                                                               as sub_type,
      r.id                                                                          as receipt_id,
      r.restaurant_id,
      r.business_date,
      r.opened_at,
      r.closed_at                                                                   as event_at,
      r.table_name,
      r.area,
      r.staff_name,
      null::text                                                                    as storno_staff,
      r.rung_by,
      round(r.total + r.discount)                                                   as original_amount,
      round(r.discount)                                                             as event_amount,
      round(r.total)                                                                as final_gross,
      case when (r.total + r.discount) > 0
           then round(r.discount / (r.total + r.discount) * 100, 1) end             as discount_pct,
      null::boolean                                                                 as is_paired,
      null::text                                                                    as internal_category,
      null::text                                                                    as vip_label
    from non_storno_raw r
    where r.internal_cat is null
      and (r.discount >= v_min_disc or (r.total = 0 and r.discount > 0))
      and v_kind in ('all', 'large_discount')
  ),
  internal_rows as (
    select
      'internal'::text                                                              as event_type,
      r.internal_cat                                                                as sub_type,
      r.id                                                                          as receipt_id,
      r.restaurant_id,
      r.business_date,
      r.opened_at,
      r.closed_at                                                                   as event_at,
      r.table_name,
      r.area,
      r.staff_name,
      null::text                                                                    as storno_staff,
      r.rung_by,
      round(r.total + greatest(r.discount, 0))                                      as original_amount,
      round(greatest(r.discount, 0))                                                as event_amount,
      round(r.total)                                                                as final_gross,
      case when (r.total + greatest(r.discount, 0)) > 0
           then round(greatest(r.discount, 0) / (r.total + greatest(r.discount, 0)) * 100, 1) end as discount_pct,
      null::boolean                                                                 as is_paired,
      r.internal_cat                                                                as internal_category,
      nullif(trim(coalesce(nullif(trim(r.vip), ''), nullif(trim(r.extra->>'vipszemely'), ''), '')), '') as vip_label
    from non_storno_raw r
    where r.internal_cat is not null
      and (v_kind = 'internal' or (v_kind = 'all' and p_include_internal))
  ),
  unioned as (
    select * from storno_rows
    union all
    select * from discount_rows
    union all
    select * from internal_rows
  ),
  enriched as (
    select
      u.event_type,
      u.sub_type,
      u.receipt_id,
      u.restaurant_id,
      coalesce(mr.restaurant_name, 'Store #' || u.restaurant_id::text) as restaurant_name,
      u.business_date,
      u.opened_at,
      u.event_at,
      u.table_name,
      u.area,
      u.staff_name,
      analytics._is_shared_pos_account(u.staff_name)                   as is_shared_account,
      u.storno_staff,
      u.rung_by,
      u.original_amount,
      u.event_amount,
      u.final_gross,
      u.discount_pct,
      u.is_paired,
      u.internal_category,
      u.vip_label
    from unioned u
    left join sync_ops.map_restaurants mr on mr.fruitsys_restaurant_id = u.restaurant_id
  ),
  counted as (
    select count(*)::int as cnt from enriched
  ),
  paged as (
    select *
    from enriched
    order by event_at desc nulls last, receipt_id desc
    limit v_limit offset v_offset
  )
  select
    c.cnt,
    coalesce((select jsonb_agg(row_to_json(p)) from paged p), '[]'::jsonb)
  into v_total, v_rows
  from counted c;

  return jsonb_build_object(
    'from', v_from,
    'to', v_to,
    'net', p_net,
    'amount_basis', 'gross',
    'kind', v_kind,
    'min_discount_ft', v_min_disc,
    'total', coalesce(v_total, 0),
    'limit', v_limit,
    'offset', v_offset,
    'has_more', (v_offset + jsonb_array_length(coalesce(v_rows, '[]'::jsonb))) < coalesce(v_total, 0),
    'rows', coalesce(v_rows, '[]'::jsonb)
  );
end $$;

alter function analytics.staff_risk_details(date, date, boolean, int, int, text, numeric, boolean, int, int) owner to postgres;
revoke all on function analytics.staff_risk_details(date, date, boolean, int, int, text, numeric, boolean, int, int) from public, anon, authenticated, service_role;
grant execute on function analytics.staff_risk_details(date, date, boolean, int, int, text, numeric, boolean, int, int) to authenticated;
