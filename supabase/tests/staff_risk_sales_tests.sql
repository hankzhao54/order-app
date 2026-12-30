-- ================================================================================================
-- Tests for migration 029_staff_risk_sales.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Uses strictly fictional staff names (Alice, Bob, Kassza 1) — never real employee names.
--
-- Verifies:
--   T1: Storno pairing — positive+negative pair counted ONCE (original positive amount, never
--       doubled); zero-total storno pair with opposite discount counted ONCE; genuinely unpaired
--       storno row counted separately in storno_unpaired and flagged is_paired=false in details.
--   T2: Partial discount, 100% full-discount on regular table, negative legacy discount ignored,
--       mutually exclusive internal tabs (REPI, Pont, Személyzeti, SELEJT, personal tab) — zero
--       double-counting, excluded from staff regular sales / per-guest spend / hourly service,
--       and exact reconciliation (regular + internal = Overview total).
--   T3: Missing guests excluded from avg_per_guest (both numerator and denominator), shared POS
--       account classification vs individual staff, low-sample flag (< min_sample_receipts),
--       tip coverage metadata, and details pagination/filtering.
--   T4: Hourly storno & discount distribution (Budapest closed_at hour, rates vs hourly valid
--       receipts, internal tabs excluded from hourly buckets).
--   T5: Independent SQL reconciliation directly from fruitsys.receipts across 3 windows (7d, 30d,
--       90d) x (2 individual stores [1, 3] + Group) in both Nettó and Bruttó, plus comparison to
--       analytics.overview().
--   T6: Backend RBAC & cross-store isolation on BOTH staff_risk_summary AND staff_risk_details:
--       admin, finance_audit, store_manager (own store allowed, cross-store 42501), unauthorized
--       roles (restaurant_orderer, kitchen_staff, kitchen_manager -> 42501), anon/public revoked,
--       postgres ownership, helper functions locked down.
-- ================================================================================================

begin;

do $body$
declare
  u_admin    uuid := gen_random_uuid();
  u_sm       uuid := gen_random_uuid();  -- store_manager @ Bistro (restaurant_id = 3)
  u_fin      uuid := gen_random_uuid();  -- finance_audit (group read-only)
  u_ord      uuid := gen_random_uuid();  -- restaurant_orderer (denied)
  u_kit      uuid := gen_random_uuid();  -- kitchen_staff (denied)
  u_km       uuid := gen_random_uuid();  -- kitchen_manager (denied)
  loc_bistro uuid;
  v_res      jsonb;
  v_det      jsonb;
  v_det2     jsonb;
  v_row      jsonb;
  v_alice    jsonb;
  v_bob      jsonb;
  v_pos      jsonb;
  v_hr       jsonb;
  v_ov       jsonb;
  v_dir_rc   bigint;
  v_dir_rev  numeric;
  v_dir_gr   numeric;
  v_dir_disc numeric;
  v_dir_st   bigint;
  v_sum_rc   bigint;
  v_sum_rev  numeric;
  v_anchor   date;
  v_from     date;
  v_to       date;
  v_d        int;
  v_rid      int;
  v_net_flag boolean;
  v_owner    text;
  v_role_uid text;
  v_denied   boolean;
  v_fn       text;
begin
  -- Locate Bistro's ordering.location_id (restaurant 3)
  select location_id into loc_bistro
  from sync_ops.map_restaurants
  where fruitsys_restaurant_id = 3
  limit 1;
  if loc_bistro is null then
    raise exception 'Test setup requires restaurant 3 mapped in sync_ops.map_restaurants';
  end if;

  insert into auth.users (id, email) values
    (u_admin, 'sr029-admin@test.local'),
    (u_sm,    'sr029-sm@test.local'),
    (u_fin,   'sr029-fin@test.local'),
    (u_ord,   'sr029-ord@test.local'),
    (u_kit,   'sr029-kit@test.local'),
    (u_km,    'sr029-km@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_sm,    'store_manager',      loc_bistro, true),
    (u_fin,   'finance_audit',      null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true),
    (u_kit,   'kitchen_staff',      null,       true),
    (u_km,    'kitchen_manager',    null,       true);

  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  -- ==============================================================================================
  -- Synthetic fixture on isolated date 2020-02-10 (no production data exists before 2023-09)
  -- ==============================================================================================
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (3, 9910001, '2020-02-10 09:00:00+01'::timestamptz, '2020-02-11 01:00:00+01'::timestamptz);

  -- Alice (individual staff, 4 regular receipts -> sufficient when p_min_sample = 3):
  --   1) 12:30 normal: total 10,000, guests 2, tip 1,000, sf 0 (27% VAT -> net 7874.02)
  --   2) 13:15 partial discount >= 5k: total 15,000, discount 5,000 (25% off 20k), guests 3
  --   3) 22:10 100% full comp on regular table: total 0, discount 12,000, guests 2
  --   4) 22:20 missing guests: total 6,000, guests NULL, discount -100 (legacy negative, ignored)
  --   + Storno pair at 22:30 (pos +8,000, neg -8,000 -> counted ONCE, amount = 8,000 gross)
  --   + Zero-total storno pair at 22:35 (pos total=0 disc=+4,000, neg total=0 disc=-4,000 -> ONCE)
  -- Bob (individual staff, 1 regular receipt -> low_sample when p_min_sample = 3):
  --   5) 14:00 normal: total 4,000, guests 1
  --   + Unpaired storno row at 14:15 (single neg -3,000 -> counted separately as unpaired!)
  -- Kassza 1 (shared POS account, 1 regular receipt + 5 internal tabs):
  --   6) 19:00 regular: total 5,000, guests 2, tip 0, sf 500
  --   7) 22:40 REPI internal tab (extra szemelyzet='1', vip='REPI'): total 0, discount 9,000
  --   8) 22:41 Pont internal tab (szemelyzet='1', vipszemely='Pont'): total 2,000, discount 3,000
  --   9) 22:42 Staff meal (szemelyzet='1', vip='Személyzeti'): total 500, discount 4,500
  --  10) 22:43 Waste (szemelyzet='1', vip='SELEJT'): total 0, discount 1,500
  --  11) 22:44 Personal tab (szemelyzet='1', vip='OwnerTab'): total 1,000, discount 6,000
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, borravalo,
     asztal, helyszin, vendegszam, user_nev, felutok, vip, storno, extra)
  values
    (3, 99100101, 9910001, '2020-02-10 12:30:00', '2020-02-10 12:00:00', 10000,     0,   0, 1000, 'T1', '101Bistro', 2,    'Alice',    'Alice',    null,          false, '{"afa1_0_27":"10000"}'::jsonb),
    (3, 99100102, 9910001, '2020-02-10 13:15:00', '2020-02-10 12:40:00', 15000,  5000,   0,    0, 'T2', '101Bistro', 3,    'Alice',    'Alice',    null,          false, '{"afa1_0_27":"15000"}'::jsonb),
    (3, 99100103, 9910001, '2020-02-10 22:10:00', '2020-02-10 21:00:00',     0, 12000,   0,    0, 'T3', '101Bistro', 2,    'Alice',    'Alice',    null,          false, '{}'::jsonb),
    (3, 99100104, 9910001, '2020-02-10 22:20:00', '2020-02-10 21:30:00',  6000,  -100,   0,    0, 'T4', '101Bistro', null, 'Alice',    'Alice',    null,          false, '{"afa1_0_27":"6000"}'::jsonb),
    -- Paired storno (pos + neg)
    (3, 99100105, 9910001, '2020-02-10 22:29:00', '2020-02-10 21:40:00',  8000,     0,   0,    0, 'T5', '101Bistro', 2,    'Alice',    'Alice',    null,          true,  '{"afa1_0_27":"8000"}'::jsonb),
    (3, 99100106, 9910001, '2020-02-10 22:30:00', '2020-02-10 21:40:00', -8000,     0,   0,    0, 'T5', '101Bistro', -2,   'Kassza 1', 'Kassza 1', null,          true,  '{"afa1_0_27":"-8000"}'::jsonb),
    -- Paired zero-total storno (pos disc +4000, neg disc -4000)
    (3, 99100107, 9910001, '2020-02-10 22:34:00', '2020-02-10 21:50:00',     0,  4000,   0,    0, 'T6', '101Bistro', 1,    'Alice',    'Alice',    null,          true,  '{}'::jsonb),
    (3, 99100108, 9910001, '2020-02-10 22:35:00', '2020-02-10 21:50:00',     0, -4000,   0,    0, 'T6', '101Bistro', -1,   'Alice',    'Alice',    null,          true,  '{}'::jsonb),
    -- Bob (1 regular + 1 unpaired storno)
    (3, 99100201, 9910001, '2020-02-10 14:00:00', '2020-02-10 13:30:00',  4000,     0,   0,    0, 'T7', '101Bistro', 1,    'Bob',      'Bob',      null,          false, '{"afa1_0_27":"4000"}'::jsonb),
    (3, 99100202, 9910001, '2020-02-10 14:15:00', '2020-02-10 13:50:00', -3000,     0,   0,    0, 'T8', '101Bistro', -1,   'Bob',      'Bob',      null,          true,  '{"afa1_0_27":"-3000"}'::jsonb),
    -- Shared POS account (1 regular + 5 mutually exclusive internal tabs)
    (3, 99100301, 9910001, '2020-02-10 19:00:00', '2020-02-10 18:30:00',  5000,     0, 500,    0, 'T9', '101Bistro', 2,    'Kassza 1', 'Kassza 1', null,          false, '{"afa1_0_27":"5000"}'::jsonb),
    (3, 99100302, 9910001, '2020-02-10 22:40:00', '2020-02-01 12:00:00',     0,  9000,   0,    0, 'REPI', '101Bistro', null, 'Kassza 1', 'Kassza 1', 'REPI',      false, '{"szemelyzet":"1"}'::jsonb),
    (3, 99100303, 9910001, '2020-02-10 22:41:00', '2020-02-10 15:00:00',  2000,  3000,   0,    0, 'PONT', '101Bistro', null, 'Kassza 1', 'Kassza 1', null,        false, '{"szemelyzet":"1","vipszemely":"Pont","afa1_0_27":"2000"}'::jsonb),
    (3, 99100304, 9910001, '2020-02-10 22:42:00', '2020-02-02 12:00:00',   500,  4500,   0,    0, 'SZEM', '101Bistro', null, 'Kassza 1', 'Kassza 1', 'Személyzeti', false, '{"szemelyzet":"1","afa1_0_27":"500"}'::jsonb),
    (3, 99100305, 9910001, '2020-02-10 22:43:00', '2020-02-10 20:00:00',     0,  1500,   0,    0, 'SEL',  '101Bistro', null, 'Kassza 1', 'Kassza 1', 'SELEJT',    false, '{"szemelyzet":"1"}'::jsonb),
    (3, 99100306, 9910001, '2020-02-10 22:44:00', '2020-01-15 18:00:00',  1000,  6000,   0,    0, 'OWN',  '101Bistro', null, 'Kassza 1', 'Kassza 1', 'OwnerTab',  false, '{"szemelyzet":"1","afa1_0_27":"1000"}'::jsonb);

  -- ==============================================================================================
  -- T1 + T2 + T3: Verify summary math + unified mv_sales_daily / overview storno counting
  -- ==============================================================================================
  refresh materialized view analytics.mv_sales_daily;

  v_res := analytics.staff_risk_summary(
    p_from => '2020-02-10', p_to => '2020-02-10', p_net => false,
    p_restaurant_id => 3, p_min_discount => 5000, p_min_sample => 3
  );

  -- Storno pairing: 2 paired (8k + zero-total 4k) + 1 unpaired (3k) = 3 events (NOT 5 raw rows!)
  -- Unified storno_rate = 3 / (11 valid incl. internal + 3 storno) * 100 = 21.43%
  if (v_res->'totals'->>'storno_pairs')::int <> 2
     or (v_res->'totals'->>'storno_unpaired')::int <> 1
     or (v_res->'totals'->>'storno_events')::int <> 3
     or (v_res->'totals'->>'storno_amount')::numeric <> 11000
     or (v_res->'totals'->>'storno_rate')::numeric <> 21.43
     or (v_res->'meta'->>'overview_storno_raw_rows')::int <> 5 then
    raise exception 'T1 FAIL: storno totals mismatch: totals=% meta=%', v_res->'totals', v_res->'meta';
  end if;

  -- Verify analytics.overview() matches the EXACT same paired + unpaired storno count (3) & rate (21.43%)
  v_ov := analytics.overview(p_from => '2020-02-10', p_to => '2020-02-10', p_net => false);
  if (v_ov->'kpis'->>'receipts')::int <> 11
     or (v_ov->'kpis'->>'storno_rate')::numeric <> (v_res->'totals'->>'storno_rate')::numeric
     or (v_ov->'stores'->0->>'storno')::int <> 3 then
    raise exception 'T1 FAIL: overview unified storno mismatch: ov=% sr=%', v_ov->'kpis', v_res->'totals';
  end if;

  -- Regular vs Internal reconciliation:
  --   Regular: Alice (31,000 / 4 rc) + Bob (4,000 / 1 rc) + Kassza 1 (5,000 / 1 rc) = 40,000 / 6 rc
  --   Internal: REPI (0) + Pont (2,000) + Staff meal (500) + Waste (0) + Personal (1,000) = 3,500 / 5 rc
  --   Grand Total = 43,500 / 11 rc
  if (v_res->'totals'->>'regular_receipts')::int <> 6
     or (v_res->'totals'->>'regular_revenue')::numeric <> 40000
     or (v_res->'totals'->>'internal_receipts')::int <> 5
     or (v_res->'totals'->>'internal_revenue')::numeric <> 3500
     or (v_res->'totals'->>'internal_discount')::numeric <> 24000
     or (v_res->'totals'->>'receipts')::int <> 11
     or (v_res->'totals'->>'revenue')::numeric <> 43500 then
    raise exception 'T2 FAIL: regular/internal totals mismatch: %', v_res->'totals';
  end if;

  -- Regular discounts: 5,000 + 12,000 = 17,000 (legacy -100 ignored!); large_discount_count = 2; full_comp = 1
  if (v_res->'totals'->>'discount_receipts')::int <> 2
     or (v_res->'totals'->>'discount_amount')::numeric <> 17000
     or (v_res->'totals'->>'large_discount_count')::int <> 2
     or (v_res->'totals'->>'full_comp_regular_count')::int <> 1
     or (v_res->'meta'->>'negative_discount_rows')::int <> 1 then
    raise exception 'T2 FAIL: regular discount totals mismatch: totals=% meta=%', v_res->'totals', v_res->'meta';
  end if;

  -- Internal buckets must sum to 5 receipts and 24,000 waived discount (zero double-counting!)
  select sum((e->>'receipts')::bigint), sum((e->>'discount_amount')::numeric)
    into v_sum_rc, v_sum_rev
  from jsonb_array_elements(v_res->'internal_buckets') e;
  if v_sum_rc <> 5 or v_sum_rev <> 24000 then
    raise exception 'T2 FAIL: internal_buckets sum rc=% disc=% expected 5 / 24000', v_sum_rc, v_sum_rev;
  end if;

  -- Check individual staff rows (Alice, Bob) vs shared POS account (Kassza 1)
  select e into v_alice from jsonb_array_elements(v_res->'staff_rows') e where e->>'staff_name' = 'Alice';
  select e into v_bob   from jsonb_array_elements(v_res->'staff_rows') e where e->>'staff_name' = 'Bob';
  select e into v_pos   from jsonb_array_elements(v_res->'staff_rows') e where e->>'staff_name' = 'Kassza 1';

  -- Alice: 4 regular receipts, 31,000 revenue, 3 receipts with guests (10k+15k+0 = 25,000 / 7 guests = 3,571 Ft;
  --        6,000 receipt with NULL guests MUST be excluded from avg_per_guest numerator!)
  if (v_alice->>'is_shared_account')::boolean <> false
     or (v_alice->>'low_sample')::boolean <> false
     or (v_alice->>'receipts')::int <> 4
     or (v_alice->>'revenue')::numeric <> 31000
     or (v_alice->>'guests')::numeric <> 7
     or (v_alice->>'avg_per_guest')::numeric <> 3571
     or (v_alice->>'storno_count')::int <> 2
     or (v_alice->>'storno_paired')::int <> 2
     or (v_alice->>'storno_unpaired')::int <> 0
     or (v_alice->>'discount_amount')::numeric <> 17000
     or (v_alice->>'tip_amount')::numeric <> 1000 then
    raise exception 'T3 FAIL: Alice row mismatch: %', v_alice;
  end if;

  -- Bob: individual, low_sample=true (1 < 3), 1 unpaired storno (3,000)
  if (v_bob->>'is_shared_account')::boolean <> false
     or (v_bob->>'low_sample')::boolean <> true
     or (v_bob->>'receipts')::int <> 1
     or (v_bob->>'storno_count')::int <> 1
     or (v_bob->>'storno_unpaired')::int <> 1
     or (v_bob->>'storno_amount')::numeric <> 3000 then
    raise exception 'T3 FAIL: Bob row mismatch: %', v_bob;
  end if;

  -- Kassza 1: shared POS account, 1 regular receipt (5,000), internal comps/points/staff_meal tracked
  --           separately without polluting regular revenue (5,000) or avg_per_guest (2,500)
  if (v_pos->>'is_shared_account')::boolean <> true
     or (v_pos->>'receipts')::int <> 1
     or (v_pos->>'revenue')::numeric <> 5000
     or (v_pos->>'avg_per_guest')::numeric <> 2500
     or (v_pos->>'comp_count')::int <> 1 or (v_pos->>'comp_amount')::numeric <> 9000
     or (v_pos->>'points_count')::int <> 1 or (v_pos->>'points_amount')::numeric <> 3000
     or (v_pos->>'staff_meal_count')::int <> 1 or (v_pos->>'staff_meal_amount')::numeric <> 4500
     or (v_pos->>'other_internal_count')::int <> 2 or (v_pos->>'other_internal_amount')::numeric <> 7500 then
    raise exception 'T3 FAIL: Kassza 1 row mismatch: %', v_pos;
  end if;

  -- Metadata flags: missing_guest_receipts=1, all_shared_accounts=false, tip_low_coverage=true (1/6 = 16.7%)
  if (v_res->'meta'->>'missing_guest_receipts')::int <> 1
     or (v_res->'meta'->>'all_shared_accounts')::boolean <> false
     or (v_res->'meta'->>'tip_low_coverage')::boolean <> true then
    raise exception 'T3 FAIL: meta flags mismatch: %', v_res->'meta';
  end if;

  -- ==============================================================================================
  -- T4: Hourly distribution (closing hour 22:00 must have 2 regular rc, 2 stornos, 1 large disc;
  --     the 5 internal tabs closed at 22:40-22:44 MUST NOT pollute hour 22 regular counts!)
  -- ==============================================================================================
  select e into v_hr from jsonb_array_elements(v_res->'hourly') e where (e->>'hour')::int = 22;
  if (v_hr->>'receipts')::int <> 2
     or (v_hr->>'storno_count')::int <> 2
     or (v_hr->>'storno_rate')::numeric <> 50.00
     or (v_hr->>'discount_count')::int <> 1
     or (v_hr->>'large_discount_count')::int <> 1
     or (v_hr->>'discount_amount')::numeric <> 12000 then
    raise exception 'T4 FAIL: hour 22 mismatch: %', v_hr;
  end if;

  -- Details RPC: pagination, storno pairing, storno_staff override, unpaired flag, full_discount
  v_det := analytics.staff_risk_details(
    p_from => '2020-02-10', p_to => '2020-02-10', p_net => false,
    p_restaurant_id => 3, p_kind => 'all', p_min_discount => 5000,
    p_include_internal => false, p_limit => 2, p_offset => 0
  );
  -- Expect 5 total (3 storno events + 2 large regular discounts), page 1 has 2 rows + has_more=true
  if (v_det->>'total')::int <> 5
     or jsonb_array_length(v_det->'rows') <> 2
     or (v_det->>'has_more')::boolean <> true then
    raise exception 'T3/Details FAIL: page 1 mismatch: %', v_det;
  end if;

  -- Verify storno detail shows storno_staff='Kassza 1', is_paired=false on Bob's unpaired,
  -- AND consistent GROSS basis (original_amount = event_amount) even when p_net => true (030 fix)
  v_det2 := analytics.staff_risk_details(
    p_from => '2020-02-10', p_to => '2020-02-10', p_net => true,
    p_restaurant_id => 3, p_kind => 'storno', p_limit => 10, p_offset => 0
  );
  if (v_det2->>'total')::int <> 3 or (v_det2->>'amount_basis') <> 'gross' then
    raise exception 'T1/Details FAIL: expected 3 storno rows with amount_basis=gross, got %', v_det2;
  end if;
  select e into v_row from jsonb_array_elements(v_det2->'rows') e where (e->>'receipt_id')::bigint = 99100105;
  if (v_row->>'is_paired')::boolean <> true
     or (v_row->>'storno_staff') <> 'Kassza 1'
     or (v_row->>'original_amount')::numeric <> 8000
     or (v_row->>'event_amount')::numeric <> 8000 then
    raise exception 'T1/Details FAIL: paired storno detail gross consistency mismatch: %', v_row;
  end if;
  select e into v_row from jsonb_array_elements(v_det2->'rows') e where (e->>'receipt_id')::bigint = 99100107;
  if (v_row->>'is_paired')::boolean <> true
     or (v_row->>'original_amount')::numeric <> 4000
     or (v_row->>'event_amount')::numeric <> 4000 then
    raise exception 'T1/Details FAIL: zero-total full-discount storno detail mismatch: %', v_row;
  end if;
  select e into v_row from jsonb_array_elements(v_det2->'rows') e where (e->>'receipt_id')::bigint = 99100202;
  if (v_row->>'is_paired')::boolean <> false
     or (v_row->>'sub_type') <> 'unpaired'
     or (v_row->>'original_amount')::numeric <> 3000
     or (v_row->>'event_amount')::numeric <> 3000 then
    raise exception 'T1/Details FAIL: unpaired storno detail mismatch: %', v_row;
  end if;

  -- ==============================================================================================
  -- T5: Independent SQL reconciliation directly from fruitsys.receipts across
  --     3 windows (7d, 30d, 90d) x (Store 1 [Tigris], Store 3 [Bistro], Group) x (Nettó & Bruttó)
  -- ==============================================================================================
  select max(business_date) into v_anchor from analytics.mv_sales_daily;
  if v_anchor is not null then
    foreach v_d in array array[7, 30, 90] loop
      v_from := v_anchor - (v_d - 1);
      v_to   := v_anchor;
      foreach v_rid in array array[1, 3, 0] loop
        foreach v_net_flag in array array[true, false] loop
          v_res := analytics.staff_risk_summary(
            p_from => v_from, p_to => v_to, p_net => v_net_flag,
            p_restaurant_id => case when v_rid = 0 then null else v_rid end
          );

          -- Independent raw SQL recomputation directly from fruitsys.receipts
          select
            count(*) filter (where not rc.is_storno),
            round(coalesce(sum(case
              when rc.is_storno then 0
              when not v_net_flag then rc.total
              else analytics._receipt_net(rc.total, rc.extra)
            end), 0)),
            round(coalesce(sum(rc.total) filter (where not rc.is_storno), 0)),
            round(coalesce(sum(greatest(rc.discount, 0)) filter (
              where not rc.is_storno
                and coalesce(rc.extra->>'szemelyzet', '') <> '1'
                and nullif(trim(coalesce(rc.vip, '')), '') is null
                and nullif(trim(coalesce(rc.extra->>'vipszemely', '')), '') is null
            ), 0))
          into v_dir_rc, v_dir_rev, v_dir_gr, v_dir_disc
          from fruitsys.receipts rc
          join fruitsys.workdays w on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
          where date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
            and (v_rid = 0 or rc.restaurant_id = v_rid);

          if (v_res->'totals'->>'receipts')::bigint <> v_dir_rc
             or abs((v_res->'totals'->>'revenue')::numeric - v_dir_rev) > 1
             or (v_res->'totals'->>'revenue_gross')::numeric <> v_dir_gr
             or (v_res->'totals'->>'discount_amount')::numeric <> v_dir_disc then
            raise exception 'T5 FAIL (d=% rid=% net=%): rpc=(rc=%,rev=%,gr=%,disc=%) raw=(%,%,%,%)',
              v_d, v_rid, v_net_flag,
              v_res->'totals'->>'receipts', v_res->'totals'->>'revenue',
              v_res->'totals'->>'revenue_gross', v_res->'totals'->>'discount_amount',
              v_dir_rc, v_dir_rev, v_dir_gr, v_dir_disc;
          end if;

          -- Verify staff_rows + internal_buckets reconciles to totals
          select
            coalesce((select sum((e->>'receipts')::bigint) from jsonb_array_elements(v_res->'staff_rows') e), 0)
            + coalesce((select sum((e->>'receipts')::bigint) from jsonb_array_elements(v_res->'internal_buckets') e), 0),
            coalesce((select sum((e->>'revenue')::numeric) from jsonb_array_elements(v_res->'staff_rows') e), 0)
            + coalesce((select sum((e->>'revenue')::numeric) from jsonb_array_elements(v_res->'internal_buckets') e), 0)
          into v_sum_rc, v_sum_rev;

          if v_sum_rc <> v_dir_rc or abs(v_sum_rev - v_dir_rev) > 10 then
            raise exception 'T5 FAIL reconcile (d=% rid=% net=%): parts=(rc=%,rev=%) raw=(%,%)',
              v_d, v_rid, v_net_flag, v_sum_rc, v_sum_rev, v_dir_rc, v_dir_rev;
          end if;

          -- For Group, also reconcile directly with analytics.overview() including EXACT storno_rate match!
          if v_rid = 0 then
            v_ov := analytics.overview(p_from => v_from, p_to => v_to, p_net => v_net_flag);
            if (v_res->'totals'->>'receipts')::bigint <> (v_ov->'kpis'->>'receipts')::bigint
               or abs((v_res->'totals'->>'revenue')::numeric - (v_ov->'kpis'->>'revenue')::numeric) > 15
               or (v_res->'totals'->>'storno_rate')::numeric is distinct from (v_ov->'kpis'->>'storno_rate')::numeric then
              raise exception 'T5 FAIL vs overview (d=% net=%): sr=(rc=%,rev=%,storno_rate=%) ov=(%,%,%)',
                v_d, v_net_flag,
                v_res->'totals'->>'receipts', v_res->'totals'->>'revenue', v_res->'totals'->>'storno_rate',
                v_ov->'kpis'->>'receipts', v_ov->'kpis'->>'revenue', v_ov->'kpis'->>'storno_rate';
            end if;
          end if;
        end loop;
      end loop;
    end loop;
  end if;

  -- ==============================================================================================
  -- T6: Backend RBAC & cross-store security on BOTH staff_risk_summary AND staff_risk_details
  -- ==============================================================================================
  -- 6a. finance_audit: allowed on group & single store
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  v_res := analytics.staff_risk_summary(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 3);
  if (v_res->'totals'->>'receipts')::int <> 11 then
    raise exception 'T6 FAIL: finance_audit summary failed';
  end if;
  v_det := analytics.staff_risk_details(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 3);
  if (v_det->>'total')::int <> 5 then
    raise exception 'T6 FAIL: finance_audit details failed';
  end if;

  -- 6b. store_manager (Bistro=3): own store allowed, null pinned to Bistro, cross-store (1) REJECTED 42501
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_sm, 'role', 'authenticated')::text, true);
  v_res := analytics.staff_risk_summary(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 3);
  if (v_res->'totals'->>'receipts')::int <> 11 then
    raise exception 'T6 FAIL: store_manager own store summary failed';
  end if;
  v_det := analytics.staff_risk_details(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 3);
  if (v_det->>'total')::int <> 5 then
    raise exception 'T6 FAIL: store_manager own store details failed';
  end if;

  v_denied := false;
  begin
    perform analytics.staff_risk_summary(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 1);
  exception when sqlstate '42501' then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T6 FAIL: store_manager cross-store summary was NOT rejected with 42501';
  end if;

  v_denied := false;
  begin
    perform analytics.staff_risk_details(p_from => '2020-02-10', p_to => '2020-02-10', p_restaurant_id => 1);
  exception when sqlstate '42501' then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T6 FAIL: store_manager cross-store details was NOT rejected with 42501';
  end if;

  -- 6c. Unauthorized roles (restaurant_orderer, kitchen_staff, kitchen_manager) -> 42501 on BOTH RPCs
  foreach v_role_uid in array array[u_ord::text, u_kit::text, u_km::text] loop
    perform set_config('request.jwt.claim.sub', v_role_uid, true);
    perform set_config('request.jwt.claims', jsonb_build_object('sub', v_role_uid, 'role', 'authenticated')::text, true);

    v_denied := false;
    begin
      perform analytics.staff_risk_summary(p_from => '2020-02-10', p_to => '2020-02-10');
    exception when sqlstate '42501' then
      v_denied := true;
    end;
    if not v_denied then
      raise exception 'T6 FAIL: unauthorized role % summary NOT rejected', v_role_uid;
    end if;

    v_denied := false;
    begin
      perform analytics.staff_risk_details(p_from => '2020-02-10', p_to => '2020-02-10');
    exception when sqlstate '42501' then
      v_denied := true;
    end;
    if not v_denied then
      raise exception 'T6 FAIL: unauthorized role % details NOT rejected', v_role_uid;
    end if;
  end loop;

  -- 6d. Anonymous / unauthenticated -> 42501 on BOTH RPCs
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '{}', true);

  v_denied := false;
  begin
    perform analytics.staff_risk_summary(p_from => '2020-02-10', p_to => '2020-02-10');
  exception when sqlstate '42501' then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T6 FAIL: anonymous summary NOT rejected';
  end if;

  v_denied := false;
  begin
    perform analytics.staff_risk_details(p_from => '2020-02-10', p_to => '2020-02-10');
  exception when sqlstate '42501' then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'T6 FAIL: anonymous details NOT rejected';
  end if;

  -- 6e. Ownership & privilege lockdown
  foreach v_fn in array array[
    'analytics._is_shared_pos_account(text)',
    'analytics._classify_internal_tab(text,jsonb,text)',
    'analytics._receipt_net(numeric,jsonb)',
    'analytics.staff_risk_summary(date,date,boolean,integer,integer,numeric,integer)',
    'analytics.staff_risk_details(date,date,boolean,integer,integer,text,numeric,boolean,integer,integer)'
  ] loop
    select pg_get_userbyid(proowner) into v_owner from pg_proc where oid = v_fn::regprocedure;
    if v_owner <> 'postgres' then
      raise exception 'T6 FAIL: function % owned by %, expected postgres', v_fn, v_owner;
    end if;
    if has_function_privilege('anon', v_fn, 'execute') then
      raise exception 'T6 FAIL: anon has EXECUTE on %', v_fn;
    end if;
  end loop;

  -- Helpers must NOT be executable by authenticated
  foreach v_fn in array array[
    'analytics._is_shared_pos_account(text)',
    'analytics._classify_internal_tab(text,jsonb,text)',
    'analytics._receipt_net(numeric,jsonb)'
  ] loop
    if has_function_privilege('authenticated', v_fn, 'execute') then
      raise exception 'T6 FAIL: authenticated has EXECUTE on internal helper %', v_fn;
    end if;
  end loop;

  -- Verify shared view analytics.v_storno_events & analytics.mv_sales_daily ownership & lockdown (030)
  select pg_get_userbyid(relowner) into v_owner from pg_class where oid = 'analytics.v_storno_events'::regclass;
  if v_owner <> 'postgres' then
    raise exception 'T6 FAIL: v_storno_events owned by %, expected postgres', v_owner;
  end if;
  if has_table_privilege('anon', 'analytics.v_storno_events', 'select')
     or has_table_privilege('authenticated', 'analytics.v_storno_events', 'select')
     or not has_table_privilege('fruitsys_sync', 'analytics.v_storno_events', 'select') then
    raise exception 'T6 FAIL: v_storno_events privileges incorrect';
  end if;

  select pg_get_userbyid(relowner) into v_owner from pg_class where oid = 'analytics.mv_sales_daily'::regclass;
  if v_owner <> 'postgres' then
    raise exception 'T6 FAIL: mv_sales_daily owned by %, expected postgres', v_owner;
  end if;
  if has_table_privilege('anon', 'analytics.mv_sales_daily', 'select')
     or has_table_privilege('authenticated', 'analytics.mv_sales_daily', 'select')
     or not has_table_privilege('fruitsys_sync', 'analytics.mv_sales_daily', 'select') then
    raise exception 'T6 FAIL: mv_sales_daily privileges incorrect';
  end if;

  raise notice 'ALL 029+030 staff_risk_sales & unified storno tests PASSED (T1..T6)';
end $body$;

rollback;
