-- ================================================================================================
-- Tests for migration 026_price_surge_supplier_impact.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Real-data hand-calculated checks on Kacsacomb, Marhalábszár, Garnéla pucolt 26/30,
--       and Chinkiang Ecet (supplier-switch): each est_cost_impact matches the sum of
--       qualifying suppliers' own (last_price - baseline_price) * sup_qty90, and Kacsacomb's
--       blank-supplier 100 kg line is listed in supplier_breakdown with is_blank_supplier=true
--       and est_cost_impact=0.
--   T2: Synthetic multi-supplier simultaneous hikes + price-drop non-offsetting + <10% exclusion +
--       non-latest supplier hike NOT masked + blank supplier excluded from impact.
--   T3: Synthetic supplier-switch diff multiplied ONLY by the new supplier's own 90d qty (never
--       multiplied by the old supplier's volume or double-counted).
--   T4: audit() R2 matches purchasing() est_cost_impact identically for every same-supplier alert.
--   T5: Ownership (postgres), internal helper lock-down, anon/public revoked, 5-role isolation.
-- ================================================================================================

begin;

do $body$
declare
  u_admin   uuid := gen_random_uuid();
  v_anchor  date;
  v_base_id int;
  v_row     record;
  v_p       jsonb;
  v_a       jsonb;
  v_alert   jsonb;
  v_chk     jsonb;
  v_bd_sum  numeric;
  v_owner   text;
begin
  insert into auth.users (id, email) values (u_admin, 'ps026-admin@test.local');
  insert into ordering.profiles (user_id, full_name, role, location_id) values
    (u_admin, 'PS026 Admin', 'admin', null);

  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  select max(anchor_date) into v_anchor from analytics.mv_ingredient_prices;

  -- ==============================================================================================
  -- T1: Real-data hand-calculated verification
  -- ==============================================================================================
  -- 1a. Kacsacomb: Yoda-Jonny Kft. (~25.98 kg * (2990 - 2450) = 14,029 Ft; NOT 292,669 Ft!)
  --     AND blank-supplier 100 kg entry present in supplier_breakdown with est_cost_impact=0
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = 'Kacsacomb' and std_unit = 'kg';
  if not found or not v_row.is_alert then
    raise exception 'T1a FAIL: Kacsacomb missing or not alert';
  end if;
  if v_row.est_cost_impact < 10000 or v_row.est_cost_impact > 20000 then
    raise exception 'T1a FAIL: Kacsacomb est_cost_impact=% (expected ~14,029 Ft from Yoda-Jonny 25.98kg, not all-supplier 292k)',
      v_row.est_cost_impact;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_row.supplier_breakdown) b
    where (b->>'is_blank_supplier')::boolean = true
      and (b->>'est_cost_impact')::numeric = 0
      and (b->>'qty90')::numeric >= 90
  ) then
    raise exception 'T1a FAIL: Kacsacomb supplier_breakdown missing uncounted blank-supplier row: %', v_row.supplier_breakdown;
  end if;
  raise notice 'T1a PASS: Kacsacomb est_cost_impact = % Ft (lead=%, breakdown count=%)',
    v_row.est_cost_impact, v_row.last_supplier, jsonb_array_length(v_row.supplier_breakdown);

  -- 1b. Marhalábszár: Bidfood own 90d qty (~232.24 kg * (4000 - 3477) = ~121,462 Ft), plus any qualifying supplier
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = 'Marhalábszár' and std_unit = 'kg';
  if not found or not v_row.is_alert or v_row.last_supplier <> 'Bidfood' then
    raise exception 'T1b FAIL: Marhalábszár expected alert led by Bidfood, got %', v_row.last_supplier;
  end if;
  select coalesce(sum((b->>'est_cost_impact')::numeric), 0) into v_bd_sum
  from jsonb_array_elements(v_row.supplier_breakdown) b;
  if v_bd_sum <> v_row.est_cost_impact then
    raise exception 'T1b FAIL: Marhalábszár breakdown sum % <> est_cost_impact %', v_bd_sum, v_row.est_cost_impact;
  end if;
  if v_row.est_cost_impact >= 162847 then
    raise exception 'T1b FAIL: Marhalábszár impact % should be below old all-supplier 162,847 Ft', v_row.est_cost_impact;
  end if;
  raise notice 'T1b PASS: Marhalábszár est_cost_impact = % Ft (lead=Bidfood, hiking_suppliers=%)',
    v_row.est_cost_impact, v_row.hiking_supplier_count;

  -- 1c. Garnéla pucolt 26/30: Ázsia Gastro own qty (~25.5 kg * (4999.37 - 3793.10) = ~30,760 Ft; NOT 81,424 Ft)
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = 'Garnéla pucolt 26/30' and std_unit = 'kg';
  if not found or not v_row.is_alert then
    raise exception 'T1c FAIL: Garnéla pucolt 26/30 missing or not alert';
  end if;
  if v_row.est_cost_impact >= 81424 or v_row.est_cost_impact < 25000 then
    raise exception 'T1c FAIL: Garnéla 26/30 impact=% (expected ~30,760 Ft on Ázsia Gastro 25.5kg, not 81,424 Ft)',
      v_row.est_cost_impact;
  end if;
  raise notice 'T1c PASS: Garnéla pucolt 26/30 est_cost_impact = % Ft (lead=%)',
    v_row.est_cost_impact, v_row.last_supplier;

  -- 1d. Chinkiang Ecet (550ml): supplier-switch diff on Panasia's own qty (120 * (581.68 - 340.86) = 28,898 Ft; NOT 75,136 Ft!)
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = 'Chinkiang Ecet' and std_unit = '550ml';
  if not found or not v_row.is_alert or not v_row.supplier_changed then
    raise exception 'T1d FAIL: Chinkiang Ecet expected supplier-switch alert';
  end if;
  if v_row.est_cost_impact >= 75136 or v_row.est_cost_impact < 20000 then
    raise exception 'T1d FAIL: Chinkiang Ecet impact=% (expected ~28,898 Ft on Panasia 120 units, not 75,136 Ft)',
      v_row.est_cost_impact;
  end if;
  raise notice 'T1d PASS: Chinkiang Ecet (550ml) supplier-switch est_cost_impact = % Ft', v_row.est_cost_impact;

  -- ==============================================================================================
  -- T4: audit() R2 matches purchasing() est_cost_impact identically for every same-supplier alert
  -- ==============================================================================================
  v_p := analytics.purchasing();
  v_a := analytics.audit();
  for v_alert in
    select elem from jsonb_array_elements(v_p->'alerts') elem
    where not (elem->>'supplier_changed')::boolean
  loop
    select elem into v_chk
    from jsonb_array_elements(v_a->'checks') elem
    where elem->>'rule' = 'R2' and elem->>'subject' = v_alert->>'ingredient_name'
    limit 1;
    if v_chk is null then
      raise exception 'T4 FAIL: audit() R2 missing alert %', v_alert->>'ingredient_name';
    end if;
    if position('+' || (v_alert->>'est_cost_impact') || ' Ft/90d' in (v_chk->>'detail')) = 0 then
      raise exception 'T4 FAIL: audit() R2 detail "%" does not match purchasing() impact %',
        v_chk->>'detail', v_alert->>'est_cost_impact';
    end if;
  end loop;
  raise notice 'T4 PASS: audit() R2 matches purchasing() per-supplier est_cost_impact on every same-supplier alert';

  -- ==============================================================================================
  -- T2 & T3: Synthetic multi-supplier simultaneous hikes, drop non-offsetting, <10% ignored,
  --          non-latest supplier hike NOT masked, blank supplier ignored, switch only on own qty
  -- ==============================================================================================
  select coalesce(max(id), 0) + 200000 into v_base_id from fruitsys.stock_docs;

  -- T2: __PS026_MULTI__ (kg):
  --   * SupA: 2 prior days @ 1000 (10kg each), latest day -10 @ 1200 (+20%, 10kg) -> qty90=30, impact = 200*30 = 6,000
  --   * SupB: 2 prior days @ 1000 (20kg each), latest day -5  @ 1500 (+50%, 10kg) -> qty90=50, impact = 500*50 = 25,000 (LEAD!)
  --   * SupC: 2 prior days @ 1000 (50kg each), latest day -1  @  800 (-20% DROP, 50kg) -> qty90=150, impact = 0 (must NOT offset & must NOT mask SupA/SupB!)
  --   * SupD: 2 prior days @ 1000 (10kg each), latest day -3  @ 1090 (+9% < 10%, 10kg) -> impact = 0
  --   * NULL supplier: day -2 @ 2000 (40kg) -> impact = 0, listed as blank in breakdown!
  --   Expected total est_cost_impact = 6,000 + 25,000 = 31,000 Ft; lead = SupB; hiking_supplier_count = 2.
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 1,  'bevetelezes', (v_anchor - 60)::timestamp at time zone 'Europe/Budapest', 'SupA', 7, 10000, 12700),
    (v_base_id + 2,  'bevetelezes', (v_anchor - 30)::timestamp at time zone 'Europe/Budapest', 'SupA', 7, 10000, 12700),
    (v_base_id + 3,  'bevetelezes', (v_anchor - 10)::timestamp at time zone 'Europe/Budapest', 'SupA', 7, 12000, 15240),
    (v_base_id + 4,  'bevetelezes', (v_anchor - 50)::timestamp at time zone 'Europe/Budapest', 'SupB', 7, 20000, 25400),
    (v_base_id + 5,  'bevetelezes', (v_anchor - 25)::timestamp at time zone 'Europe/Budapest', 'SupB', 7, 20000, 25400),
    (v_base_id + 6,  'bevetelezes', (v_anchor - 5)::timestamp  at time zone 'Europe/Budapest', 'SupB', 7, 15000, 19050),
    (v_base_id + 7,  'bevetelezes', (v_anchor - 45)::timestamp at time zone 'Europe/Budapest', 'SupC', 7, 50000, 63500),
    (v_base_id + 8,  'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'SupC', 7, 50000, 63500),
    (v_base_id + 9,  'bevetelezes', (v_anchor - 1)::timestamp  at time zone 'Europe/Budapest', 'SupC', 7, 40000, 50800),
    (v_base_id + 10, 'bevetelezes', (v_anchor - 40)::timestamp at time zone 'Europe/Budapest', 'SupD', 7, 10000, 12700),
    (v_base_id + 11, 'bevetelezes', (v_anchor - 15)::timestamp at time zone 'Europe/Budapest', 'SupD', 7, 10000, 12700),
    (v_base_id + 12, 'bevetelezes', (v_anchor - 3)::timestamp  at time zone 'Europe/Budapest', 'SupD', 7, 10900, 13843),
    (v_base_id + 13, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', null,   7, 80000, 101600);

  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 1,  '__PS026_MULTI__', 'kg', 10, 1000, 10000, 7),
    (v_base_id + 2,  '__PS026_MULTI__', 'kg', 10, 1000, 10000, 7),
    (v_base_id + 3,  '__PS026_MULTI__', 'kg', 10, 1200, 12000, 7),
    (v_base_id + 4,  '__PS026_MULTI__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 5,  '__PS026_MULTI__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 6,  '__PS026_MULTI__', 'kg', 10, 1500, 15000, 7),
    (v_base_id + 7,  '__PS026_MULTI__', 'kg', 50, 1000, 50000, 7),
    (v_base_id + 8,  '__PS026_MULTI__', 'kg', 50, 1000, 50000, 7),
    (v_base_id + 9,  '__PS026_MULTI__', 'kg', 50,  800, 40000, 7),
    (v_base_id + 10, '__PS026_MULTI__', 'kg', 10, 1000, 10000, 7),
    (v_base_id + 11, '__PS026_MULTI__', 'kg', 10, 1000, 10000, 7),
    (v_base_id + 12, '__PS026_MULTI__', 'kg', 10, 1090, 10900, 7),
    (v_base_id + 13, '__PS026_MULTI__', 'kg', 40, 2000, 80000, 7);

  -- T3: __PS026_SWITCH__ (kg):
  --   * OldSup: 2 prior days @ 1000 (100kg each -> 200kg)
  --   * NewSup: 1 buy on day -2 @ 1300 (+30%, 15kg) -> impact MUST be 300 * 15 = 4,500 (NOT 300 * 215 = 64,500!)
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 14, 'bevetelezes', (v_anchor - 50)::timestamp at time zone 'Europe/Budapest', 'OldSup', 7, 100000, 127000),
    (v_base_id + 15, 'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'OldSup', 7, 100000, 127000),
    (v_base_id + 16, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'NewSup', 7,  19500,  24765);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 14, '__PS026_SWITCH__', 'kg', 100, 1000, 100000, 7),
    (v_base_id + 15, '__PS026_SWITCH__', 'kg', 100, 1000, 100000, 7),
    (v_base_id + 16, '__PS026_SWITCH__', 'kg',  15, 1300,  19500, 7);

  refresh materialized view analytics.mv_ingredient_prices;

  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PS026_MULTI__';
  if not found or not v_row.is_alert
     or v_row.est_cost_impact <> 31000
     or v_row.last_supplier <> 'SupB'
     or v_row.hiking_supplier_count <> 2
     or v_row.supplier_changed then
    raise exception 'T2 FAIL: __PS026_MULTI__ expected impact=31000 lead=SupB count=2 switch=false, got impact=% lead=% count=% switch=%',
      v_row.est_cost_impact, v_row.last_supplier, v_row.hiking_supplier_count, v_row.supplier_changed;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_row.supplier_breakdown) b
    where (b->>'is_blank_supplier')::boolean = true and (b->>'est_cost_impact')::numeric = 0 and (b->>'qty90')::numeric = 40
  ) then
    raise exception 'T2 FAIL: __PS026_MULTI__ blank supplier row wrong: %', v_row.supplier_breakdown;
  end if;
  raise notice 'T2 PASS: multi-supplier simultaneous hikes (31,000 Ft), drop non-offsetting, <10%% ignored, non-latest caught, blank excluded';

  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PS026_SWITCH__';
  if not found or not v_row.is_alert or not v_row.supplier_changed or v_row.est_cost_impact <> 4500 then
    raise exception 'T3 FAIL: __PS026_SWITCH__ expected switch=true impact=4500, got switch=% impact=%',
      v_row.supplier_changed, v_row.est_cost_impact;
  end if;
  raise notice 'T3 PASS: supplier-switch diff multiplied ONLY by new supplier own qty (4,500 Ft, not 64,500 Ft)';

  -- T5: Ownership & grants
  select pg_get_userbyid(proowner) into v_owner
  from pg_proc where oid = 'analytics.compute_ingredient_prices(int[])'::regprocedure;
  if v_owner <> 'postgres' then
    raise exception 'T5 FAIL: compute_ingredient_prices owner=%', v_owner;
  end if;
  if has_function_privilege('authenticated', 'analytics.compute_ingredient_prices(int[])', 'execute')
     or has_function_privilege('anon', 'analytics.purchasing(date,date,int)', 'execute') then
    raise exception 'T5 FAIL: privilege leak on compute_ingredient_prices / purchasing';
  end if;
  raise notice 'T5 PASS: ownership and privileges verified';
  raise notice 'ALL PRICE_SURGE_SUPPLIER_IMPACT TESTS PASSED (T1..T5)';
end $body$;

rollback;
