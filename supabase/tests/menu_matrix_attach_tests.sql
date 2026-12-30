-- ================================================================================================
-- Tests for migration 031_menu_matrix_and_attach.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Cost-validation rules & all 6 unverified reasons (zero_cost, missing_cost, cost_too_low,
--       cost_gte_price, channel_cost_mismatch, set_menu), pre-discount ex-VAT list price guard
--       (heavily discounted valid dish stays ok), and hard rule (no unverified dish in matrix,
--       never 100% margin).
--   T2: Channel merging (Delivery/Elvitel/TA merge; EBÉD stays separate), non-dish isolation
--       (service fee, POS tips, packaging, merch), storno pair & internal tab exclusion,
--       insufficient_data for new/sparse dishes (never labeled dog), and 0-Ft exact Overview
--       reconciliation in both Nettó and Bruttó.
--   T3: Attach rate (dine-in vs delivery, 0-Ft combo sub-items excluded, paid is_sub add-ons
--       included, chopsticks excluded, avg check & per-guest math) and Co-occurring Pairs
--       (min count & lift filter, non-dishes excluded).
--   T4: Independent SQL reconciliation directly from fruitsys.receipts across 3 windows (7d,
--       30d, 90d) x (2 individual stores [1=Tigris, 3=Bistro] + Group [null]) in Nettó & Bruttó.
--   T5: Backend role isolation, cross-store 42501 on BOTH RPCs, postgres ownership, and grants.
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
  v_ap       jsonb;
  v_item     jsonb;
  v_rec      jsonb;
  v_row      jsonb;
  v_sum      numeric;
  v_from     date;
  v_to       date;
  v_d        int;
  v_rid      int;
  v_net_flag boolean;
  v_allowed  int[];
  v_dir_ov   numeric;
  v_dir_int  numeric;
  v_dir_rc   bigint;
  v_dir_irc  bigint;
  v_owner    text;
  v_fn       text;
  v_role_uid text;
begin
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;
  if loc_bistro is null then
    raise exception 'Test setup requires Bistro (warehouse 2) mapped in sync_ops.map_locations';
  end if;

  insert into auth.users (id, email) values
    (u_admin, 'mm031-admin@test.local'),
    (u_sm,    'mm031-sm@test.local'),
    (u_fin,   'mm031-fin@test.local'),
    (u_ord,   'mm031-ord@test.local'),
    (u_kit,   'mm031-kit@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_sm,    'store_manager',      loc_bistro, true),
    (u_fin,   'finance_audit',      null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true),
    (u_kit,   'kitchen_staff',      null,       true);

  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  -- ==============================================================================================
  -- T1 & T2: Isolated synthetic window 2020-04-01 .. 2020-05-10 (40 open days in store 3)
  -- ==============================================================================================
  insert into fruitsys.products (restaurant_id, id, name, unit, category, ntak_category, price, inactive) values
    (3, 991001, 'Test Ramen',              'adag', 'Étel - Leves',     'Étel - Leves',                                                                   4200, false),
    (3, 991002, 'Delivery Test Ramen',     'adag', 'Delivery',         'Étel - Leves',                                                                   5080, false),
    (3, 991003, 'TA Test Ramen',           'adag', 'Étel - Elvitel',   'Étel - Leves',                                                                   5080, false),
    (3, 991004, 'EBÉD Test Ramen',         'adag', 'Étel - Lunch',     'Étel - Leves',                                                                   3150, false),
    (3, 991005, 'Test Zero Dish',          'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991006, 'Test Missing Cost Dish',  'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991007, 'Test Too Low Dish',       'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991008, 'Test Overprice Cost',     'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991009, 'Test Mixed Channel',      'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991010, 'Delivery Test Mixed Channel', 'adag', 'Delivery',     'Étel - Főétel',                                                                  5080, false),
    (3, 991011, '!DC Test Menü',           'adag', 'Dining City',      'Étel - Ételcsomag',                                                              8400, false),
    (3, 991012, 'Test Discounted Valid',   'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991013, 'Test New Dish',           'adag', 'Étel - Főétel',    'Étel - Főétel',                                                                  4200, false),
    (3, 991014, 'Test Plum Soda',          '0,3l', 'Ital - Soft',      'Helyben készített alkoholmentes ital - Limonádé / szörp / frissen facsart ital', 1050, false),
    (3, 991015, 'Test Side Kimchi',        'adag', 'Étel - Előétel',   'Étel - Előétel',                                                                 1680, false),
    (3, 991016, '0TipBorravalo',           'adag', 'Étel',             'Egyéb - Borravaló',                                                               500, false),
    (3, 991017, '!Csomagolás, Packaging',  'db',   'Delivery',         'Egyéb - Környezetbarát csomagolás',                                               300, false),
    (3, 991018, 'Test 101 T-shirt',        'db',   'Merch',            'Egyéb - Nem vendéglátás',                                                        6350, false);

  insert into fruitsys.cost_calc (restaurant_id, kind, product_id, name, category, unit, price, cost_net, cost_gross, cost_pct, inactive) values
    (3, 1, 991001, 'Test Ramen',                  'Étel - Leves',   'adag', 4200,  800,  840,  20.0, false),
    (3, 1, 991002, 'Delivery Test Ramen',         'Delivery',       'adag', 5080,  800,  840,  16.5, false),
    (3, 1, 991003, 'TA Test Ramen',               'Étel - Elvitel', 'adag', 5080,  800,  840,  16.5, false),
    (3, 1, 991004, 'EBÉD Test Ramen',             'Étel - Lunch',   'adag', 3150,  600,  630,  20.0, false),
    (3, 1, 991005, 'Test Zero Dish',              'Étel - Főétel',  'adag', 4200,    0,    0,   0.0, false),
    -- 991006 intentionally omitted from cost_calc -> missing_cost
    (3, 1, 991007, 'Test Too Low Dish',           'Étel - Főétel',  'adag', 4200,   80,   84,   2.0, false), -- 80 / 4000 = 2% < 5%
    (3, 1, 991008, 'Test Overprice Cost',         'Étel - Főétel',  'adag', 4200, 4500, 4725, 112.5, false), -- 4500 >= 4000
    (3, 1, 991009, 'Test Mixed Channel',          'Étel - Főétel',  'adag', 4200,  700,  735,  17.5, false),
    (3, 1, 991010, 'Delivery Test Mixed Channel', 'Delivery',       'adag', 5080,    0,    0,   0.0, false), -- mismatch vs dine-in 700
    (3, 1, 991011, '!DC Test Menü',               'Dining City',    'adag', 8400,    0,    0,   0.0, false),
    (3, 1, 991012, 'Test Discounted Valid',       'Étel - Főétel',  'adag', 4200, 1000, 1050,  25.0, false), -- 25% of 4000 list net; even with 90% disc MUST stay ok!
    (3, 1, 991013, 'Test New Dish',               'Étel - Főétel',  'adag', 4200,  900,  945,  22.5, false),
    (3, 1, 991014, 'Test Plum Soda',              'Ital - Soft',    '0,3l', 1050,  150,  158,  15.0, false),
    (3, 1, 991015, 'Test Side Kimchi',            'Étel - Előétel', 'adag', 1680,  300,  315,  18.8, false);

  -- Create 40 open workdays (2020-04-01 .. 2020-05-10)
  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at)
  select 3, 9910000 + g,
         ('2020-04-01 10:00:00+02'::timestamptz + ((g - 1) || ' days')::interval),
         ('2020-04-01 22:00:00+02'::timestamptz + ((g - 1) || ' days')::interval)
  from generate_series(1, 40) g;

  -- On each of 12 days (g=1..12), insert baseline regular dine-in receipts covering all test dishes
  -- Receipt A (g=1..12): Test Ramen (4200) + Test Plum Soda (1050) + Test Side Kimchi (1680) + Extra Tojás (690) is_sub + Szervizdíj (866) = 7796
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  select 3, 9911000 + g, 9910000 + g,
         '2020-04-01 12:30:00'::timestamp + ((g - 1) || ' days')::interval,
         '2020-04-01 12:00:00'::timestamp + ((g - 1) || ' days')::interval,
         7796, 0, 866, '101Bistro', 2, false, '{"afa1_3_5":"7796"}'::jsonb
  from generate_series(1, 12) g;

  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub)
  select 3, 9911000 + g, 1, 1, 4200, 'Test Ramen adag', false from generate_series(1, 12) g
  union all
  select 3, 9911000 + g, 2, 1, null, 'Extra Tojás (690)', true from generate_series(1, 12) g
  union all
  select 3, 9911000 + g, 3, 1, 1050, 'Test Plum Soda 0,3l', false from generate_series(1, 12) g
  union all
  select 3, 9911000 + g, 4, 1, 1680, 'Test Side Kimchi adag', false from generate_series(1, 12) g
  union all
  select 3, 9911000 + g, 5, 1, 866,  'Szervizdíj 12.5%', false from generate_series(1, 12) g;

  -- Delivery receipts (g=1..10): Delivery Test Ramen (5080) + !Csomagolás (300) + + Evőpálcika (100) is_sub = 5380 (27% VAT)
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  select 3, 9912000 + g, 9910000 + g,
         '2020-04-01 13:30:00'::timestamp + ((g - 1) || ' days')::interval,
         '2020-04-01 13:00:00'::timestamp + ((g - 1) || ' days')::interval,
         5380, 0, 0, 'Házhozszállítás', 1, false, '{"afa5_3_27":"5380"}'::jsonb
  from generate_series(1, 10) g;

  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub)
  select 3, 9912000 + g, 1, 1, 5080, 'Delivery Test Ramen adag', false from generate_series(1, 10) g
  union all
  select 3, 9912000 + g, 2, 1, null, '+ Evőpálcika (100)', true from generate_series(1, 10) g
  union all
  select 3, 9912000 + g, 3, 1, 300,  '!Csomagolás, Packaging db', false from generate_series(1, 10) g;

  -- Receipt with TA Test Ramen + EBÉD Test Ramen + all unverified cases + POS tip + Merch on days 13..22 (10 days)
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  select 3, 9913000 + g, 9910000 + 12 + g,
         '2020-04-13 14:30:00'::timestamp + ((g - 1) || ' days')::interval,
         '2020-04-13 14:00:00'::timestamp + ((g - 1) || ' days')::interval,
         44280, 0, 0, '101Bistro', 3, false,
         '{"afa1_3_5":"32350","afa2_3_27":"11430","afa6_3_0":"500"}'::jsonb
  from generate_series(1, 10) g;

  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub)
  select 3, 9913000 + g, 1,  1, 5080, 'TA Test Ramen adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 2,  1, 3150, 'EBÉD Test Ramen adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 3,  1, 4200, 'Test Zero Dish adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 4,  1, 4200, 'Test Missing Cost Dish adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 5,  1, 4200, 'Test Too Low Dish adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 6,  1, 4200, 'Test Overprice Cost adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 7,  1, 4200, 'Test Mixed Channel adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 8,  1, 8400, '!DC Test Menü adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 9,  1,    0, 'Test Side Kimchi adag', false from generate_series(1, 10) g -- 0-Ft combo sub-item!
  union all select 3, 9913000 + g, 10, 1,  500, '0TipBorravalo adag', false from generate_series(1, 10) g
  union all select 3, 9913000 + g, 11, 1, 6350, 'Test 101 T-shirt db', false from generate_series(1, 10) g;

  -- Delivery Test Mixed Channel (cost=0) on 2 days -> triggers channel_cost_mismatch with dine-in 700
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  values
    (3, 9914001, 9910023, '2020-04-23 12:30:00', '2020-04-23 12:00:00', 5080, 0, 0, 'Házhozszállítás', 1, false, '{"afa5_3_27":"5080"}'::jsonb);
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9914001, 1, 1, 5080, 'Delivery Test Mixed Channel adag', false);

  -- Heavily discounted valid dish (Test Discounted Valid: list 4200 gross = 4000 net, cost 1000 net, 90% discount -> realized 420 gross = 400 net < 1000 cost!)
  -- MUST STAY status='ok' (NOT cost_gte_price) because cost check uses pre-discount list_net_price (4000)!
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  select 3, 9915000 + g, 9910023 + g,
         '2020-04-24 12:30:00'::timestamp + ((g - 1) || ' days')::interval,
         '2020-04-24 12:00:00'::timestamp + ((g - 1) || ' days')::interval,
         420, 3780, 0, '101Bistro', 1, false, '{"afa1_3_5":"420"}'::jsonb
  from generate_series(1, 10) g;

  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub)
  select 3, 9915000 + g, 1, 1,  4200, 'Test Discounted Valid adag', false from generate_series(1, 10) g
  union all
  select 3, 9915000 + g, 2, 1, -3780, 'Kedvezmény (90)', false from generate_series(1, 10) g;

  -- Newly launched / sparse dish (Test New Dish: only sold on last 2 days, qty=2) -> MUST be insufficient_data (NOT dog)
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  values
    (3, 9916001, 9910039, '2020-05-09 12:30:00', '2020-05-09 12:00:00', 4200, 0, 0, '101Bistro', 1, false, '{"afa1_3_5":"4200"}'::jsonb),
    (3, 9916002, 9910040, '2020-05-10 12:30:00', '2020-05-10 12:00:00', 4200, 0, 0, '101Bistro', 1, false, '{"afa1_3_5":"4200"}'::jsonb);
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9916001, 1, 1, 4200, 'Test New Dish adag', false),
    (3, 9916002, 1, 1, 4200, 'Test New Dish adag', false);

  -- Storno pair (+10000 / -10000) -> MUST be completely excluded
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  values
    (3, 9917001, 9910001, '2020-04-01 15:00:00', '2020-04-01 14:50:00',  10000, 0, 0, '101Bistro', 2, true, '{"afa1_3_5":"10000"}'::jsonb),
    (3, 9917002, 9910001, '2020-04-01 15:01:00', '2020-04-01 14:50:00', -10000, 0, 0, '101Bistro', -2, true, '{"afa1_3_5":"-10000"}'::jsonb);
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9917001, 1, 1,  10000, 'Test Ramen adag', false),
    (3, 9917002, 1, 1, -10000, 'Test Ramen adag', false);

  -- Internal tab (szemelyzet=1, 4200 Ft) -> excluded from regular sales & dishes, isolated in internal_tabs
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  values
    (3, 9918001, 9910001, '2020-04-01 16:00:00', '2020-04-01 15:50:00', 4200, 0, 0, '101Bistro', 1, false, '{"szemelyzet":"1","afa1_3_5":"4200"}'::jsonb);
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9918001, 1, 1, 4200, 'Test Ramen adag', false);

  -- Incrementally refresh menu summary tables for the newly inserted synthetic window
  perform analytics._refresh_menu_summaries(false);

  -- Run analytics.menu_matrix on synthetic window (Nettó)
  v_res := analytics.menu_matrix(
    p_from => '2020-04-01', p_to => '2020-05-10', p_net => true, p_restaurant_id => 3, p_merge_channels => true
  );

  -- T1a: Check all 6 unverified reasons exist & NEVER appear in matrix_items & ALWAYS have null margin
  for v_item in select elem from jsonb_array_elements(v_res->'unverified_items') elem loop
    if v_item->'unit_margin_net' <> 'null'::jsonb or v_item->'margin_pct' <> 'null'::jsonb then
      raise exception 'T1a FAIL: unverified item % exposed non-null margin', v_item;
    end if;
  end loop;

  if not exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = 'Test Zero Dish' and e->>'reason' = 'zero_cost') then
    raise exception 'T1a FAIL: Test Zero Dish not classified as zero_cost';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = 'Test Missing Cost Dish' and e->>'reason' = 'missing_cost') then
    raise exception 'T1a FAIL: Test Missing Cost Dish not classified as missing_cost';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = 'Test Too Low Dish' and e->>'reason' = 'cost_too_low') then
    raise exception 'T1a FAIL: Test Too Low Dish not classified as cost_too_low';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = 'Test Overprice Cost' and e->>'reason' = 'cost_gte_price') then
    raise exception 'T1a FAIL: Test Overprice Cost not classified as cost_gte_price';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = '!DC Test Menü' and e->>'reason' = 'set_menu') then
    raise exception 'T1a FAIL: !DC Test Menü not classified as set_menu';
  end if;
  select elem into v_item from jsonb_array_elements(v_res->'unverified_items') elem
  where elem->>'display_name' = 'Test Mixed Channel' and elem->>'reason' = 'channel_cost_mismatch';
  if v_item is null or jsonb_array_length(v_item->'variants') <> 2 then
    raise exception 'T1a FAIL: Test Mixed Channel not channel_cost_mismatch with 2 channel variants: %', v_item;
  end if;

  -- T1b: Heavily discounted valid dish MUST stay in matrix_items (NOT cost_gte_price!)
  if not exists (select 1 from jsonb_array_elements(v_res->'matrix_items') e where e->>'display_name' = 'Test Discounted Valid') then
    raise exception 'T1b FAIL: Test Discounted Valid was falsely rejected from matrix_items despite valid list price!';
  end if;
  if exists (select 1 from jsonb_array_elements(v_res->'unverified_items') e where e->>'display_name' = 'Test Discounted Valid') then
    raise exception 'T1b FAIL: Test Discounted Valid must not be in unverified_items';
  end if;

  -- T1c: Set menu vs other unverified split in summary
  if (v_res->'unverified_summary'->>'set_menu_count')::int <> 1
     or (v_res->'unverified_summary'->>'other_unverified_count')::int <> 5
     or (v_res->'unverified_summary'->>'over_30_pct_warning')::boolean <> true then
    raise exception 'T1c FAIL: unverified_summary unexpected: %', v_res->'unverified_summary';
  end if;
  raise notice 'T1 PASS: all 6 unverified reasons, list-price discount guard, set-menu split, and null-margin hard rule verified';

  -- T2a: Channel merge: Test Ramen merges dine-in (12) + Delivery (10) + TA (10) = qty 32, 3 variants; EBÉD stays separate (qty 10)
  select elem into v_item from jsonb_array_elements(v_res->'matrix_items') elem where elem->>'display_name' = 'Test Ramen';
  if v_item is null or (v_item->>'qty')::numeric <> 32 or (v_item->>'variant_count')::int <> 3 then
    raise exception 'T2a FAIL: Test Ramen merge expected qty=32, variants=3, got %', v_item;
  end if;
  if not exists (select 1 from jsonb_array_elements(v_res->'matrix_items') e where e->>'display_name' = 'EBÉD Test Ramen' and (e->>'qty')::numeric = 10) then
    raise exception 'T2a FAIL: EBÉD Test Ramen should remain separate with qty=10';
  end if;

  -- T2b: Newly launched dish -> insufficient_data (NOT dog)
  select elem into v_item from jsonb_array_elements(v_res->'matrix_items') elem where elem->>'display_name' = 'Test New Dish';
  if v_item is null or v_item->>'quadrant' <> 'insufficient_data' or (v_item->>'is_insufficient')::boolean <> true then
    raise exception 'T2b FAIL: Test New Dish expected quadrant=insufficient_data, got %', v_item;
  end if;
  -- Store 3 synthetic mains has only 3 comparable verified dishes (< 8) -> store_low_sample MUST be true!
  if (v_item->>'store_low_sample')::boolean <> true or (v_item->>'store_comparable_count')::int >= 8 then
    raise exception 'T2b FAIL: expected store_low_sample=true when comparable_count < 8, got %', v_item;
  end if;

  -- T2c: Exact reconciliation waterfall (both Nettó and Bruttó)
  foreach v_net_flag in array array[true, false] loop
    v_res := analytics.menu_matrix(
      p_from => '2020-04-01', p_to => '2020-05-10', p_net => v_net_flag, p_restaurant_id => 3, p_merge_channels => true
    );
    v_rec := v_res->'reconciliation';
    v_sum := (v_rec->>'verified_dishes')::numeric
           + (v_rec->>'unverified_dishes')::numeric
           + (v_rec->>'service_fee')::numeric
           + (v_rec->>'pos_tips')::numeric
           + (v_rec->>'packaging_deposit')::numeric
           + (v_rec->>'merch_voucher_other')::numeric
           + (v_rec->>'unallocated_discount')::numeric
           + (v_rec->>'rounding_and_unparsed')::numeric;
    if v_sum <> (v_rec->>'regular_total')::numeric then
      raise exception 'T2c FAIL (net=%): waterfall sum % <> regular_total %', v_net_flag, v_sum, v_rec->>'regular_total';
    end if;
    if (v_rec->>'regular_total')::numeric + (v_rec->>'internal_tabs')::numeric <> (v_rec->>'overview_total')::numeric then
      raise exception 'T2c FAIL (net=%): regular + internal <> overview: %', v_net_flag, v_rec;
    end if;
    if (v_rec->>'internal_receipts')::int <> 1 or (v_rec->>'regular_receipts')::int <> 45 or (v_rec->>'overview_receipts')::int <> 46 then
      raise exception 'T2c FAIL (net=%): receipt counts wrong (storno/internal): %', v_net_flag, v_rec;
    end if;
    -- Non-dishes must NEVER appear in matrix_items or unverified_items
    if exists (
      select 1 from jsonb_array_elements(v_res->'matrix_items' || v_res->'unverified_items') e
      where e->>'display_name' ~* '(szerviz|0tip|csomagol|t-shirt)'
    ) then
      raise exception 'T2c FAIL: non-dish leaked into dish lists';
    end if;
  end loop;
  raise notice 'T2 PASS: channel merging, EBÉD separation, new-dish insufficient_data, storno/internal exclusion, and exact reconciliation';

  -- ==============================================================================================
  -- T3: Attach Rate & Co-occurring Pairs on synthetic window
  -- ==============================================================================================
  v_ap := analytics.menu_attach_and_pairs(
    p_from => '2020-04-01', p_to => '2020-05-10', p_net => false, p_restaurant_id => 3, p_min_pair => 5
  );
  -- Dine-in has 34 main receipts (12 ReceiptA + 10 ReceiptB + 10 Discounted + 2 NewDish; 1 internal excluded)
  -- Of these 34:
  --   drink_rc = 12 (ReceiptA only; 0-Ft sub-item doesn't have drink)
  --   side_rc  = 12 (ReceiptA only! ReceiptB's 0-Ft Test Side Kimchi MUST NOT count as paid side attach!)
  --   addon_rc = 12 (ReceiptA's Extra Tojás (690) is_sub=true)
  select elem into v_row from jsonb_array_elements(v_ap->'attach_rows') elem where elem->>'channel' = 'dine_in';
  if v_row is null
     or (v_row->>'main_receipts')::int <> 34
     or (v_row->'drink'->>'attach_receipts')::int <> 12
     or (v_row->'side'->>'attach_receipts')::int <> 12
     or (v_row->'addon'->>'attach_receipts')::int <> 12 then
    raise exception 'T3a FAIL dine_in attach (0-Ft combo side must not count!): %', v_row;
  end if;

  -- Delivery has 11 main receipts (10 Delivery Ramen with + Evőpálcika + 1 Delivery Mixed Channel)
  -- + Evőpálcika (100) MUST NOT count as food add-on -> addon_rc = 0, drink_rc = 0, side_rc = 0!
  select elem into v_row from jsonb_array_elements(v_ap->'attach_rows') elem where elem->>'channel' = 'delivery';
  if v_row is null
     or (v_row->>'main_receipts')::int <> 11
     or (v_row->'drink'->>'attach_receipts')::int <> 0
     or (v_row->'addon'->>'attach_receipts')::int <> 0 then
    raise exception 'T3b FAIL delivery attach (chopsticks must not count as addon!): %', v_row;
  end if;

  -- Co-occurring pair: Test Ramen + Test Plum Soda appear together 12 times across 45 receipts -> lift > 1.05
  if not exists (
    select 1 from jsonb_array_elements(v_ap->'top_pairs') e
    where (e->>'item_a' = 'Test Plum Soda 0,3l' and e->>'item_b' = 'Test Ramen')
       or (e->>'item_a' = 'Test Ramen' and e->>'item_b' = 'Test Plum Soda 0,3l')
      and (e->>'co_receipts')::int = 12
      and (e->>'lift')::numeric > 1.05
  ) then
    raise exception 'T3c FAIL: expected Test Ramen + Test Plum Soda pair (co=12, lift>1.05), got %', v_ap->'top_pairs';
  end if;
  -- Non-dishes (packaging/tip/merch) must NEVER appear in top_pairs
  if exists (
    select 1 from jsonb_array_elements(v_ap->'top_pairs') e
    where (e->>'item_a' ~* '(szerviz|0tip|csomagol|t-shirt)')
       or (e->>'item_b' ~* '(szerviz|0tip|csomagol|t-shirt)')
  ) then
    raise exception 'T3c FAIL: non-dish appeared in top_pairs';
  end if;
  raise notice 'T3 PASS: dine-in/delivery split, 0-Ft combo & chopsticks exclusion, paid is_sub addon, and top pairs';

  -- ==============================================================================================
  -- T4: Independent SQL reconciliation on live production data across
  --     3 windows (7d, 30d, 90d) x (2 individual stores [1=Tigris, 3=Bistro] + Group [null])
  --     in BOTH Nettó (true) and Bruttó (false).
  -- ==============================================================================================
  v_allowed := analytics.scope_restaurants();
  foreach v_d in array array[7, 30, 90, 365] loop
    foreach v_rid in array array[null::int, 1, 3] loop
      foreach v_net_flag in array array[true, false] loop
        v_res := analytics.menu_matrix(p_days => v_d, p_net => v_net_flag, p_restaurant_id => v_rid);
        v_from := (v_res->>'from')::date;
        v_to   := (v_res->>'to')::date;
        v_rec  := v_res->'reconciliation';

        -- Independent direct recomputation from fruitsys.receipts + workdays
        with direct_r as (
          select
            rc.total,
            analytics._receipt_net(rc.total, rc.extra) as net_v,
            (analytics._classify_internal_tab(rc.vip, rc.extra, rc.table_name) is not null) as is_int
          from fruitsys.receipts rc
          join fruitsys.workdays w
            on w.id = rc.workday_id and w.restaurant_id = rc.restaurant_id
          where not rc.is_storno
            and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
            and (v_rid is null and rc.restaurant_id = any(v_allowed) or rc.restaurant_id = v_rid)
        )
        select
          round(coalesce(sum(case when v_net_flag then net_v else total end), 0)),
          round(coalesce(sum(case when v_net_flag then net_v else total end) filter (where is_int), 0)),
          count(*),
          count(*) filter (where is_int)
        into v_dir_ov, v_dir_int, v_dir_rc, v_dir_irc
        from direct_r;

        if (v_rec->>'overview_total')::numeric is distinct from v_dir_ov
           or (v_rec->>'internal_tabs')::numeric is distinct from v_dir_int
           or (v_rec->>'overview_receipts')::bigint is distinct from v_dir_rc
           or (v_rec->>'internal_receipts')::bigint is distinct from v_dir_irc then
          raise exception 'T4 FAIL (d=%, rid=%, net=%): rpc=% vs direct=(ov=%,int=%,rc=%,irc=%)',
            v_d, v_rid, v_net_flag, v_rec, v_dir_ov, v_dir_int, v_dir_rc, v_dir_irc;
        end if;

        v_sum := (v_rec->>'verified_dishes')::numeric
               + (v_rec->>'unverified_dishes')::numeric
               + (v_rec->>'service_fee')::numeric
               + (v_rec->>'pos_tips')::numeric
               + (v_rec->>'packaging_deposit')::numeric
               + (v_rec->>'merch_voucher_other')::numeric
               + (v_rec->>'unallocated_discount')::numeric
               + (v_rec->>'rounding_and_unparsed')::numeric;
        if v_sum <> (v_rec->>'regular_total')::numeric then
          raise exception 'T4 FAIL waterfall (d=%, rid=%, net=%): sum=% <> regular=%',
            v_d, v_rid, v_net_flag, v_sum, v_rec->>'regular_total';
        end if;

        -- Hard rule check on real production data: zero unverified items may expose non-null margin
        if exists (
          select 1 from jsonb_array_elements(v_res->'unverified_items') e
          where e->'unit_margin_net' <> 'null'::jsonb or e->'margin_pct' <> 'null'::jsonb
        ) then
          raise exception 'T4 FAIL: production unverified item exposed non-null margin (d=%, rid=%)', v_d, v_rid;
        end if;
      end loop;
    end loop;
  end loop;
  raise notice 'T4 PASS: live independent SQL reconciliation across 7d/30d/90d/365d x (Group, Tigris, Bistro) x (Net, Gross)';

  -- ==============================================================================================
  -- T6: Store-scoped median consistency (Group quadrant === Single-Store quadrant for EVERY dish)
  -- ==============================================================================================
  declare
    v_mismatch int;
  begin
    with grp as (
      select e->>'item_key' as k, e->>'quadrant' as q
      from jsonb_array_elements(analytics.menu_matrix(p_days => 90, p_net => true, p_restaurant_id => null)->'matrix_items') e
    ),
    singles as (
      select e->>'item_key' as k, e->>'quadrant' as q
      from unnest(v_allowed) as s(rid),
           lateral jsonb_array_elements(analytics.menu_matrix(p_days => 90, p_net => true, p_restaurant_id => s.rid)->'matrix_items') e
    )
    select count(*) into v_mismatch
    from grp g
    full outer join singles s using (k)
    where g.q is distinct from s.q;

    if v_mismatch <> 0 then
      raise exception 'T6 FAIL: % dishes have different quadrants between Group and Single-Store views', v_mismatch;
    end if;
    raise notice 'T6 PASS: 0 quadrant mismatches between Group view and Single-Store views across all stores';
  end;

  -- ==============================================================================================
  -- T5: Role isolation, cross-store 42501 on BOTH RPCs, postgres ownership, and grants
  -- ==============================================================================================
  -- 5a. admin invalid restaurant_id -> 42501 on both RPCs
  begin
    perform analytics.menu_matrix(p_days => 7, p_restaurant_id => 999);
    raise exception 'T5a FAIL: menu_matrix invalid restaurant_id=999 did not raise 42501';
  exception when sqlstate '42501' then null; end;
  begin
    perform analytics.menu_attach_and_pairs(p_days => 7, p_restaurant_id => 999);
    raise exception 'T5a FAIL: menu_attach_and_pairs invalid restaurant_id=999 did not raise 42501';
  exception when sqlstate '42501' then null; end;

  -- 5b. store_manager @ Bistro (3): own store & null succeed; Tigris (1) & Neo (2) raise 42501
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_sm, 'role', 'authenticated')::text, true);

  v_res := analytics.menu_matrix(p_days => 7);
  if (v_res->>'store_count')::int <> 1 or v_res->>'restaurant_name' <> '101 Bistro' then
    raise exception 'T5b FAIL: store_manager menu_matrix scope wrong: %', v_res->>'restaurant_name';
  end if;
  v_ap := analytics.menu_attach_and_pairs(p_days => 7, p_restaurant_id => 3);
  if (v_ap->>'store_count')::int <> 1 then
    raise exception 'T5b FAIL: store_manager menu_attach_and_pairs own store failed';
  end if;

  begin
    perform analytics.menu_matrix(p_days => 7, p_restaurant_id => 1);
    raise exception 'T5b FAIL: store_manager cross-store menu_matrix(1) did not raise 42501';
  exception when sqlstate '42501' then null; end;
  begin
    perform analytics.menu_attach_and_pairs(p_days => 7, p_restaurant_id => 2);
    raise exception 'T5b FAIL: store_manager cross-store menu_attach_and_pairs(2) did not raise 42501';
  exception when sqlstate '42501' then null; end;

  -- 5c. finance_audit: group & single-store read succeed on both RPCs
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_fin, 'role', 'authenticated')::text, true);

  v_res := analytics.menu_matrix(p_days => 7);
  if (v_res->>'store_count')::int < 2 then
    raise exception 'T5c FAIL: finance_audit expected group store_count >= 2';
  end if;
  v_ap := analytics.menu_attach_and_pairs(p_days => 7, p_restaurant_id => 1);
  if (v_ap->>'store_count')::int <> 1 then
    raise exception 'T5c FAIL: finance_audit single-store filter failed';
  end if;

  -- 5d. Unauthorized roles (restaurant_orderer, kitchen_staff) -> 42501 on BOTH RPCs
  foreach v_role_uid in array array[u_ord::text, u_kit::text] loop
    perform set_config('request.jwt.claim.sub', v_role_uid, true);
    perform set_config('request.jwt.claims', jsonb_build_object('sub', v_role_uid, 'role', 'authenticated')::text, true);
    begin
      perform analytics.menu_matrix(p_days => 7);
      raise exception 'T5d FAIL: unauthorized role % not rejected on menu_matrix', v_role_uid;
    exception when sqlstate '42501' then null; end;
    begin
      perform analytics.menu_attach_and_pairs(p_days => 7);
      raise exception 'T5d FAIL: unauthorized role % not rejected on menu_attach_and_pairs', v_role_uid;
    exception when sqlstate '42501' then null; end;
  end loop;

  -- 5e. Ownership & privilege audit
  foreach v_fn in array array[
    'menu_matrix', 'menu_attach_and_pairs', '_refresh_menu_summaries', '_menu_logic_fingerprint', 'refresh_all',
    '_menu_item_channel', '_menu_canon_name', '_menu_is_set_menu',
    '_menu_non_dish_bucket', '_menu_major_group', '_menu_vat_divisor'
  ] loop
    select pg_get_userbyid(p.proowner) into v_owner
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'analytics' and p.proname = v_fn;
    if v_owner <> 'postgres' then
      raise exception 'T5e FAIL: analytics.% owner = % (expected postgres)', v_fn, v_owner;
    end if;
  end loop;

  if has_function_privilege('anon', 'analytics.menu_matrix(date,date,boolean,int,int,boolean)', 'execute')
     or has_function_privilege('anon', 'analytics.menu_attach_and_pairs(date,date,boolean,int,int,int)', 'execute') then
    raise exception 'T5e FAIL: anon has EXECUTE on public menu RPCs';
  end if;
  if not has_function_privilege('authenticated', 'analytics.menu_matrix(date,date,boolean,int,int,boolean)', 'execute')
     or not has_function_privilege('authenticated', 'analytics.menu_attach_and_pairs(date,date,boolean,int,int,int)', 'execute') then
    raise exception 'T5e FAIL: authenticated missing EXECUTE on public menu RPCs';
  end if;
  if has_function_privilege('authenticated', 'analytics._menu_canon_name(text)', 'execute')
     or has_function_privilege('anon', 'analytics._menu_canon_name(text)', 'execute') then
    raise exception 'T5e FAIL: private helper _menu_canon_name must be revoked from anon/authenticated';
  end if;

  raise notice 'T5 PASS: role isolation, cross-store 42501, postgres ownership, and grants verified on both RPCs';
end $body$;

rollback;
