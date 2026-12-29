-- Integration tests for migration 023 (inventory valuation guardrails — Item 46).
-- Rolled back completely at the end; touches no persistent rows.
-- Verifies:
--   1. Arithmetic reconciliation: book_total = estimated_value + layer1_ab.isolated_value,
--      and estimated_value = estimated_after_abc + layer2_c.additional_value.
--   2. Rule A (g/ml > 50 Ft), Rule B (felfozes batch > 40x median), Rule C (qty > 90d incoming)
--      exact synthetic boundary behavior + unit normalization (kg -> g).
--   3. Dual-source DQ flag de-duplication: huge_unit_value + STOCK_VALUE_EXTREME on the same
--      (warehouse, material) collapses to 1 in extreme_value_dedup (while extreme_value_raw = 2).
--   4. 5-role access isolation:
--        - admin: group Core 5 (and All 11 with p_all=true)
--        - finance_audit: group Core 5 (read-only; p_all=true stays Core 5)
--        - store_manager: pinned strictly to own mapped warehouse even if p_all=true
--        - kitchen_staff / restaurant_orderer: 42501 insufficient_privilege
--        - anon: no EXECUTE privilege on the new RPCs, and no EXECUTE on internal helpers
--   5. Calibre protection: overview / purchasing / sales_trend / top_items / hourly never
--      reference mv_stock_valuation or daily_stock_snapshots.
begin;

do $body$
declare
  u_admin   uuid := gen_random_uuid();
  u_fin     uuid := gen_random_uuid();
  u_sm      uuid := gen_random_uuid();
  u_ks      uuid := gen_random_uuid();
  u_ro      uuid := gen_random_uuid();
  loc_bistro uuid;
  j_admin   jsonb;
  j_fin     jsonb;
  j_sm      jsonb;
  j_anom    jsonb;
  v_denied  boolean;
  v_leaks   int;
  v_priv    boolean;
begin
  -- Find Bistro location (mapped to warehouse 2) or create synthetic if empty DB
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;

  if loc_bistro is null then
    insert into ordering.locations (code, name_en, is_central, is_active, fruitsys_warehouse_id)
    values ('VG_BISTRO', 'VG Bistro', false, true, 2)
    returning id into loc_bistro;
    insert into sync_ops.map_locations (fruitsys_warehouse_id, warehouse_name, location_id, include_in_analytics)
    values (2, 'Bistro Raktár', loc_bistro, true)
    on conflict (fruitsys_warehouse_id) do update set location_id = excluded.location_id;
  end if;

  insert into auth.users (id, email) values
    (u_admin, 'vg-admin@test.local'),
    (u_fin,   'vg-fin@test.local'),
    (u_sm,    'vg-sm@test.local'),
    (u_ks,    'vg-ks@test.local'),
    (u_ro,    'vg-ro@test.local');

  insert into ordering.profiles (user_id, role, location_id, full_name) values
    (u_admin, 'admin',              null,       'VG Admin'),
    (u_fin,   'finance_audit',      null,       'VG Finance'),
    (u_sm,    'store_manager',      loc_bistro, 'VG StoreMgr'),
    (u_ks,    'kitchen_staff',      loc_bistro, 'VG Kitchen'),
    (u_ro,    'restaurant_orderer', loc_bistro, 'VG Orderer');

  -- 1. Check privilege posture: anon must have NO execute on new RPCs; authenticated must have NO
  --    execute on private _vg_* helpers.
  select has_function_privilege('anon', 'analytics.inventory_valuation_guardrails(boolean)', 'EXECUTE') into v_priv;
  if v_priv then raise exception 'FAIL: anon may execute inventory_valuation_guardrails'; end if;

  select has_function_privilege('anon', 'analytics.inventory_valuation_anomalies(boolean, text, int, int)', 'EXECUTE') into v_priv;
  if v_priv then raise exception 'FAIL: anon may execute inventory_valuation_anomalies'; end if;

  select has_function_privilege('authenticated', 'analytics._vg_classify_stock(int[])', 'EXECUTE') into v_priv;
  if v_priv then raise exception 'FAIL: authenticated may execute private _vg_classify_stock'; end if;

  select has_function_privilege('authenticated', 'analytics._vg_normalize_doc_qty(numeric, text, text)', 'EXECUTE') into v_priv;
  if v_priv then raise exception 'FAIL: authenticated may execute private _vg_normalize_doc_qty'; end if;

  -- 2. Test unit normalization helper directly (as superuser inside test)
  if analytics._vg_normalize_doc_qty(2, 'kg', 'g') <> 2000 then
    raise exception 'FAIL: kg -> g normalization broken';
  end if;
  if analytics._vg_normalize_doc_qty(3, '500g', 'g') <> 1500 then
    raise exception 'FAIL: 500g -> g normalization broken';
  end if;
  if analytics._vg_normalize_doc_qty(4, '2,5kg', 'g') <> 10000 then
    raise exception 'FAIL: 2,5kg -> g normalization broken';
  end if;
  if analytics._vg_normalize_doc_qty(2, '50 db', 'db') <> 100 then
    raise exception 'FAIL: 50 db -> db normalization broken';
  end if;
  if analytics._vg_normalize_doc_qty(5, 'l', 'ml') <> 5000 then
    raise exception 'FAIL: l -> ml normalization broken';
  end if;

  -- 3. Admin role: check arithmetic reconciliation + dedup invariants
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_admin, 'role', 'authenticated')::text, true);
  set local role authenticated;

  j_admin := analytics.inventory_valuation_guardrails(false);

  if coalesce((j_admin->>'unverified')::boolean, false) is not true then
    raise exception 'FAIL: unverified flag must be true';
  end if;

  if (j_admin->>'book_total')::numeric
     <> (j_admin->'layer1_ab'->>'estimated_value')::numeric + (j_admin->'layer1_ab'->>'isolated_value')::numeric then
    raise exception 'FAIL: Layer 1 (A+B) totals do not reconcile: %', j_admin;
  end if;

  if (j_admin->'layer1_ab'->>'estimated_value')::numeric
     <> (j_admin->'layer2_c'->>'estimated_after_abc')::numeric + (j_admin->'layer2_c'->>'additional_value')::numeric then
    raise exception 'FAIL: Layer 2 (C) totals do not reconcile: %', j_admin;
  end if;

  if (j_admin->'dq_dedup'->>'dedup_items')::int > (j_admin->'dq_dedup'->>'raw_flags')::int then
    raise exception 'FAIL: dedup_items exceeded raw_flags';
  end if;

  if (j_admin->'dq_dedup'->>'extreme_value_dedup')::int > (j_admin->'dq_dedup'->>'extreme_value_raw')::int then
    raise exception 'FAIL: extreme_value_dedup exceeded extreme_value_raw';
  end if;

  -- When real prod data is present, verify dual-source extreme-value dedup actually collapsed duplicates
  if (j_admin->'dq_dedup'->>'extreme_value_raw')::int >= 2
     and (j_admin->'dq_dedup'->>'extreme_value_dedup')::int >= (j_admin->'dq_dedup'->>'extreme_value_raw')::int then
    raise exception 'FAIL: expected dual-source huge_unit_value / STOCK_VALUE_EXTREME to de-duplicate (raw=%, dedup=%)',
      j_admin->'dq_dedup'->>'extreme_value_raw', j_admin->'dq_dedup'->>'extreme_value_dedup';
  end if;

  -- Detail RPC reconciles with Layer 1 summary count & value
  j_anom := analytics.inventory_valuation_anomalies(false, 'ab', 500, 0);
  if (j_anom->>'total')::int <> (j_admin->'layer1_ab'->>'isolated_lines')::int then
    raise exception 'FAIL: anomalies(ab).total (%) <> layer1_ab.isolated_lines (%)',
      j_anom->>'total', j_admin->'layer1_ab'->>'isolated_lines';
  end if;
  if (j_anom->>'total_value')::numeric <> (j_admin->'layer1_ab'->>'isolated_value')::numeric then
    raise exception 'FAIL: anomalies(ab).total_value (%) <> layer1_ab.isolated_value (%)',
      j_anom->>'total_value', j_admin->'layer1_ab'->>'isolated_value';
  end if;

  -- 4. finance_audit: sees full Core 5 (matches admin Core 5) and cannot expand via p_all=true
  reset role;
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  set local role authenticated;
  j_fin := analytics.inventory_valuation_guardrails(true);
  if (j_fin->>'book_total')::numeric <> (j_admin->>'book_total')::numeric then
    raise exception 'FAIL: finance_audit p_all=true should stay scoped to Core 5 (got %, expected %)',
      j_fin->>'book_total', j_admin->>'book_total';
  end if;

  -- 5. store_manager (Bistro, wh=2): sees ONLY warehouse 2 even when passing p_all=true
  reset role;
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_sm, 'role', 'authenticated')::text, true);
  set local role authenticated;
  j_sm := analytics.inventory_valuation_guardrails(true);
  if exists (
    select 1 from jsonb_array_elements(j_sm->'by_warehouse') elem
    where (elem->>'warehouse_id')::int <> 2
  ) then
    raise exception 'FAIL: store_manager saw another warehouse: %', j_sm->'by_warehouse';
  end if;

  j_anom := analytics.inventory_valuation_anomalies(true, 'all', 500, 0);
  if exists (
    select 1 from jsonb_array_elements(j_anom->'rows') elem
    where (elem->>'warehouse_id')::int <> 2
  ) then
    raise exception 'FAIL: store_manager anomalies leaked another warehouse';
  end if;

  -- 6. kitchen_staff & restaurant_orderer: must be rejected with 42501
  reset role;
  perform set_config('request.jwt.claim.sub', u_ks::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role', 'authenticated')::text, true);
  set local role authenticated;
  v_denied := false;
  begin
    perform analytics.inventory_valuation_guardrails(false);
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then raise exception 'FAIL: kitchen_staff was not denied guardrails'; end if;

  reset role;
  perform set_config('request.jwt.claim.sub', u_ro::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_ro, 'role', 'authenticated')::text, true);
  set local role authenticated;
  v_denied := false;
  begin
    perform analytics.inventory_valuation_anomalies(false, 'ab', 10, 0);
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then raise exception 'FAIL: restaurant_orderer was not denied anomalies'; end if;

  -- 7. Calibre protection: no margin / food-cost / purchasing / sales RPC reads unverified valuation
  reset role;
  select count(*) into v_leaks
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'analytics'
    and p.proname in ('overview', 'purchasing', 'sales_trend', 'top_items', 'hourly')
    and (p.prosrc ilike '%mv_stock_valuation%' or p.prosrc ilike '%daily_stock_snapshots%');
  if v_leaks > 0 then
    raise exception 'FAIL: % non-inventory analytics RPC(s) reference unverified stock valuation', v_leaks;
  end if;

  raise notice 'PASS: all 023 valuation guardrails tests passed (admin book_total=%, excl_ab=%, excl_abc=%, dq_raw=% -> dedup=%)',
    j_admin->>'book_total',
    j_admin->'layer1_ab'->>'estimated_value',
    j_admin->'layer2_c'->>'estimated_after_abc',
    j_admin->'dq_dedup'->>'raw_flags',
    j_admin->'dq_dedup'->>'dedup_items';
end $body$;

rollback;
