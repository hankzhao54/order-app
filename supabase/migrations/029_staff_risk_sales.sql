-- ================================================================================================
-- 029_staff_risk_sales.sql
-- Stornos, Discounts, Complimentary/Internal Tabs & Staff/POS-Account Ranking for Business Overview.
--
-- Data facts verified read-only against live VPS fruitsys.receipts (241,723 rows, 2023-09..2026-12):
--   * Storno pairing: 4,690 is_storno=true rows = 2,332 positive + 2,332 negative + 26 zero-total
--     (11 zero-total pairs with opposite discounts + 2 zero-total zero-discount pairs) = 2,345
--     exact pairs (0 unpaired in production). Paired on (restaurant_id, workday_id, opened_at,
--     coalesce(table_name,''), abs(total), pair_seq); unpaired rows are counted separately.
--     Note: existing analytics.mv_sales_daily counts every is_storno=true row (2 per pair); this
--     migration leaves mv_sales_daily and Overview untouched and reports exact paired events.
--   * POS logins (staff / rung_by): across all 4 stores, FruitSys currently uses 5 generic shared
--     role/system accounts (Üzletvezető, Manager, Employe, Dolgozó, Fruitsys) rather than per-person
--     logins. Shared accounts are explicitly flagged and separated from individual staff rows; if
--     per-employee logins are introduced in FruitSys later, they automatically rank as individuals.
--   * Discounts: positive numeric, gross (incl. VAT), already deducted from total (verified against
--     receipt_lines where Kedvezmény/Discount is a negative line and sum(line_total) = total).
--     263 legacy pre-90d rows had negative rounding adjustments (-1..-1,592 Ft); discount metrics
--     aggregate discount > 0 and compute rate on gross basis: discount / (gross + discount).
--     Default large-discount threshold = 5,000 Ft (excludes routine ~1,400-1,700 Ft delivery promos;
--     90d p95 delivery discount = 1,700 Ft) plus all 100% regular-table discounts (total=0, disc>0).
--   * Internal / house tabs: identified store-agnostically by extra->>'szemelyzet' = '1' OR
--     non-empty vip OR non-empty extra->>'vipszemely' (covers both regular dining areas 'Haz' and
--     '101Bistro' without excluding normal dining receipts). Partitioned mutually exclusively into:
--     comp_repi (REPI), points_pont (Pont), staff_meal (Személyzeti), waste_selejt (Selejt), and
--     personal_tab (owner/personal monthly tabs). Excluded from staff regular sales, avg per guest,
--     and hourly service distribution, and reported in reconciliation rows so Regular + Internal =
--     Overview totals.
--   * Tips & service fee: 90d tip entry coverage is ~11% overall (0.03% at 101 Bistro where 12.5%
--     service fee covers 61.2% of receipts); low tip coverage is surfaced in meta for UI notice.
--   * Does NOT modify analytics.refresh_all() or any fruitsys.* table/view (0s added refresh cost,
--     no conflict with PR #27 / migration 028).
--
-- Ownership & grants:
--   * All functions owned by `postgres` (never supabase_admin).
--   * Helper functions revoked from public, anon, authenticated, service_role.
--   * Public RPCs granted EXECUTE to `authenticated` ONLY and enforce role & store scoping via
--     analytics.scope_restaurants() (rejecting unauthorized roles & cross-store requests: 42501).
--
-- Apply as supabase_admin, single transaction, with lock_timeout; reload PostgREST afterwards:
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/029_staff_risk_sales.sql
--   docker exec order-app-db psql -U supabase_admin -d postgres -c "notify pgrst, 'reload schema'"
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Internal immutable helpers (owned by postgres, not directly callable by API clients)
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._is_shared_pos_account(p_staff text)
returns boolean
language sql immutable
as $$
  select
    case
      when nullif(trim(coalesce(p_staff, '')), '') is null then true
      when lower(trim(p_staff)) in (
        'üzletvezető', 'uzletvezeto',
        'manager', 'employe', 'employee',
        'dolgozó', 'dolgozo',
        'fruitsys', 'admin',
        'pult', 'kassza', 'pénztár', 'penztar',
        'pos', 'rendszer', 'system',
        'wolt', 'foodora', 'delivery', 'futár', 'futar',
        'konyha', 'kitchen',
        'pincér', 'pincer', 'waiter',
        'staff', 'user', 'test', 'teszt'
      ) then true
      when lower(trim(p_staff)) ~ '^(kassza|pult|penztar|pénztár|pos|admin|fruitsys|wolt|foodora|terminal)([ _#-]?[0-9]+)?$'
        then true
      else false
    end;
$$;

alter function analytics._is_shared_pos_account(text) owner to postgres;
revoke all on function analytics._is_shared_pos_account(text) from public, anon, authenticated, service_role;

create or replace function analytics._classify_internal_tab(
  p_vip   text,
  p_extra jsonb,
  p_table text
)
returns text
language sql immutable
as $$
  select
    case
      when coalesce(p_extra->>'szemelyzet', '') = '1'
        or nullif(trim(coalesce(p_vip, '')), '') is not null
        or nullif(trim(coalesce(p_extra->>'vipszemely', '')), '') is not null
      then
        case
          when lower(coalesce(
            nullif(trim(p_vip), ''),
            nullif(trim(p_extra->>'vipszemely'), ''),
            nullif(trim(p_table), ''),
            ''
          )) ~ 'repi' then 'comp_repi'
          when lower(coalesce(
            nullif(trim(p_vip), ''),
            nullif(trim(p_extra->>'vipszemely'), ''),
            nullif(trim(p_table), ''),
            ''
          )) ~ 'pont' then 'points_pont'
          when lower(coalesce(
            nullif(trim(p_vip), ''),
            nullif(trim(p_extra->>'vipszemely'), ''),
            nullif(trim(p_table), ''),
            ''
          )) ~ 'szem[eé]lyz' then 'staff_meal'
          when lower(coalesce(
            nullif(trim(p_vip), ''),
            nullif(trim(p_extra->>'vipszemely'), ''),
            nullif(trim(p_table), ''),
            ''
          )) ~ 'selejt' then 'waste_selejt'
          else 'personal_tab'
        end
      else null
    end;
$$;

alter function analytics._classify_internal_tab(text, jsonb, text) owner to postgres;
revoke all on function analytics._classify_internal_tab(text, jsonb, text) from public, anon, authenticated, service_role;

create or replace function analytics._receipt_net(
  p_total numeric,
  p_extra jsonb
)
returns numeric
language sql immutable
as $$
  select
    case
      when p_total is null or p_total = 0 then 0::numeric
      else coalesce(nullif((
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
        from jsonb_each_text(coalesce(p_extra, '{}'::jsonb)) e
        where e.key like 'afa%'
          and pg_input_is_valid(e.value, 'numeric')
          and (
            pg_input_is_valid(split_part(e.key, '_', 3), 'numeric')
            or substring(e.key from '_(\d+)$') is not null
          )
      ), 0), p_total / 1.27)
    end;
$$;

alter function analytics._receipt_net(numeric, jsonb) owner to postgres;
revoke all on function analytics._receipt_net(numeric, jsonb) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Public RPC: analytics.staff_risk_summary()
--    Returns KPI totals (reconciled to Overview), staff/POS-account ranking rows, mutually
--    exclusive internal house-tab buckets, and Budapest closing-hour storno & discount rates.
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
        'receipts', 0, 'revenue', 0, 'revenue_gross', 0, 'revenue_net', 0,
        'regular_receipts', 0, 'regular_revenue', 0, 'regular_gross', 0,
        'internal_receipts', 0, 'internal_revenue', 0, 'internal_gross', 0, 'internal_discount', 0,
        'guests', 0, 'avg_per_guest', null,
        'storno_pairs', 0, 'storno_unpaired', 0, 'storno_events', 0,
        'regular_storno_events', 0, 'internal_storno_events', 0,
        'storno_amount', 0, 'storno_rate', null,
        'discount_receipts', 0, 'discount_amount', 0, 'discount_rate', null,
        'large_discount_count', 0, 'full_comp_regular_count', 0, 'full_comp_regular_amount', 0,
        'tip_amount', 0, 'tip_rate', null, 'service_fee_amount', 0
      ),
      'staff_rows', '[]'::jsonb,
      'internal_buckets', '[]'::jsonb,
      'hourly', '[]'::jsonb
    );
  end if;

  with win_raw as (
    select
      rc.restaurant_id,
      rc.id,
      rc.workday_id,
      date(timezone('Europe/Budapest', w.opened_at)) as business_date,
      rc.opened_at,
      rc.closed_at,
      coalesce(rc.total, 0)                          as total,
      coalesce(rc.discount, 0)                       as discount,
      coalesce(rc.service_fee, 0)                    as service_fee,
      coalesce(rc.tip, 0)                            as tip,
      rc.table_name,
      rc.guests,
      coalesce(nullif(trim(rc.staff), ''), '')       as staff_name,
      rc.is_storno,
      rc.vip,
      rc.extra,
      analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) as internal_cat
    from fruitsys.receipts rc
    join fruitsys.workdays w
      on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
    where rc.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
  ),
  valid_rc as (
    select
      r.restaurant_id,
      r.id,
      r.business_date,
      r.closed_at,
      extract(hour from timezone('Europe/Budapest', r.closed_at))::int as close_hour,
      r.total                                                          as gross_val,
      case when p_net then analytics._receipt_net(r.total, r.extra)
           else r.total end                                            as rev_val,
      case when p_net then analytics._receipt_net(r.total, r.extra)
           else null::numeric end                                      as net_val,
      greatest(r.discount, 0)                                          as disc_pos,
      (r.discount < 0)                                                 as has_neg_disc,
      greatest(r.service_fee, 0)                                       as sf_pos,
      greatest(r.tip, 0)                                               as tip_pos,
      r.guests,
      (r.guests is not null and r.guests > 0)                          as has_guests,
      r.staff_name,
      r.internal_cat,
      (r.internal_cat is not null)                                     as is_internal,
      (r.internal_cat is null and (greatest(r.discount, 0) >= v_min_disc or (r.total = 0 and r.discount > 0))) as is_large_disc,
      (r.internal_cat is null and r.total = 0 and r.discount > 0)      as is_full_comp_reg
    from win_raw r
    where not r.is_storno
  ),
  -- Exact storno pairing: positive/original leg matched to negative/reversal leg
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
    from win_raw r
    where r.is_storno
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
  ),
  storno_events as (
    select
      coalesce(p.restaurant_id, n.restaurant_id)                     as restaurant_id,
      coalesce(p.staff_name, n.staff_name, '')                       as staff_name,
      coalesce(p.internal_cat, n.internal_cat)                       as internal_cat,
      (coalesce(p.internal_cat, n.internal_cat) is not null)         as is_internal,
      (p.id is not null and n.id is not null)                        as is_paired,
      coalesce(p.total, abs(n.total))                                as orig_gross,
      case
        when not p_net then coalesce(p.total, abs(n.total))
        when p.id is not null then analytics._receipt_net(p.total, p.extra)
        else abs(analytics._receipt_net(n.total, n.extra))
      end                                                            as orig_rev,
      extract(hour from timezone('Europe/Budapest', coalesce(n.closed_at, p.closed_at)))::int as close_hour
    from storno_pos p
    full outer join storno_neg n
      on p.restaurant_id = n.restaurant_id
     and p.workday_id    = n.workday_id
     and p.opened_at     = n.opened_at
     and coalesce(p.table_name, '') = coalesce(n.table_name, '')
     and abs(p.total)    = abs(n.total)
     and p.pair_seq      = n.pair_seq
  ),
  -- Per-(restaurant_id, staff_name) aggregation:
  --   * Regular metrics (receipts, revenue, avg_per_guest, discount, tip, storno) use is_internal = false ONLY.
  --   * Internal counts/waived amounts (comp/points/staff_meal/other) are also shown per POS account for visibility,
  --     while internal receipts & paid revenue stay in internal_buckets so nothing is double-counted.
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
  agg_raw_storno as (
    select count(*) filter (where is_storno)::int as raw_storno_rows from win_raw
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
      'storno_amount', ast.reg_storno_amt,
      'storno_amount_all', ast.all_storno_amt,
      'storno_rate', case when (av.reg_receipts + ast.reg_storno_events) > 0
                          then round(ast.reg_storno_events::numeric / (av.reg_receipts + ast.reg_storno_events) * 100, 2)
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
-- 3. Public RPC: analytics.staff_risk_details()
--    Backend-paginated detail list of stornos (1 row per paired event; unpaired tagged separately),
--    large / 100% regular discounts, and (optionally) internal house tabs.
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
      'from', v_from, 'to', v_to, 'net', p_net, 'kind', v_kind,
      'min_discount_ft', v_min_disc, 'total', 0, 'limit', v_limit,
      'offset', v_offset, 'has_more', false, 'rows', '[]'::jsonb
    );
  end if;

  with win_raw as (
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
      rc.is_storno,
      rc.vip,
      rc.extra,
      analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) as internal_cat
    from fruitsys.receipts rc
    join fruitsys.workdays w
      on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
    where rc.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
      and (
        rc.is_storno
        or rc.discount >= v_min_disc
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
    from win_raw r
    where r.is_storno
      and v_kind in ('all', 'storno')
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
  ),
  storno_rows as (
    select
      'storno'::text                                                                as event_type,
      case when p.id is not null and n.id is not null then 'paired' else 'unpaired' end as sub_type,
      coalesce(p.id, n.id)                                                          as receipt_id,
      coalesce(p.restaurant_id, n.restaurant_id)                                    as restaurant_id,
      coalesce(p.business_date, n.business_date)                                    as business_date,
      coalesce(p.opened_at, n.opened_at)                                            as opened_at,
      coalesce(n.closed_at, p.closed_at)                                            as event_at,
      coalesce(p.table_name, n.table_name)                                          as table_name,
      coalesce(p.area, n.area)                                                      as area,
      coalesce(p.staff_name, n.staff_name, '')                                      as staff_name,
      case when n.staff_name is not null and n.staff_name <> ''
                and n.staff_name is distinct from coalesce(p.staff_name, '')
           then n.staff_name end                                                    as storno_staff,
      coalesce(p.rung_by, n.rung_by, '')                                            as rung_by,
      round(coalesce(p.total, abs(n.total)) + coalesce(greatest(p.discount, 0), greatest(-n.discount, 0), 0)) as original_amount,
      round(case
        when not p_net then coalesce(p.total, abs(n.total))
        when p.id is not null then analytics._receipt_net(p.total, p.extra)
        else abs(analytics._receipt_net(n.total, n.extra))
      end)                                                                          as event_amount,
      round(coalesce(p.total, abs(n.total)))                                        as final_gross,
      null::numeric                                                                 as discount_pct,
      (p.id is not null and n.id is not null)                                       as is_paired,
      coalesce(p.internal_cat, n.internal_cat)                                      as internal_category,
      nullif(trim(coalesce(
        nullif(trim(p.vip), ''), nullif(trim(p.extra->>'vipszemely'), ''),
        nullif(trim(n.vip), ''), nullif(trim(n.extra->>'vipszemely'), ''), ''
      )), '')                                                                       as vip_label
    from storno_pos p
    full outer join storno_neg n
      on p.restaurant_id = n.restaurant_id
     and p.workday_id    = n.workday_id
     and p.opened_at     = n.opened_at
     and coalesce(p.table_name, '') = coalesce(n.table_name, '')
     and abs(p.total)    = abs(n.total)
     and p.pair_seq      = n.pair_seq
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
    from win_raw r
    where not r.is_storno
      and r.internal_cat is null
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
    from win_raw r
    where not r.is_storno
      and r.internal_cat is not null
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
