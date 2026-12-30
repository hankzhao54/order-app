-- ================================================================================================
-- Tests for migration 028_weekday_hour_heatmap.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Meal-period boundaries (10:59, 11:00, 14:59, 15:00, 17:29, 17:30, 23:59) + exact sum
--       invariant (lunch + afternoon + dinner + other = totals for revenue, receipts, guests)
--       in both Nettó and Bruttó.
--   T2: DST transition days (2026-03-29 spring-forward, 2026-10-25 fall-back) + cross-midnight
--       receipts (00:30, 01:15 belonging to previous evening workday) + folded sparse hours
--       keeping 100% of revenue without widening the core matrix.
--   T3: Storno pair exclusion (positive + negative both is_storno=true), missing/null guests
--       (avg_check uses all receipts; rev_per_guest uses only receipts with guests > 0),
--       zero-operating-day exclusion & null display (not 0), low_sample (<2 days) flag, and
--       multi-store group averaging (sum of per-store open-day averages, never divided by store count).
--   T4: Independent SQL reconciliation directly from fruitsys.receipts across 3 windows (1d, 30d,
--       90d) x (2 individual stores + Group) in both Nettó and Bruttó.
--   T5: Backend role & cross-store security (admin, finance_audit, store_manager own vs cross-store
--       rejected 42501, unauthorized roles rejected 42501, anon/public revoked, postgres ownership,
--       mv_sales_slot_daily locked down, fruitsys_sync grants intact).
-- ================================================================================================

begin;

do $body$
declare
  u_admin    uuid := gen_random_uuid();
  u_sm       uuid := gen_random_uuid();  -- store_manager @ Bistro (restaurant_id = 3)
  u_fin      uuid := gen_random_uuid();  -- finance_audit (group read-only)
  u_ord      uuid := gen_random_uuid();  -- restaurant_orderer (denied)
  u_kit      uuid := gen_random_uuid();  -- kitchen_staff (denied)
  loc_bistro uuid;
  v_res      jsonb;
  v_p        jsonb;
  v_cell     jsonb;
  v_wd       jsonb;
  v_sum_rev  numeric;
  v_sum_rc   bigint;
  v_sum_g    numeric;
  v_dir_rev  numeric;
  v_dir_rc   bigint;
  v_dir_g    numeric;
  v_dir_ac   numeric;
  v_dir_rpg  numeric;
  v_ov       jsonb;
  v_anchor   date;
  v_from     date;
  v_to       date;
  v_d        int;
  v_rid      int;
  v_net_flag boolean;
  v_owner    text;
  v_role_uid text;
  v_allowed  int[];
begin
  -- Locate Bistro's ordering.location_id (warehouse 2 -> restaurant 3)
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;
  if loc_bistro is null then
    raise exception 'Test setup requires Bistro (warehouse 2) mapped in sync_ops.map_locations';
  end if;

  insert into auth.users (id, email) values
    (u_admin, 'hm028-admin@test.local'),
    (u_sm,    'hm028-sm@test.local'),
    (u_fin,   'hm028-fin@test.local'),
    (u_ord,   'hm028-ord@test.local'),
    (u_kit,   'hm028-kit@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_sm,    'store_manager',      loc_bistro, true),
    (u_fin,   'finance_audit',      null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true),
    (u_kit,   'kitchen_staff',      null,       true);

  -- Impersonate admin for T1..T4
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  -- ==============================================================================================
  -- T1: Synthetic meal-period boundaries (10:59, 11:00, 14:59, 15:00, 17:29, 17:30, 23:59)
  --     Use isolated synthetic dates in 2020-01 (no real receipts exist before 2023-09).
  -- ==============================================================================================
  -- 2020-01-06 is Monday (ISO dow = 1)
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (3, 9900001, '2020-01-06 09:00:00+01'::timestamptz, '2020-01-07 01:00:00+01'::timestamptz);

  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, vendegszam, storno, extra)
  values
    -- other (< 11:00): 10:59 -> 1,000 Ft gross (27% VAT -> 787.40 net)
    (3, 99000101, 9900001, '2020-01-06 11:05:00', '2020-01-06 10:59:00', 1000, 1, false, '{"afa1_0_27":"1000"}'::jsonb),
    -- lunch [11:00, 15:00): 11:00 -> 2,000 Ft, 14:59 -> 3,000 Ft (total 5,000 Ft, 5 guests)
    (3, 99000102, 9900001, '2020-01-06 11:40:00', '2020-01-06 11:00:00', 2000, 2, false, '{"afa1_0_27":"2000"}'::jsonb),
    (3, 99000103, 9900001, '2020-01-06 15:20:00', '2020-01-06 14:59:00', 3000, 3, false, '{"afa1_0_27":"3000"}'::jsonb),
    -- afternoon [15:00, 17:30): 15:00 -> 4,000 Ft, 17:29 -> 5,000 Ft (total 9,000 Ft, 4 guests)
    (3, 99000104, 9900001, '2020-01-06 15:30:00', '2020-01-06 15:00:00', 4000, 2, false, '{"afa1_0_27":"4000"}'::jsonb),
    (3, 99000105, 9900001, '2020-01-06 17:50:00', '2020-01-06 17:29:00', 5000, 2, false, '{"afa1_0_27":"5000"}'::jsonb),
    -- dinner [17:30, 24:00): 17:30 -> 6,000 Ft, 23:59 -> 7,000 Ft (total 13,000 Ft, 6 guests)
    (3, 99000106, 9900001, '2020-01-06 18:10:00', '2020-01-06 17:30:00', 6000, 4, false, '{"afa1_0_27":"6000"}'::jsonb),
    (3, 99000107, 9900001, '2020-01-07 00:15:00', '2020-01-06 23:59:00', 7000, 2, false, '{"afa1_0_27":"7000"}'::jsonb);

  refresh materialized view analytics.mv_sales_slot_daily;

  -- Check Bruttó (p_net = false)
  v_res := analytics.weekday_hour_heatmap(
    p_from => '2020-01-06', p_to => '2020-01-06', p_net => false, p_restaurant_id => 3
  );
  if (v_res->'totals'->>'revenue')::numeric <> 28000 or (v_res->'totals'->>'receipts')::int <> 7 then
    raise exception 'T1 FAIL (gross): totals=% expected rev=28000 rc=7', v_res->'totals';
  end if;

  select sum((e->>'revenue')::numeric), sum((e->>'receipts')::bigint), sum((e->>'guests')::numeric)
    into v_sum_rev, v_sum_rc, v_sum_g
  from jsonb_array_elements(v_res->'meal_periods') e;

  if v_sum_rev <> 28000 or v_sum_rc <> 7 or v_sum_g <> 16 then
    raise exception 'T1 FAIL (gross): meal_period sums rev=% rc=% g=% <> totals', v_sum_rev, v_sum_rc, v_sum_g;
  end if;

  for v_p in select elem from jsonb_array_elements(v_res->'meal_periods') elem loop
    if v_p->>'period' = 'other'     and ((v_p->>'revenue')::numeric <> 1000  or (v_p->>'receipts')::int <> 1) then raise exception 'T1 FAIL other: %', v_p; end if;
    if v_p->>'period' = 'lunch'     and ((v_p->>'revenue')::numeric <> 5000  or (v_p->>'receipts')::int <> 2) then raise exception 'T1 FAIL lunch: %', v_p; end if;
    if v_p->>'period' = 'afternoon' and ((v_p->>'revenue')::numeric <> 9000  or (v_p->>'receipts')::int <> 2) then raise exception 'T1 FAIL afternoon: %', v_p; end if;
    if v_p->>'period' = 'dinner'    and ((v_p->>'revenue')::numeric <> 13000 or (v_p->>'receipts')::int <> 2) then raise exception 'T1 FAIL dinner: %', v_p; end if;
  end loop;

  -- Check Nettó (p_net = true): exact largest-remainder sum invariant even with fractional VAT
  v_res := analytics.weekday_hour_heatmap(
    p_from => '2020-01-06', p_to => '2020-01-06', p_net => true, p_restaurant_id => 3
  );
  select sum((e->>'revenue')::numeric), sum((e->>'receipts')::bigint), sum((e->>'guests')::numeric)
    into v_sum_rev, v_sum_rc, v_sum_g
  from jsonb_array_elements(v_res->'meal_periods') e;

  if v_sum_rev <> (v_res->'totals'->>'revenue')::numeric
     or v_sum_rc <> (v_res->'totals'->>'receipts')::bigint
     or v_sum_g <> (v_res->'totals'->>'guests')::numeric then
    raise exception 'T1 FAIL (net): meal_period sums (%/%/%) <> totals (%/%/%)',
      v_sum_rev, v_sum_rc, v_sum_g,
      v_res->'totals'->>'revenue', v_res->'totals'->>'receipts', v_res->'totals'->>'guests';
  end if;
  raise notice 'T1 PASS: meal-period boundaries (10:59/11:00/14:59/15:00/17:29/17:30/23:59) & exact sum invariant';

  -- ==============================================================================================
  -- T2: DST transition days (2020-03-29 spring forward, 2020-10-25 fall back) + cross-midnight
  --     receipts + sparse hour folding (zero revenue lost)
  -- ==============================================================================================
  -- 2020-03-29 (Sun, spring-forward CET->CEST), 2020-10-25 (Sun, fall-back CEST->CET)
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (3, 9900002, '2020-03-29 10:00:00+02'::timestamptz, '2020-03-30 02:00:00+02'::timestamptz),
    (3, 9900003, '2020-10-25 10:00:00+01'::timestamptz, '2020-10-26 02:00:00+01'::timestamptz);

  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, vendegszam, storno, extra)
  values
    -- Spring-forward day (2020-03-29 Sunday): 12:30 lunch + cross-midnight 2020-03-30 01:15 (Monday hr 1)
    (3, 99000201, 9900002, '2020-03-29 13:00:00', '2020-03-29 12:30:00', 10000, 2, false, '{"afa1_0_5":"10000"}'::jsonb),
    (3, 99000202, 9900002, '2020-03-30 01:30:00', '2020-03-30 01:15:00',  4500, 1, false, '{"afa1_0_27":"4500"}'::jsonb),
    -- Fall-back day (2020-10-25 Sunday): 18:15 dinner + cross-midnight 2020-10-26 00:45 (Monday hr 0)
    (3, 99000203, 9900003, '2020-10-25 19:00:00', '2020-10-25 18:15:00', 12000, 3, false, '{"afa1_0_5":"12000"}'::jsonb),
    (3, 99000204, 9900003, '2020-10-26 01:05:00', '2020-10-26 00:45:00',  3500, 2, false, '{"afa1_0_27":"3500"}'::jsonb);

  -- Also add 120 normal 12:00..20:00 receipts on 2020-03-29 so total_rc >= 100 triggers sparse-hour folding
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, vendegszam, storno, extra)
  select 3, 99000300 + g, 9900002,
         '2020-03-29 12:30:00'::timestamp + ((g % 8) || ' hours')::interval,
         '2020-03-29 12:05:00'::timestamp + ((g % 8) || ' hours')::interval,
         1000, 1, false, '{"afa1_0_27":"1000"}'::jsonb
  from generate_series(1, 120) g;

  refresh materialized view analytics.mv_sales_slot_daily;

  v_res := analytics.weekday_hour_heatmap(
    p_from => '2020-03-29', p_to => '2020-10-25', p_net => false, p_restaurant_id => 3
  );

  -- Verify core hours are 12..19 (NOT widened down to 0 or 1!) and folded_hours contains 0 and 1
  if (v_res->'meta'->>'start_hour')::int <> 12 or (v_res->'meta'->>'end_hour')::int <> 19 then
    raise exception 'T2 FAIL: expected core hours 12..19, got %..%', v_res->'meta'->>'start_hour', v_res->'meta'->>'end_hour';
  end if;
  if (v_res->'meta'->>'folded_receipts')::int <> 2 or (v_res->'meta'->>'folded_revenue')::numeric <> 8000 then
    raise exception 'T2 FAIL: expected 2 folded cross-midnight receipts (8,000 Ft), got %', v_res->'meta';
  end if;
  if (v_res->'meta'->>'cross_day_receipts')::int <> 2 or (v_res->'meta'->>'cross_day_revenue')::numeric <> 8000 then
    raise exception 'T2 FAIL: expected cross_day_receipts=2 rev=8000, got %', v_res->'meta';
  end if;
  -- Verify total cells + other_cells revenue equals grand total (150,000 Ft)
  select
    coalesce((select sum((e->>'revenue_total')::numeric) from jsonb_array_elements(v_res->'cells') e where e->>'revenue_total' is not null), 0)
    + coalesce((select sum((e->>'revenue_total')::numeric) from jsonb_array_elements(v_res->'other_cells') e where e->>'revenue_total' is not null), 0)
  into v_sum_rev;
  if v_sum_rev <> 150000 or (v_res->'totals'->>'revenue')::numeric <> 150000 then
    raise exception 'T2 FAIL: cells+other_cells sum % <> grand total 150000', v_sum_rev;
  end if;
  raise notice 'T2 PASS: DST days, cross-midnight receipts, and sparse-hour folding preserve 100%% revenue';

  -- ==============================================================================================
  -- T3: Storno pair exclusion, missing guests (avg_check vs rev_per_guest), zero-operating-day
  --     exclusion, low_sample (<2 days), and multi-store group denominator (never / store_count)
  -- ==============================================================================================
  -- Window 2020-02-03 (Mon) .. 2020-02-16 (Sun) = 14 calendar days.
  -- Store 3 (Bistro) open on TWO Mondays (Feb 3 & Feb 10) and ONE Saturday (Feb 8); CLOSED all other days!
  -- Store 1 (Tigris) open on ONE Monday (Feb 3) ONLY (closed Feb 10 & closed Saturday)!
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (3, 9900010, '2020-02-03 10:00:00+01'::timestamptz, '2020-02-03 22:00:00+01'::timestamptz),
    (3, 9900011, '2020-02-10 10:00:00+01'::timestamptz, '2020-02-10 22:00:00+01'::timestamptz),
    (3, 9900012, '2020-02-08 10:00:00+01'::timestamptz, '2020-02-08 22:00:00+01'::timestamptz),
    (1, 9900013, '2020-02-03 10:00:00+01'::timestamptz, '2020-02-03 22:00:00+01'::timestamptz);

  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, vendegszam, storno, extra)
  values
    -- Bistro Mon Feb 3: 10,000 Ft (2 guests) + 6,000 Ft (NULL guests) + storno pair (+9999 / -9999)
    (3, 99000501, 9900010, '2020-02-03 12:30:00', '2020-02-03 12:15:00', 10000,    2, false, '{"afa1_0_27":"10000"}'::jsonb),
    (3, 99000502, 9900010, '2020-02-03 12:45:00', '2020-02-03 12:20:00',  6000, null, false, '{"afa1_0_27":"6000"}'::jsonb),
    (3, 99000503, 9900010, '2020-02-03 12:50:00', '2020-02-03 12:25:00',  9999,    2, true,  '{"afa1_0_27":"9999"}'::jsonb),
    (3, 99000504, 9900010, '2020-02-03 12:51:00', '2020-02-03 12:25:00', -9999,   -2, true,  '{"afa1_0_27":"-9999"}'::jsonb),
    -- Bistro Mon Feb 10: 14,000 Ft (4 guests) -> Bistro Mon total = 30,000 across 2 open Mondays => avg 15,000/day
    (3, 99000505, 9900011, '2020-02-10 12:30:00', '2020-02-10 12:10:00', 14000,    4, false, '{"afa1_0_27":"14000"}'::jsonb),
    -- Bistro Sat Feb 8: 20,000 Ft (5 guests) -> 1 open Saturday => low_sample = true, avg 20,000/day
    (3, 99000506, 9900012, '2020-02-08 19:00:00', '2020-02-08 18:30:00', 20000,    5, false, '{"afa1_0_27":"20000"}'::jsonb),
    -- Tigris Mon Feb 3: 40,000 Ft (8 guests) -> Tigris Mon total = 40,000 across 1 open Monday => avg 40,000/day
    (1, 99000507, 9900013, '2020-02-03 12:30:00', '2020-02-03 12:15:00', 40000,    8, false, '{"afa1_0_27":"40000"}'::jsonb);

  refresh materialized view analytics.mv_sales_slot_daily;

  -- 3a. Single store (Bistro): check missing guests, avg_check vs rev_per_guest, 0-open-day null, low_sample
  v_res := analytics.weekday_hour_heatmap(
    p_from => '2020-02-03', p_to => '2020-02-16', p_net => false, p_restaurant_id => 3
  );
  -- Totals: 4 non-storno receipts, 50,000 Ft gross, 11 guests, 1 missing-guest receipt (25.0%)
  -- avg_check = 50,000 / 4 = 12,500 Ft; rev_per_guest = (10,000 + 14,000 + 20,000) / 11 = 44,000 / 11 = 4,000 Ft!
  if (v_res->'totals'->>'revenue')::numeric <> 50000
     or (v_res->'totals'->>'receipts')::int <> 4
     or (v_res->'totals'->>'guests')::numeric <> 11
     or (v_res->'totals'->>'missing_guest_receipts')::int <> 1
     or (v_res->'totals'->>'missing_guest_pct')::numeric <> 25.0
     or (v_res->'totals'->>'avg_check')::numeric <> 12500
     or (v_res->'totals'->>'rev_per_guest')::numeric <> 4000 then
    raise exception 'T3a FAIL: Bistro totals mismatch: %', v_res->'totals';
  end if;

  -- Monday (dow=1): 2 open days, low_sample=false, avg=15,000; Tuesday (dow=2): 0 open days, has_data=false, avg=null;
  -- Saturday (dow=6): 1 open day, low_sample=true, avg=20,000
  for v_wd in select elem from jsonb_array_elements(v_res->'weekdays') elem loop
    if (v_wd->>'dow')::int = 1 then
      if (v_wd->>'open_days')::int <> 2 or (v_wd->>'low_sample')::boolean <> false or (v_wd->>'revenue_avg')::numeric <> 15000 then
        raise exception 'T3a FAIL Mon: %', v_wd;
      end if;
    elsif (v_wd->>'dow')::int = 2 then
      if (v_wd->>'open_days')::int <> 0 or (v_wd->>'has_data')::boolean <> false or v_wd->'revenue_avg' <> 'null'::jsonb then
        raise exception 'T3a FAIL Tue (zero operating days must be null, not 0): %', v_wd;
      end if;
    elsif (v_wd->>'dow')::int = 6 then
      if (v_wd->>'open_days')::int <> 1 or (v_wd->>'low_sample')::boolean <> true or (v_wd->>'revenue_avg')::numeric <> 20000 then
        raise exception 'T3a FAIL Sat: %', v_wd;
      end if;
    end if;
  end loop;

  -- 3b. Group view (Bistro + Tigris): Monday avg MUST be Bistro(30k/2 = 15k) + Tigris(40k/1 = 40k) = 55,000 Ft!
  --     (NOT 70k / 2 stores = 35k, and NOT 70k / 3 store-days = 23.3k!)
  v_res := analytics.weekday_hour_heatmap(
    p_from => '2020-02-03', p_to => '2020-02-16', p_net => false, p_restaurant_id => null
  );
  select elem into v_wd from jsonb_array_elements(v_res->'weekdays') elem where (elem->>'dow')::int = 1;
  if (v_wd->>'revenue_avg')::numeric <> 55000 then
    raise exception 'T3b FAIL: Group Monday avg = % (expected 55000 = Bistro 15000 + Tigris 40000)', v_wd->>'revenue_avg';
  end if;
  if (v_res->'workday_avg'->>'revenue_avg')::numeric <> 55000 or (v_res->'weekend_avg'->>'revenue_avg')::numeric <> 20000 then
    raise exception 'T3b FAIL: workday_avg=% weekend_avg=% (expected 55000 / 20000)',
      v_res->'workday_avg', v_res->'weekend_avg';
  end if;
  raise notice 'T3 PASS: storno exclusion, avg_check vs rev_per_guest, 0-open-day null, low_sample, multi-store group avg';

  -- ==============================================================================================
  -- T4: Independent SQL reconciliation directly from fruitsys.receipts across
  --     3 windows (1d, 30d, 90d) x (2 individual stores [1=Tigris, 3=Bistro] + Group [null])
  --     in BOTH Nettó (true) and Bruttó (false).
  -- ==============================================================================================
  v_anchor  := analytics.latest_complete_business_date(null);
  v_allowed := analytics.scope_restaurants();
  foreach v_d in array array[1, 30, 90] loop
    foreach v_rid in array array[null::int, 1, 3] loop
      foreach v_net_flag in array array[true, false] loop
        v_res := analytics.weekday_hour_heatmap(
          p_days => v_d, p_net => v_net_flag, p_restaurant_id => v_rid
        );
        v_from := (v_res->>'from')::date;
        v_to   := (v_res->>'to')::date;

        -- Direct independent recomputation straight from fruitsys.receipts + fruitsys.workdays
        with direct_r as (
          select
            rc.total,
            rc.guests,
            coalesce((
              select sum(e.value::numeric / (1 + (substring(e.key from '_(\d+)$'))::numeric / 100.0))
              from jsonb_each_text(rc.extra) e
              where e.key like 'afa%'
                and substring(e.key from '_(\d+)$') is not null
                and e.value ~ '^-?\d+(\.\d+)?$'
            ), 0) as net_calc
          from fruitsys.receipts rc
          join fruitsys.workdays w
            on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
          where not rc.is_storno
            and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
            and (v_rid is null and rc.restaurant_id = any(v_allowed)
                 or rc.restaurant_id = v_rid)
        ),
        calc_r as (
          select
            case when v_net_flag then (case when net_calc > 0 then net_calc else total / 1.27 end)
                 else total end as rev,
            guests,
            (guests is not null and guests > 0) as has_g
          from direct_r
        )
        select
          round(coalesce(sum(rev), 0)),
          count(*),
          round(coalesce(sum(guests) filter (where has_g), 0)),
          case when count(*) > 0 then round(sum(rev) / count(*)) end,
          case when coalesce(sum(guests) filter (where has_g), 0) > 0
               then round(sum(rev) filter (where has_g) / sum(guests) filter (where has_g)) end
        into v_dir_rev, v_dir_rc, v_dir_g, v_dir_ac, v_dir_rpg
        from calc_r;

        if (v_res->'totals'->>'revenue')::numeric is distinct from v_dir_rev
           or (v_res->'totals'->>'receipts')::bigint is distinct from v_dir_rc
           or (v_res->'totals'->>'guests')::numeric is distinct from v_dir_g
           or (v_res->'totals'->>'avg_check')::numeric is distinct from v_dir_ac
           or (v_res->'totals'->>'rev_per_guest')::numeric is distinct from v_dir_rpg then
          raise exception 'T4 FAIL (d=%, rid=%, net=%): rpc=% vs direct=(rev=%,rc=%,g=%,ac=%,rpg=%)',
            v_d, v_rid, v_net_flag, v_res->'totals', v_dir_rev, v_dir_rc, v_dir_g, v_dir_ac, v_dir_rpg;
        end if;

        -- Meal period exact sum invariant on live data
        select sum((e->>'revenue')::numeric), sum((e->>'receipts')::bigint), sum((e->>'guests')::numeric)
          into v_sum_rev, v_sum_rc, v_sum_g
        from jsonb_array_elements(v_res->'meal_periods') e;

        if v_sum_rev <> v_dir_rev or v_sum_rc <> v_dir_rc or v_sum_g <> v_dir_g then
          raise exception 'T4 FAIL meal_period sum (d=%, rid=%, net=%): (%/%/%) <> (%/%/%)',
            v_d, v_rid, v_net_flag, v_sum_rev, v_sum_rc, v_sum_g, v_dir_rev, v_dir_rc, v_dir_g;
        end if;

        -- Cross-check against analytics.overview() for Group (gross must match 0 Ft; net within <= 5 Ft daily-rounding)
        if v_rid is null then
          v_ov := analytics.overview(p_days => v_d, p_net => v_net_flag);
          if not v_net_flag and (v_ov->'kpis'->>'revenue')::numeric <> v_dir_rev then
            raise exception 'T4 FAIL overview gross mismatch (d=%): ov=% vs hm=%',
              v_d, v_ov->'kpis'->>'revenue', v_dir_rev;
          end if;
          if v_net_flag and abs((v_ov->'kpis'->>'revenue')::numeric - v_dir_rev) > 5 then
            raise exception 'T4 FAIL overview net mismatch >5 Ft (d=%): ov=% vs hm=%',
              v_d, v_ov->'kpis'->>'revenue', v_dir_rev;
          end if;
          if (v_ov->'kpis'->>'receipts')::bigint <> v_dir_rc then
            raise exception 'T4 FAIL overview receipts mismatch (d=%): ov=% vs hm=%',
              v_d, v_ov->'kpis'->>'receipts', v_dir_rc;
          end if;
        end if;
      end loop;
    end loop;
  end loop;
  raise notice 'T4 PASS: independent SQL reconciliation across 1d/30d/90d x (Group, Tigris, Bistro) x (Net, Gross)';

  -- ==============================================================================================
  -- T5: Role isolation, cross-store rejection, ownership, and privilege audit
  -- ==============================================================================================
  -- 5a. admin invalid restaurant_id -> 42501
  begin
    perform analytics.weekday_hour_heatmap(p_days => 7, p_restaurant_id => 999);
    raise exception 'T5a FAIL: admin invalid restaurant_id=999 did not raise 42501';
  exception when sqlstate '42501' then null; end;

  -- 5b. store_manager @ Bistro (3): own store & null succeed; Tigris (1) & Neo (2) raise 42501
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_sm, 'role', 'authenticated')::text, true);

  v_res := analytics.weekday_hour_heatmap(p_days => 30);
  if (v_res->'meta'->>'store_count')::int <> 1 or (v_res->'meta'->>'restaurant_name') <> '101 Bistro' then
    raise exception 'T5b FAIL: store_manager default scope unexpected: %', v_res->'meta';
  end if;
  v_res := analytics.weekday_hour_heatmap(p_days => 30, p_restaurant_id => 3);
  if (v_res->'meta'->>'store_count')::int <> 1 then
    raise exception 'T5b FAIL: store_manager own restaurant_id=3 failed';
  end if;

  begin
    perform analytics.weekday_hour_heatmap(p_days => 30, p_restaurant_id => 1);
    raise exception 'T5b FAIL: store_manager cross-store p_restaurant_id=1 did not raise 42501';
  exception when sqlstate '42501' then null; end;

  begin
    perform analytics.weekday_hour_heatmap(p_days => 30, p_restaurant_id => 2);
    raise exception 'T5b FAIL: store_manager cross-store p_restaurant_id=2 did not raise 42501';
  exception when sqlstate '42501' then null; end;

  -- 5c. finance_audit: group & single-store read succeeds
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  v_res := analytics.weekday_hour_heatmap(p_days => 30);
  if (v_res->'meta'->>'store_count')::int < 2 then
    raise exception 'T5c FAIL: finance_audit expected group store_count >= 2, got %', v_res->'meta'->>'store_count';
  end if;
  v_res := analytics.weekday_hour_heatmap(p_days => 30, p_restaurant_id => 1);
  if (v_res->'meta'->>'store_count')::int <> 1 then
    raise exception 'T5c FAIL: finance_audit single-store filter failed';
  end if;

  -- 5d. Unauthorized roles (restaurant_orderer, kitchen_staff) -> 42501
  foreach v_role_uid in array array[u_ord::text, u_kit::text] loop
    perform set_config('request.jwt.claim.sub', v_role_uid, true);
    perform set_config('request.jwt.claims', jsonb_build_object('sub', v_role_uid, 'role', 'authenticated')::text, true);
    begin
      perform analytics.weekday_hour_heatmap(p_days => 30);
      raise exception 'T5d FAIL: unauthorized role % not rejected with 42501', v_role_uid;
    exception when sqlstate '42501' then null; end;
  end loop;

  -- 5e. Ownership & privilege audit
  select pg_get_userbyid(relowner) into v_owner
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'analytics' and c.relname = 'mv_sales_slot_daily';
  if v_owner <> 'postgres' then
    raise exception 'T5e FAIL: mv_sales_slot_daily owner = % (expected postgres)', v_owner;
  end if;

  select pg_get_userbyid(p.proowner) into v_owner
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'analytics' and p.proname = 'weekday_hour_heatmap';
  if v_owner <> 'postgres' then
    raise exception 'T5e FAIL: weekday_hour_heatmap owner = % (expected postgres)', v_owner;
  end if;

  if has_function_privilege('anon', 'analytics.weekday_hour_heatmap(date,date,boolean,int,int)', 'execute') then
    raise exception 'T5e FAIL: anon has EXECUTE on weekday_hour_heatmap';
  end if;
  if not has_function_privilege('authenticated', 'analytics.weekday_hour_heatmap(date,date,boolean,int,int)', 'execute') then
    raise exception 'T5e FAIL: authenticated missing EXECUTE on weekday_hour_heatmap';
  end if;
  if has_table_privilege('anon', 'analytics.mv_sales_slot_daily', 'select')
     or has_table_privilege('authenticated', 'analytics.mv_sales_slot_daily', 'select') then
    raise exception 'T5e FAIL: anon/authenticated must not have SELECT on mv_sales_slot_daily';
  end if;
  if not has_table_privilege('fruitsys_sync', 'analytics.mv_sales_slot_daily', 'select') then
    raise exception 'T5e FAIL: fruitsys_sync missing SELECT on mv_sales_slot_daily';
  end if;
  if not has_function_privilege('fruitsys_sync', 'analytics.refresh_all()', 'execute') then
    raise exception 'T5e FAIL: fruitsys_sync missing EXECUTE on analytics.refresh_all()';
  end if;

  raise notice 'T5 PASS: role isolation, cross-store 42501, postgres ownership, and grants verified';
end $body$;

rollback;
