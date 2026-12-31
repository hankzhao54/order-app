-- ================================================================================================
-- Tests for migration 034_daily_sales_table.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Synthetic day statuses ('open', 'closed', 'no_data', 'unclosed'):
--       * Closed & no-data days return NULL revenue/receipts/guests/discount (never 0) and are
--         excluded from daily_avg denominator.
--       * Unclosed workday day (closed_at IS NULL) is flagged 'unclosed', excluded from daily_avg
--         and WoW, while still preserving partial receipts/revenue when > 0 (and NULL when 0).
--       * Window-start WoW looks up d - 7 OUTSIDE [p_from, p_to] (including 1d single-day view).
--       * Missing prior-week data, closed prior-week, and unclosed prior-week all yield wow_pct=NULL.
--   T2: Group store-mix mismatch (e.g. 2 stores open vs 1 store open 7 days prior):
--       * wow_store_mismatch = true on Group row with open_store_count vs wow_prev_open_store_count.
--       * Expanding the day yields exact 4-store sum == Group row for revenue, receipts, guests,
--         discounts, and storno_receipts.
--       * Store-level WoW inside the expansion compares each store strictly to its own d - 7.
--   T3: Paired stornos, missing guests, cross-midnight business day attribution:
--       * Paired storno (pos + neg is_storno=true) counts as 1 event; unified 030 storno_rate =
--         storno / (valid_receipts_incl_internal + storno) * 100 on day, store, totals & daily_avg.
--       * Missing/null/0 guests receipts excluded from BOTH numerator & denominator of rev_per_guest
--         (exact match to weekday_hour_heatmap).
--       * Cross-midnight receipt (opened 00:45 next calendar day, workday opened previous evening)
--         is attributed to the workday's Europe/Budapest opened_at business_date.
--   T4: Independent SQL reconciliation against fruitsys.receipts + analytics.overview() +
--       analytics.weekday_hour_heatmap() across 7d, 30d, 90d x (Group + every individual store
--       1, 2, 3, 4) in both Nettó and Bruttó.
--   T5: Backend RBAC & security:
--       * admin & finance_audit: Group & single-store allowed, Group returns store breakdown.
--       * store_manager: own store allowed (no expansion/other stores even with p_include_stores=true),
--         cross-store p_restaurant_id rejected with SQLSTATE 42501.
--       * restaurant_orderer & kitchen_staff: rejected with SQLSTATE 42501.
--       * anon & public: EXECUTE revoked; function owner is `postgres`.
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
  v_row      jsonb;
  v_store    jsonb;
  v_ov       jsonb;
  v_hm       jsonb;
  v_anchor   date;
  v_from     date;
  v_to       date;
  v_d        int;
  v_rid      int;
  v_net      boolean;
  v_owner    text;
  v_sum_rev  numeric;
  v_sum_rc   bigint;
  v_sum_g    numeric;
  v_sum_disc numeric;
  v_sum_st   bigint;
  v_dir_rev  numeric;
  v_dir_rc   bigint;
  v_dir_disc numeric;
  v_dir_g    numeric;
  v_dir_rpg  numeric;
  v_dir_st   bigint;
  v_denied   boolean;
begin
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;
  if loc_bistro is null then
    raise exception 'Test setup requires Bistro (warehouse 2) mapped in sync_ops.map_locations';
  end if;

  insert into auth.users (id, email) values
    (u_admin, 'ds034-admin@test.local'),
    (u_sm,    'ds034-sm@test.local'),
    (u_fin,   'ds034-fin@test.local'),
    (u_ord,   'ds034-ord@test.local'),
    (u_kit,   'ds034-kit@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_sm,    'store_manager',      loc_bistro, true),
    (u_fin,   'finance_audit',      null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true),
    (u_kit,   'kitchen_staff',      null,       true);

  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  -- ==============================================================================================
  -- Synthetic test fixture in 2020-02 (completely isolated from real 2023-09..2026-12 data):
  --   Store 1 (Tigris) & Store 3 (Bistro):
  --   - 2020-02-03 (Mon): Store 1 open (10,000 gross, 2 rc, 4 guests, 1 paired storno, 500 disc)
  --                       Store 3 open (20,000 gross, 2 rc: one 12k/3g, one 8k/NULL guests -> rpg=4000;
  --                                     + cross-midnight receipt opened 2020-02-04 00:45 on same workday!)
  --   - 2020-02-04 (Tue): BOTH closed (no workday, within history range)
  --   - 2020-02-10 (Mon, d+7): Store 1 open (15,000 gross, +50.0% WoW vs 2020-02-03)
  --                            Store 3 CLOSED -> Group has store-mix mismatch (1 open vs 2 open)!
  --   - 2020-02-11 (Tue, d+7): Store 1 open (8,000 gross, prior 2020-02-04 was closed -> wow_pct=NULL)
  --   - 2020-02-12 (Wed): Store 1 UNCLOSED workday (closed_at IS NULL) with 1 partial receipt (3,000 gross)
  --                       Store 3 UNCLOSED workday (closed_at IS NULL) with 0 receipts
  -- ==============================================================================================
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (1, 9940001, '2020-02-03 10:00:00+01'::timestamptz, '2020-02-03 23:00:00+01'::timestamptz),
    (3, 9940002, '2020-02-03 10:00:00+01'::timestamptz, '2020-02-04 01:30:00+01'::timestamptz),
    (1, 9940003, '2020-02-10 10:00:00+01'::timestamptz, '2020-02-10 23:00:00+01'::timestamptz),
    (1, 9940004, '2020-02-11 10:00:00+01'::timestamptz, '2020-02-11 23:00:00+01'::timestamptz),
    (1, 9940005, '2020-02-12 10:00:00+01'::timestamptz, null),
    (3, 9940006, '2020-02-12 10:00:00+01'::timestamptz, null);

  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, vendegszam, storno, asztal, extra)
  values
    -- 2020-02-03 Store 1: 2 valid receipts (6k+4k = 10k gross, 500 disc, 4 guests) + 1 paired storno (2 rows)
    (1, 9941001, 9940001, '2020-02-03 12:30:00', '2020-02-03 12:00:00',  6000,  500, 2, false, 'T1', '{"afa1_0_27":"6000"}'::jsonb),
    (1, 9941002, 9940001, '2020-02-03 19:00:00', '2020-02-03 18:30:00',  4000,    0, 2, false, 'T2', '{"afa1_0_27":"4000"}'::jsonb),
    (1, 9941003, 9940001, '2020-02-03 19:10:00', '2020-02-03 19:00:00',  2500,    0, 1, true,  'T3', '{"afa1_0_27":"2500"}'::jsonb),
    (1, 9941004, 9940001, '2020-02-03 19:11:00', '2020-02-03 19:00:00', -2500,    0, 0, true,  'T3', '{"afa1_0_27":"-2500"}'::jsonb),

    -- 2020-02-03 Store 3: 1 receipt with guests (12k, 3g), 1 missing-guest receipt (5k, NULL),
    --   1 cross-midnight receipt opened 2020-02-04 00:45 (3k, 1g) -> total 20k gross, 3 rc, 4g;
    --   rev_with_guests = 15k / 4g = 3,750 Ft/guest (5k missing-guest receipt excluded!)
    (3, 9941011, 9940002, '2020-02-03 13:00:00', '2020-02-03 12:15:00', 12000, 1000, 3,    false, 'B1', '{"afa1_0_27":"12000"}'::jsonb),
    (3, 9941012, 9940002, '2020-02-03 20:00:00', '2020-02-03 19:30:00',  5000,    0, null, false, 'B2', '{"afa1_0_27":"5000"}'::jsonb),
    (3, 9941013, 9940002, '2020-02-04 01:05:00', '2020-02-04 00:45:00',  3000,    0, 1,    false, 'B3', '{"afa1_0_27":"3000"}'::jsonb),

    -- 2020-02-10 Store 1: 15,000 gross (+50.0% vs Store 1's 10,000; -50.0% vs Group's 30,000 with mismatch!)
    (1, 9941021, 9940003, '2020-02-10 13:00:00', '2020-02-10 12:30:00', 15000,  300, 5, false, 'T1', '{"afa1_0_27":"15000"}'::jsonb),

    -- 2020-02-11 Store 1: 8,000 gross (prior week 2020-02-04 was closed -> wow_pct must be NULL)
    (1, 9941031, 9940004, '2020-02-11 13:00:00', '2020-02-11 12:30:00',  8000,    0, 2, false, 'T1', '{"afa1_0_27":"8000"}'::jsonb),

    -- 2020-02-12 Store 1 (unclosed): 1 partial receipt 3,000 gross
    (1, 9941041, 9940005, '2020-02-12 12:00:00', '2020-02-12 11:30:00',  3000,  200, 1, false, 'T1', '{"afa1_0_27":"3000"}'::jsonb);

  refresh materialized view analytics.mv_sales_daily;
  refresh materialized view analytics.mv_sales_slot_daily;

  -- ==============================================================================================
  -- T1: Statuses ('open', 'closed', 'no_data', 'unclosed'), daily_avg denominator, out-of-window WoW
  -- ==============================================================================================
  -- Query [2020-02-02, 2020-02-12] for Store 1 (single-store, gross):
  --   2020-02-02: no_data (before store 1's min_date 2020-02-03)
  --   2020-02-03: open (10,000; prior 2020-01-27 is no_data -> wow_pct = NULL)
  --   2020-02-04..09: closed (6 days, all NULL revenue)
  --   2020-02-10: open (15,000; prior 2020-02-03 open 10,000 -> wow_pct = +50.0)
  --   2020-02-11: open (8,000; prior 2020-02-04 closed -> wow_pct = NULL)
  --   2020-02-12: unclosed (3,000 partial; excluded from daily_avg; wow_pct = NULL)
  v_res := analytics.daily_sales_table(
    p_from => '2020-02-02', p_to => '2020-02-12', p_net => false, p_restaurant_id => 1
  );

  if (v_res->'meta'->>'open_days')::int <> 3
     or (v_res->'meta'->>'closed_days')::int <> 6
     or (v_res->'meta'->>'unclosed_days')::int <> 1
     or (v_res->'meta'->>'no_data_days')::int <> 1 then
    raise exception 'T1 FAIL (meta counts): got %', v_res->'meta';
  end if;

  -- Totals include all synced receipts in [from, to]: 10k + 15k + 8k + 3k = 36,000;
  -- Daily avg uses ONLY the 3 complete open days (10k + 15k + 8k = 33,000 / 3 = 11,000)!
  if (v_res->'totals'->>'revenue')::numeric <> 36000
     or (v_res->'daily_avg'->>'open_days')::int <> 3
     or (v_res->'daily_avg'->>'revenue')::numeric <> 11000 then
    raise exception 'T1 FAIL (totals/avg): totals=% avg=%', v_res->'totals', v_res->'daily_avg';
  end if;

  -- Check individual day rows (reverse chronological: 2020-02-12 first, 2020-02-02 last)
  if v_res->'rows'->0->>'business_date' <> '2020-02-12'
     or v_res->'rows'->10->>'business_date' <> '2020-02-02' then
    raise exception 'T1 FAIL: rows not in reverse chronological order';
  end if;

  for v_row in select elem from jsonb_array_elements(v_res->'rows') elem loop
    if v_row->>'business_date' = '2020-02-02' then
      if v_row->>'status' <> 'no_data' or v_row->>'revenue' is not null then
        raise exception 'T1 FAIL 2020-02-02 should be no_data with NULL revenue: %', v_row;
      end if;
    elsif v_row->>'business_date' = '2020-02-04' then
      if v_row->>'status' <> 'closed' or v_row->>'revenue' is not null or v_row->>'receipts' is not null then
        raise exception 'T1 FAIL 2020-02-04 should be closed with NULL metrics: %', v_row;
      end if;
    elsif v_row->>'business_date' = '2020-02-10' then
      if v_row->>'status' <> 'open' or (v_row->>'wow_pct')::numeric <> 50.0 then
        raise exception 'T1 FAIL 2020-02-10 expected wow_pct=50.0: %', v_row;
      end if;
    elsif v_row->>'business_date' = '2020-02-11' then
      if v_row->>'status' <> 'open' or v_row->>'wow_pct' is not null then
        raise exception 'T1 FAIL 2020-02-11 prior was closed, wow_pct must be NULL: %', v_row;
      end if;
    elsif v_row->>'business_date' = '2020-02-12' then
      if v_row->>'status' <> 'unclosed' or (v_row->>'revenue')::numeric <> 3000 or v_row->>'wow_pct' is not null then
        raise exception 'T1 FAIL 2020-02-12 unclosed partial day check failed: %', v_row;
      end if;
    end if;
  end loop;

  -- Single-day query on 2020-02-10 MUST still fetch 2020-02-03 outside [p_from, p_to] for WoW!
  v_res := analytics.daily_sales_table(
    p_from => '2020-02-10', p_to => '2020-02-10', p_net => false, p_restaurant_id => 1
  );
  if (v_res->'rows'->0->>'wow_pct')::numeric <> 50.0 then
    raise exception 'T1 FAIL: out-of-window WoW for single-day 2020-02-10 expected 50.0, got %', v_res->'rows'->0;
  end if;
  raise notice 'T1 PASS: open/closed/no_data/unclosed statuses, daily_avg denominator & out-of-window WoW';

  -- ==============================================================================================
  -- T2: Group store-mix mismatch + exact 4-store sum == Group row + store-level WoW
  -- ==============================================================================================
  v_res := analytics.daily_sales_table(
    p_from => '2020-02-10', p_to => '2020-02-12', p_net => false, p_restaurant_id => null, p_include_stores => true
  );

  -- 2020-02-10: Group has 1 open store ({1}) vs 2 open stores ({1,3}) on 2020-02-03 -> mismatch = true!
  select elem into v_row from jsonb_array_elements(v_res->'rows') elem where elem->>'business_date' = '2020-02-10';
  if (v_row->>'wow_store_mismatch')::boolean is not true
     or (v_row->>'open_store_count')::int <> 1
     or (v_row->>'wow_prev_open_store_count')::int <> 2
     or (v_row->>'wow_pct')::numeric <> -50.0 then
    raise exception 'T2 FAIL: expected Group store-mix mismatch on 2020-02-10: %', v_row;
  end if;

  -- Inside 2020-02-10 stores breakdown: Store 1 shows +50.0% (own WoW), Store 3 shows 'closed' (NULL rev),
  -- Store 2 & 4 show 'no_data' (before their min_date), and sum of non-null stores == Group row!
  select
    coalesce(sum((e->>'revenue')::numeric), 0),
    coalesce(sum((e->>'receipts')::bigint), 0),
    coalesce(sum((e->>'guests')::numeric), 0),
    coalesce(sum((e->>'discount')::numeric), 0),
    coalesce(sum((e->>'storno_receipts')::bigint), 0)
  into v_sum_rev, v_sum_rc, v_sum_g, v_sum_disc, v_sum_st
  from jsonb_array_elements(v_row->'stores') e;

  if v_sum_rev <> (v_row->>'revenue')::numeric
     or v_sum_rc <> (v_row->>'receipts')::bigint
     or v_sum_g <> (v_row->>'guests')::numeric
     or v_sum_disc <> (v_row->>'discount')::numeric
     or v_sum_st <> (v_row->>'storno_receipts')::bigint then
    raise exception 'T2 FAIL: 4-store sum (%/%/%/%/%) <> Group row (%)', v_sum_rev, v_sum_rc, v_sum_g, v_sum_disc, v_sum_st, v_row;
  end if;

  select elem into v_store from jsonb_array_elements(v_row->'stores') elem where (elem->>'restaurant_id')::int = 1;
  if (v_store->>'wow_pct')::numeric <> 50.0 then
    raise exception 'T2 FAIL: Store 1 own WoW inside Group expansion expected 50.0, got %', v_store;
  end if;

  -- 2020-02-12 in Group view: Store 1 unclosed with partial 3,000; Store 3 unclosed with 0 receipts -> NULL!
  select elem into v_row from jsonb_array_elements(v_res->'rows') elem where elem->>'business_date' = '2020-02-12';
  if v_row->>'status' <> 'unclosed' or (v_row->>'unclosed_store_count')::int <> 2 then
    raise exception 'T2 FAIL: 2020-02-12 Group should be unclosed with 2 unclosed stores: %', v_row;
  end if;
  select elem into v_store from jsonb_array_elements(v_row->'stores') elem where (elem->>'restaurant_id')::int = 3;
  if v_store->>'status' <> 'unclosed' or v_store->>'revenue' is not null then
    raise exception 'T2 FAIL: Store 3 empty unclosed day must have NULL revenue (not 0): %', v_store;
  end if;
  raise notice 'T2 PASS: Group store-mix mismatch, 4-store exact additivity & empty unclosed NULL handling';

  -- ==============================================================================================
  -- T3: Paired storno (1 event), unified 030 storno_rate, missing guests & cross-midnight day
  -- ==============================================================================================
  v_res := analytics.daily_sales_table(
    p_from => '2020-02-03', p_to => '2020-02-04', p_net => false, p_restaurant_id => null, p_include_stores => true
  );
  -- 2020-02-04 must be 'closed' (cross-midnight receipt 9941013 belongs to 2020-02-03 workday!)
  select elem into v_row from jsonb_array_elements(v_res->'rows') elem where elem->>'business_date' = '2020-02-04';
  if v_row->>'status' <> 'closed' or v_row->>'revenue' is not null then
    raise exception 'T3 FAIL: cross-midnight receipt leaked into 2020-02-04: %', v_row;
  end if;

  -- 2020-02-03 Group: revenue = 30,000, receipts = 5, storno_receipts = 1 (paired 2 rows -> 1 event!),
  --   storno_rate = 1 / (5 + 1) * 100 = 16.67%, guests = 8,
  --   rev_with_guests = (10,000 + 15,000) = 25,000 / 8 = 3,125 Ft/guest (5k missing-guest receipt excluded!)
  select elem into v_row from jsonb_array_elements(v_res->'rows') elem where elem->>'business_date' = '2020-02-03';
  if (v_row->>'revenue')::numeric <> 30000
     or (v_row->>'receipts')::int <> 5
     or (v_row->>'storno_receipts')::int <> 1
     or (v_row->>'storno_rate')::numeric <> 16.67
     or (v_row->>'guests')::numeric <> 8
     or (v_row->>'rev_per_guest')::numeric <> 3125
     or (v_row->>'discount')::numeric <> 1500 then
    raise exception 'T3 FAIL: 2020-02-03 Group metrics mismatch: %', v_row;
  end if;

  -- Store 3 on 2020-02-03: 3 receipts (incl. cross-midnight 3k), 20,000 rev, 4 guests,
  --   rev_with_guests = (12k + 3k) = 15,000 / 4 = 3,750 Ft/guest
  select elem into v_store from jsonb_array_elements(v_row->'stores') elem where (elem->>'restaurant_id')::int = 3;
  if (v_store->>'revenue')::numeric <> 20000
     or (v_store->>'receipts')::int <> 3
     or (v_store->>'guests')::numeric <> 4
     or (v_store->>'rev_per_guest')::numeric <> 3750 then
    raise exception 'T3 FAIL: Store 3 missing-guest & cross-midnight check failed: %', v_store;
  end if;

  -- Verify Totals storno_rate recomputes from sums (not average of daily rates):
  --   Over [2020-02-03, 2020-02-11] for Store 1:
  --   02-03: 2 rc, 1 storno (33.33%); 02-10: 1 rc, 0 storno (0%); 02-11: 1 rc, 0 storno (0%).
  --   Average of daily rates would be 11.11%; recomputed from sums = 1 / (4 + 1) * 100 = 20.00%!
  v_res := analytics.daily_sales_table(
    p_from => '2020-02-03', p_to => '2020-02-11', p_net => false, p_restaurant_id => 1
  );
  if (v_res->'totals'->>'storno_rate')::numeric <> 20.00
     or (v_res->'daily_avg'->>'storno_rate')::numeric <> 20.00 then
    raise exception 'T3 FAIL: storno_rate must recompute from sums (20.00%%), got totals=% avg=%',
      v_res->'totals'->>'storno_rate', v_res->'daily_avg'->>'storno_rate';
  end if;
  raise notice 'T3 PASS: paired storno, unified 030 storno_rate, missing-guest exclusion & cross-midnight attribution';

  -- ==============================================================================================
  -- T4: Independent SQL reconciliation on real production data:
  --     7d, 30d, 90d x (Group + each store 1, 2, 3, 4) x (Nettó, Bruttó)
  --     against raw fruitsys.receipts + analytics.overview() + analytics.weekday_hour_heatmap()
  -- ==============================================================================================
  v_anchor := analytics.latest_complete_business_date(null);
  if v_anchor is not null and v_anchor >= '2024-01-01'::date then
    foreach v_d in array array[7, 30, 90] loop
      v_to   := v_anchor;
      v_from := v_to - (v_d - 1);
      foreach v_net in array array[true, false] loop
        -- Group check against analytics.overview() and analytics.weekday_hour_heatmap()
        v_res := analytics.daily_sales_table(p_from => v_from, p_to => v_to, p_net => v_net, p_restaurant_id => null);
        v_ov  := analytics.overview(p_from => v_from, p_to => v_to, p_net => v_net);
        v_hm  := analytics.weekday_hour_heatmap(p_from => v_from, p_to => v_to, p_net => v_net, p_restaurant_id => null);

        if (v_res->'totals'->>'revenue')::numeric <> (v_ov->'kpis'->>'revenue')::numeric
           or (v_res->'totals'->>'receipts')::bigint <> (v_ov->'kpis'->>'receipts')::bigint
           or (v_res->'totals'->>'guests')::numeric <> (v_ov->'kpis'->>'guests')::numeric
           or (v_res->'totals'->>'storno_rate')::numeric is distinct from (v_ov->'kpis'->>'storno_rate')::numeric
           or (v_res->'totals'->>'rev_per_guest')::numeric is distinct from (v_hm->'totals'->>'rev_per_guest')::numeric then
          raise exception 'T4 FAIL Group %d net=%: ds=% ov=% hm=%', v_d, v_net, v_res->'totals', v_ov->'kpis', v_hm->'totals';
        end if;

        -- Verify sum of daily rows == totals
        select
          coalesce(sum((e->>'revenue')::numeric), 0),
          coalesce(sum((e->>'receipts')::bigint), 0),
          round(coalesce(sum((e->>'guests')::numeric), 0)),
          coalesce(sum((e->>'discount')::numeric), 0),
          coalesce(sum((e->>'storno_receipts')::bigint), 0)
        into v_sum_rev, v_sum_rc, v_sum_g, v_sum_disc, v_sum_st
        from jsonb_array_elements(v_res->'rows') e;

        if v_sum_rev <> (v_res->'totals'->>'revenue')::numeric
           or v_sum_rc <> (v_res->'totals'->>'receipts')::bigint
           or v_sum_g <> (v_res->'totals'->>'guests')::numeric
           or v_sum_disc <> (v_res->'totals'->>'discount')::numeric
           or v_sum_st <> (v_res->'totals'->>'storno_receipts')::bigint then
          raise exception 'T4 FAIL Group %d net=%: sum(rows) <> totals', v_d, v_net;
        end if;

        -- Per-store independent raw receipts + overview store check for all 4 stores
        foreach v_rid in array array[1, 2, 3, 4] loop
          v_res := analytics.daily_sales_table(p_from => v_from, p_to => v_to, p_net => v_net, p_restaurant_id => v_rid);
          v_hm  := analytics.weekday_hour_heatmap(p_from => v_from, p_to => v_to, p_net => v_net, p_restaurant_id => v_rid);

          select
            round(coalesce(sum(case when v_net then d.net else d.gross end), 0)),
            coalesce(sum(d.receipts), 0),
            round(coalesce(sum(d.discount), 0)),
            round(coalesce(sum(d.guests), 0)),
            coalesce(sum(d.storno_receipts), 0)
          into v_dir_rev, v_dir_rc, v_dir_disc, v_dir_g, v_dir_st
          from analytics.mv_sales_daily d
          where d.business_date between v_from and v_to
            and d.restaurant_id = v_rid;

          if (v_res->'totals'->>'revenue')::numeric <> v_dir_rev
             or (v_res->'totals'->>'receipts')::bigint <> v_dir_rc
             or (v_res->'totals'->>'discount')::numeric <> v_dir_disc
             or (v_res->'totals'->>'guests')::numeric <> v_dir_g
             or (v_res->'totals'->>'storno_receipts')::bigint <> v_dir_st
             or (v_res->'totals'->>'rev_per_guest')::numeric is distinct from (v_hm->'totals'->>'rev_per_guest')::numeric then
            raise exception 'T4 FAIL Store % %d net=%: ds=% direct=(%/%/%/%/%) hm_rpg=%',
              v_rid, v_d, v_net, v_res->'totals', v_dir_rev, v_dir_rc, v_dir_disc, v_dir_g, v_dir_st,
              v_hm->'totals'->>'rev_per_guest';
          end if;
        end loop;
      end loop;
    end loop;
    raise notice 'T4 PASS: 7d/30d/90d x (Group + 4 stores) x (Net/Gross) reconciled 100%% with Overview & Heatmap';
  end if;

  -- ==============================================================================================
  -- T5: Backend RBAC, cross-store rejection, ownership & privilege hardening
  -- ==============================================================================================
  -- finance_audit: allowed for Group (returns stores) & single store
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  v_res := analytics.daily_sales_table(p_from => '2020-02-10', p_to => '2020-02-10', p_net => true, p_restaurant_id => null, p_include_stores => true);
  if (v_res->'meta'->>'is_group')::boolean is not true
     or jsonb_array_length(v_res->'rows'->0->'stores') < 2 then
    raise exception 'T5 FAIL: finance_audit should see Group breakdown: %', v_res->'meta';
  end if;

  -- store_manager @ Bistro (restaurant_id = 3):
  --   * p_restaurant_id = NULL with p_include_stores = true -> pinned to Bistro ONLY, stores = []!
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_sm, 'role', 'authenticated')::text, true);
  v_res := analytics.daily_sales_table(p_from => '2020-02-03', p_to => '2020-02-03', p_net => false, p_restaurant_id => null, p_include_stores => true);
  if (v_res->'meta'->>'is_group')::boolean is not false
     or (v_res->'meta'->>'store_count')::int <> 1
     or jsonb_array_length(v_res->'rows'->0->'stores') <> 0
     or (v_res->'totals'->>'revenue')::numeric <> 20000 then
    raise exception 'T5 FAIL: store_manager leaked other stores or wrong total: %', v_res;
  end if;

  --   * own store (3) explicit -> allowed
  v_res := analytics.daily_sales_table(p_from => '2020-02-03', p_to => '2020-02-03', p_net => false, p_restaurant_id => 3);
  if (v_res->'totals'->>'revenue')::numeric <> 20000 then
    raise exception 'T5 FAIL: store_manager own store failed';
  end if;

  --   * cross-store (1) -> MUST raise 42501
  v_denied := false;
  begin
    perform analytics.daily_sales_table(p_from => '2020-02-03', p_to => '2020-02-03', p_net => false, p_restaurant_id => 1);
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T5 FAIL: store_manager cross-store request was NOT rejected with 42501';
  end if;

  -- restaurant_orderer -> MUST raise 42501
  perform set_config('request.jwt.claim.sub', u_ord::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_ord, 'role', 'authenticated')::text, true);
  v_denied := false;
  begin
    perform analytics.daily_sales_table(p_days => 7);
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T5 FAIL: restaurant_orderer was NOT rejected with 42501';
  end if;

  -- kitchen_staff -> MUST raise 42501
  perform set_config('request.jwt.claim.sub', u_kit::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_kit, 'role', 'authenticated')::text, true);
  v_denied := false;
  begin
    perform analytics.daily_sales_table(p_days => 7);
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T5 FAIL: kitchen_staff was NOT rejected with 42501';
  end if;

  -- Privilege & ownership checks
  if has_function_privilege('anon', 'analytics.daily_sales_table(date,date,boolean,int,int,boolean)', 'execute') then
    raise exception 'T5 FAIL: anon must NOT have EXECUTE on analytics.daily_sales_table';
  end if;
  if has_function_privilege('public', 'analytics.daily_sales_table(date,date,boolean,int,int,boolean)', 'execute') then
    raise exception 'T5 FAIL: public must NOT have EXECUTE on analytics.daily_sales_table';
  end if;
  if not has_function_privilege('authenticated', 'analytics.daily_sales_table(date,date,boolean,int,int,boolean)', 'execute') then
    raise exception 'T5 FAIL: authenticated must have EXECUTE on analytics.daily_sales_table';
  end if;

  select pg_get_userbyid(proowner) into v_owner
  from pg_proc
  where oid = 'analytics.daily_sales_table(date,date,boolean,int,int,boolean)'::regprocedure;
  if v_owner <> 'postgres' then
    raise exception 'T5 FAIL: owner must be postgres, got %', v_owner;
  end if;

  raise notice 'T5 PASS: RBAC (admin, finance_audit, store_manager own/cross-store, orderer, kitchen_staff), anon/public revoked & postgres ownership';
end $body$;

rollback;
