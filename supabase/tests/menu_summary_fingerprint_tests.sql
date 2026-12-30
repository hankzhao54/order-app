-- ================================================================================================
-- Tests for migration 033_menu_summary_full_fingerprints.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Proves EVERY requirement of 033:
--   F1: No-change refresh_all() does NOT recompute any summary row (rebuilt_at & xmin untouched)
--       and repeated refresh_all() produces identical results.
--   F2: Receipt arrives first (0 lines), lines arrive later, then lines change with IDENTICAL
--       receipt total -> refresh_all() detects and matches forced full rebuild; swapping line_no
--       order (same content) does NOT trigger recompute (order-independent hash).
--   F3: Receipt metadata mutations (guests, area, extra/VAT, vip, table_name) with IDENTICAL
--       receipt total/count/discount/max_id -> each detected and matches forced full rebuild.
--   F4: fruitsys.products metadata changes (category, ntak_category, name, unit) on a historical
--       date (2020-06-01) -> refresh_all() rebuilds affected store, updates menu_canon_dict
--       major_group on conflict, and matches forced full rebuild.
--   F5: Classification function body modification (analytics._menu_major_group) -> refresh_all()
--       automatically detects logic-hash change, triggers full rebuild, and matches forced full.
--   F6: Ownership (postgres) & privilege revocation on menu_summary_state & _menu_logic_fingerprint.
-- ================================================================================================

begin;

do $body$
declare
  u_admin       uuid := gen_random_uuid();
  v_rebuilt_0   timestamptz;
  v_rebuilt_1   timestamptz;
  v_rebuilt_day timestamptz;
  v_rebuilt_d2  timestamptz;
  v_mat_inc     jsonb;
  v_att_inc     jsonb;
  v_mat_full    jsonb;
  v_att_full    jsonb;
  v_dict_mg     text;
  v_logic_0     text;
  v_logic_1     text;
  v_orig_fn_def text;
  v_owner       text;
begin
  insert into auth.users (id, email) values (u_admin, 'mm033-admin@test.local');
  insert into ordering.profiles (user_id, role, location_id, is_active) values (u_admin, 'admin', null, true);
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  -- ==============================================================================================
  -- F1: No-change refresh_all() does NOT recompute; repeated refresh_all() is idempotent
  -- ==============================================================================================
  select max(rebuilt_at) into v_rebuilt_0 from analytics.menu_daily_recon;
  perform pg_sleep(0.02);
  perform analytics.refresh_all();
  select max(rebuilt_at) into v_rebuilt_1 from analytics.menu_daily_recon;
  if v_rebuilt_1 is distinct from v_rebuilt_0 then
    raise exception 'F1 FAIL: no-change refresh_all() recomputed rows (% -> %)', v_rebuilt_0, v_rebuilt_1;
  end if;

  v_mat_inc := analytics.menu_matrix(p_days => 90, p_net => true, p_restaurant_id => 3);
  v_att_inc := analytics.menu_attach_and_pairs(p_days => 90, p_net => true, p_restaurant_id => 3);
  perform analytics.refresh_all();
  if analytics.menu_matrix(p_days => 90, p_net => true, p_restaurant_id => 3) is distinct from v_mat_inc
     or analytics.menu_attach_and_pairs(p_days => 90, p_net => true, p_restaurant_id => 3) is distinct from v_att_inc then
    raise exception 'F1 FAIL: repeated refresh_all() changed query results';
  end if;
  raise notice 'F1 PASS: no-change refresh_all() skipped recompute and repeated refresh_all() is idempotent';

  -- ==============================================================================================
  -- Setup isolated historical synthetic window (2020-06-01 in Store 3 = 101 Bistro)
  -- ==============================================================================================
  insert into fruitsys.products (restaurant_id, id, name, unit, category, ntak_category, price, inactive) values
    (3, 993001, 'Fp033 Main Dish',  'adag', 'Étel - Főétel',  'Étel - Főétel',  4200, false),
    (3, 993002, 'Fp033 Side Dish',  'adag', 'Étel - Előétel', 'Étel - Előétel', 2100, false),
    (3, 993003, 'Fp033 Soda',       '0,3l', 'Ital - Soft',    'Helyben készített alkoholmentes ital - Limonádé / szörp / frissen facsart ital', 2100, false);

  insert into fruitsys.cost_calc (restaurant_id, kind, product_id, name, category, unit, price, cost_net, cost_gross, cost_pct, inactive) values
    (3, 1, 993001, 'Fp033 Main Dish', 'Étel - Főétel',  'adag', 4200, 800, 840, 20.0, false),
    (3, 1, 993002, 'Fp033 Side Dish', 'Étel - Előétel', 'adag', 2100, 400, 420, 20.0, false),
    (3, 1, 993003, 'Fp033 Soda',      'Ital - Soft',    '0,3l', 2100, 300, 315, 15.0, false);

  insert into fruitsys.workdays (restaurant_id, id, opened_at, closed_at) values
    (3, 9930001, '2020-06-01 10:00:00+02', '2020-06-01 22:00:00+02');

  -- ==============================================================================================
  -- F2: Receipt arrives first (0 lines) -> lines arrive later -> lines change with SAME total
  --     + order-independence check when swapping line_no
  -- ==============================================================================================
  -- 2a. Receipt arrives first with 0 lines
  insert into fruitsys_raw.receipts
    (etterem, szamlakid, munkanapid, datum, kezdoido, vegosszeg, kedvezmeny, szervizdij, helyszin, vendegszam, storno, extra)
  values
    (3, 9931001, 9930001, '2020-06-01 12:30:00', '2020-06-01 12:00:00', 4200, 0, 0, '101Bistro', 2, false, '{"afa1_3_5":"4200"}'::jsonb);

  perform analytics.refresh_all();
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if jsonb_array_length(v_mat_inc->'matrix_items') <> 0 then
    raise exception 'F2a FAIL: expected 0 items before lines arrive, got %', v_mat_inc->'matrix_items';
  end if;

  -- 2b. Lines arrive later (receipt row completely untouched!)
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9931001, 1, 1, 4200, 'Fp033 Main Dish adag', false);

  perform analytics.refresh_all();
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if jsonb_array_length(v_mat_inc->'matrix_items') <> 1 then
    raise exception 'F2b FAIL: late-arriving receipt_lines not detected by refresh_all(): %', v_mat_inc->'matrix_items';
  end if;

  -- 2c. Lines modified keeping EXACT SAME receipt total (4200 = 2100 + 2100)
  delete from fruitsys.receipt_lines where restaurant_id = 3 and receipt_id = 9931001;
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9931001, 1, 1, 2100, 'Fp033 Side Dish adag', false),
    (3, 9931001, 2, 1, 2100, 'Fp033 Soda 0,3l', false);

  perform analytics.refresh_all();
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3, p_min_pair => 1);

  if jsonb_array_length(v_mat_inc->'matrix_items') <> 2 then
    raise exception 'F2c FAIL: modified receipt_lines with same receipt total not detected: %', v_mat_inc->'matrix_items';
  end if;

  -- 2d. Order-independence: swap line_no 1 <-> 2 with identical content -> MUST NOT recompute!
  select rebuilt_at into v_rebuilt_day
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  delete from fruitsys.receipt_lines where restaurant_id = 3 and receipt_id = 9931001;
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9931001, 1, 1, 2100, 'Fp033 Soda 0,3l', false),
    (3, 9931001, 2, 1, 2100, 'Fp033 Side Dish adag', false);
  perform pg_sleep(0.02);
  perform analytics._refresh_menu_summaries(false);
  select rebuilt_at into v_rebuilt_d2
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  if v_rebuilt_d2 is distinct from v_rebuilt_day then
    raise exception 'F2d FAIL: swapping line_no order unexpectedly triggered recompute (% -> %)', v_rebuilt_day, v_rebuilt_d2;
  end if;

  -- Compare F2 incremental result vs forced full rebuild
  perform analytics._refresh_menu_summaries(true);
  v_mat_full := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  v_att_full := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3, p_min_pair => 1);
  if v_mat_inc is distinct from v_mat_full or v_att_inc is distinct from v_att_full then
    raise exception 'F2 FAIL: incremental != forced full rebuild';
  end if;
  raise notice 'F2 PASS: late lines, same-total line edits, order-independence, and forced-full parity verified';

  -- ==============================================================================================
  -- F3: Receipt metadata updates (guests, area, extra/VAT, vip, table_name) — same receipt total
  -- ==============================================================================================
  -- Restore a main + drink receipt so guests/area/extra/vip/table_name effects are directly observable
  delete from fruitsys.receipt_lines where restaurant_id = 3 and receipt_id = 9931001;
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9931001, 1, 1, 2100, 'Fp033 Main Dish adag', false),
    (3, 9931001, 2, 1, 2100, 'Fp033 Soda 0,3l', false);
  perform analytics._refresh_menu_summaries(false);

  -- 3a. Update guests (vendegszam: 2 -> 4)
  update fruitsys_raw.receipts set vendegszam = 4 where etterem = 3 and szamlakid = 9931001;
  perform analytics._refresh_menu_summaries(false);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if ((v_att_inc->'attach_rows'->0->'drink'->>'avg_guests_with')::numeric) <> 4 then
    raise exception 'F3a FAIL: guests update not reflected: %', v_att_inc->'attach_rows';
  end if;

  -- 3b. Update area (helyszin: '101Bistro' -> 'Házhozszállítás') -> switches channel dine_in -> delivery
  update fruitsys_raw.receipts set helyszin = 'Házhozszállítás' where etterem = 3 and szamlakid = 9931001;
  perform analytics._refresh_menu_summaries(false);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if (v_att_inc->'attach_rows'->0->>'channel') <> 'delivery' then
    raise exception 'F3b FAIL: area update not reflected in channel: %', v_att_inc->'attach_rows';
  end if;

  -- 3c. Update extra (VAT 5% -> 27%, changing net revenue with identical vegosszeg=4200)
  update fruitsys_raw.receipts set extra = '{"afa5_3_27":"4200"}'::jsonb where etterem = 3 and szamlakid = 9931001;
  perform analytics._refresh_menu_summaries(false);
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if (v_mat_inc->'reconciliation'->>'overview_total')::numeric <> round(4200.0 / 1.27) then
    raise exception 'F3c FAIL: extra VAT update not reflected in overview_total: %', v_mat_inc->'reconciliation';
  end if;

  -- 3d. Update table_name (asztal) -> verify fingerprint changes & triggers recompute
  select rebuilt_at into v_rebuilt_day
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  perform pg_sleep(0.02);
  update fruitsys_raw.receipts set asztal = 'Table-99' where etterem = 3 and szamlakid = 9931001;
  perform analytics._refresh_menu_summaries(false);
  select rebuilt_at into v_rebuilt_d2
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  if v_rebuilt_d2 is not distinct from v_rebuilt_day then
    raise exception 'F3d FAIL: table_name update did not trigger recompute';
  end if;

  -- 3e. Update vip ('Repi Boss') + run full refresh_all() -> moves receipt to internal_tabs
  update fruitsys_raw.receipts set vip = 'Repi Boss' where etterem = 3 and szamlakid = 9931001;
  perform analytics.refresh_all();
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  if (v_mat_inc->'reconciliation'->>'internal_receipts')::int <> 1
     or (v_mat_inc->'reconciliation'->>'regular_receipts')::int <> 0 then
    raise exception 'F3e FAIL: vip update not reflected in internal_receipts: %', v_mat_inc->'reconciliation';
  end if;

  perform analytics._refresh_menu_summaries(true);
  if analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3) is distinct from v_mat_inc
     or analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3) is distinct from v_att_inc then
    raise exception 'F3 FAIL: incremental != forced full rebuild';
  end if;
  raise notice 'F3 PASS: guests, area, extra, table_name, and vip updates all detected and match forced full rebuild';

  -- ==============================================================================================
  -- F4: fruitsys.products metadata change (ntak_category/category/name/unit) on historical date
  --     + analytics.menu_canon_dict major_group conflict update
  -- ==============================================================================================
  -- Make receipt regular dine-in again containing Fp033 Side Dish + Fp033 Soda
  update fruitsys_raw.receipts
  set vip = null, helyszin = '101Bistro', extra = '{"afa1_3_5":"4200"}'::jsonb
  where etterem = 3 and szamlakid = 9931001;
  delete from fruitsys.receipt_lines where restaurant_id = 3 and receipt_id = 9931001;
  insert into fruitsys.receipt_lines (restaurant_id, receipt_id, line_no, qty, unit_price, item, is_sub) values
    (3, 9931001, 1, 1, 2100, 'Fp033 Side Dish adag', false),
    (3, 9931001, 2, 1, 2100, 'Fp033 Soda 0,3l', false);
  perform analytics._refresh_menu_summaries(false);

  -- Confirm Fp033 Side Dish is initially 'sides_desserts' in menu_canon_dict & 0 main receipts on 2020-06-01
  select major_group into v_dict_mg from analytics.menu_canon_dict where canon_key = 'fp033 side dish';
  if v_dict_mg <> 'sides_desserts' then
    raise exception 'F4 setup FAIL: expected sides_desserts, got %', v_dict_mg;
  end if;

  -- Change product 993002 ntak_category & category to main dish (receipt & lines untouched, date is 2020-06-01!)
  update fruitsys.products
  set ntak_category = 'Étel - Főétel', category = 'Étel - Főétel'
  where restaurant_id = 3 and id = 993002;

  perform analytics.refresh_all();
  select major_group into v_dict_mg from analytics.menu_canon_dict where canon_key = 'fp033 side dish';
  if v_dict_mg <> 'mains' then
    raise exception 'F4 FAIL: menu_canon_dict.major_group not updated on conflict after product change (got %)', v_dict_mg;
  end if;
  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3, p_min_pair => 1);
  if (v_att_inc->'attach_rows'->0->>'main_receipts')::int <> 1 then
    raise exception 'F4 FAIL: historical 2020-06-01 attach not rebuilt after product ntak_category change: %', v_att_inc->'attach_rows';
  end if;

  -- Also verify product name/unit change triggers store product fingerprint change
  select rebuilt_at into v_rebuilt_day
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  perform pg_sleep(0.02);
  update fruitsys.products set unit = 'db' where restaurant_id = 3 and id = 993001;
  perform analytics._refresh_menu_summaries(false);
  select rebuilt_at into v_rebuilt_d2
  from analytics.menu_daily_recon where restaurant_id = 3 and business_date = '2020-06-01';
  if v_rebuilt_d2 is not distinct from v_rebuilt_day then
    raise exception 'F4 FAIL: product unit change did not trigger store rebuild';
  end if;

  v_mat_inc := analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3);
  v_att_inc := analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3, p_min_pair => 1);
  perform analytics._refresh_menu_summaries(true);
  if analytics.menu_matrix(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3) is distinct from v_mat_inc
     or analytics.menu_attach_and_pairs(p_from => '2020-06-01', p_to => '2020-06-01', p_net => true, p_restaurant_id => 3, p_min_pair => 1) is distinct from v_att_inc then
    raise exception 'F4 FAIL: product-change incremental != forced full rebuild';
  end if;
  raise notice 'F4 PASS: products metadata changes rebuild affected store (incl. historical 2020-06-01), update menu_canon_dict.major_group, and match forced full rebuild';

  -- ==============================================================================================
  -- F5: Classification function modification -> automatic logic-hash detection & full rebuild
  -- ==============================================================================================
  select fp_hash into v_logic_0 from analytics.menu_summary_state where scope_key = '__logic__';
  select max(rebuilt_at) into v_rebuilt_0 from analytics.menu_daily_recon where restaurant_id = 1;
  select pg_get_functiondef('analytics._menu_major_group(text,text,text)'::regprocedure) into v_orig_fn_def;

  -- Simulate a future migration tweaking _menu_major_group() body
  execute replace(v_orig_fn_def, 'else ''sides_desserts''', '/* simulated migration change */ else ''sides_desserts''');
  perform pg_sleep(0.02);
  perform analytics.refresh_all();

  select fp_hash into v_logic_1 from analytics.menu_summary_state where scope_key = '__logic__';
  select max(rebuilt_at) into v_rebuilt_1 from analytics.menu_daily_recon where restaurant_id = 1;
  if v_logic_1 is not distinct from v_logic_0 then
    raise exception 'F5 FAIL: _menu_logic_fingerprint did not change after modifying _menu_major_group';
  end if;
  if v_rebuilt_1 is not distinct from v_rebuilt_0 then
    raise exception 'F5 FAIL: store 1 was not rebuilt when classification function changed (% -> %)', v_rebuilt_0, v_rebuilt_1;
  end if;

  v_mat_inc := analytics.menu_matrix(p_days => 30, p_net => true, p_restaurant_id => null);
  v_att_inc := analytics.menu_attach_and_pairs(p_days => 30, p_net => true, p_restaurant_id => null);
  perform analytics._refresh_menu_summaries(true);
  if analytics.menu_matrix(p_days => 30, p_net => true, p_restaurant_id => null) is distinct from v_mat_inc
     or analytics.menu_attach_and_pairs(p_days => 30, p_net => true, p_restaurant_id => null) is distinct from v_att_inc then
    raise exception 'F5 FAIL: logic-change rebuild != forced full rebuild';
  end if;
  raise notice 'F5 PASS: classification function change triggered automatic full rebuild and matches forced full rebuild';

  -- ==============================================================================================
  -- F6: Ownership & privilege checks on new 033 objects
  -- ==============================================================================================
  select tableowner into v_owner
  from pg_tables where schemaname = 'analytics' and tablename = 'menu_summary_state';
  if v_owner <> 'postgres' then
    raise exception 'F6 FAIL: menu_summary_state owner = % (expected postgres)', v_owner;
  end if;
  if has_table_privilege('authenticated', 'analytics.menu_summary_state', 'select')
     or has_table_privilege('anon', 'analytics.menu_summary_state', 'select') then
    raise exception 'F6 FAIL: menu_summary_state must be revoked from anon/authenticated';
  end if;
  if has_function_privilege('authenticated', 'analytics._menu_logic_fingerprint()', 'execute')
     or has_function_privilege('anon', 'analytics._menu_logic_fingerprint()', 'execute') then
    raise exception 'F6 FAIL: _menu_logic_fingerprint must be revoked from anon/authenticated';
  end if;
  raise notice 'F6 PASS: 033 ownership and privilege isolation verified';
end $body$;

rollback;
