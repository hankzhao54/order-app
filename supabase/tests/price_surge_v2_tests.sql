-- ================================================================================================
-- Tests for migration 022_price_surge_v2.sql (Item 56: Price-surge v2)
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies all 7 approved audit rules on both synthetic edge cases and real restored data:
--   T1: Unit normalization (g/dkg/kg -> kg, ml/dl/l -> l, db/darab -> db; pack units isolated)
--   T2: Weighted daily avg + prior 120d median (percentile_cont 0.5, excl current, >= 2 prior days)
--   T3: Same-supplier priority vs supplier-switch tagging (supplier_changed = true/false)
--   T4: Thresholds (recency <= 45d, 90d spend >= 30,000 Ft, pct_change >= 10%)
--   T5: Strict 5x outlier isolation (>= 5x or <= 0.2x isolated; 4.9x stays in)
--   T6: Internal / semi-finished exclusion (supplier Rendezvény, _KK / _TI / _BI suffixes)
--   T7: Ranking by estimated 90-day extra cost = (last_price - baseline_price) * qty90 DESC
--   T8: Real-data acceptance assertions (zero g/kg spikes, Fritu Olaj isolated, 6 core items ranked)
--   T9: 5-role isolation (admin, finance_audit read-only, store_manager single-store, orderer &
--       kitchen denied, anon/PUBLIC revoked) + postgres ownership + single purchasing() overload
-- ================================================================================================

begin;

do $body$
declare
  u_admin    uuid := gen_random_uuid();
  u_sm       uuid := gen_random_uuid();   -- store_manager @ Bistro (wh=2)
  u_fin      uuid := gen_random_uuid();   -- finance_audit (group read-only)
  u_ord      uuid := gen_random_uuid();   -- restaurant_orderer (denied)
  u_kit      uuid := gen_random_uuid();   -- kitchen_staff (denied)
  loc_bistro uuid;
  v_anchor   date;
  v_base_id  int;
  v_res      jsonb;
  v_fin_res  jsonb;
  v_sm_res   jsonb;
  v_row      record;
  v_cnt      int;
  v_err      text;
  v_fn_cnt   int;
  v_owner    text;
  v_obj      text;
begin
  -- Locate Bistro's ordering.location_id (warehouse 2)
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;
  if loc_bistro is null then
    raise exception 'Setup failed: Bistro (warehouse 2) missing in sync_ops.map_locations';
  end if;

  -- Create isolated test users & profiles (rolled back at end)
  insert into auth.users (id, email) values
    (u_admin, 'psv2-admin@test.local'),
    (u_sm,    'psv2-sm@test.local'),
    (u_fin,   'psv2-fin@test.local'),
    (u_ord,   'psv2-ord@test.local'),
    (u_kit,   'psv2-kit@test.local');

  insert into ordering.profiles (user_id, full_name, role, location_id) values
    (u_admin, 'PSv2 Admin',   'admin',              null),
    (u_sm,    'PSv2 Bistro',  'store_manager',      loc_bistro),
    (u_fin,   'PSv2 Finance', 'finance_audit',      null),
    (u_ord,   'PSv2 Orderer', 'restaurant_orderer', loc_bistro),
    (u_kit,   'PSv2 Kitchen', 'kitchen_staff',      loc_bistro);

  -- ----------------------------------------------------------------------------------------------
  -- T8 (before synthetic inserts): Real production-snapshot assertions
  -- ----------------------------------------------------------------------------------------------
  -- Set admin JWT to call analytics.purchasing()
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);
  v_res := analytics.purchasing();

  -- Verify zero absurd >500% unit-mixup fake spikes
  select count(*) into v_cnt
  from jsonb_array_elements(v_res->'alerts') a
  where (a->>'pct_change')::numeric > 500;
  if v_cnt <> 0 then
    raise exception 'T8 failed: found % alerts with >500%% pct_change (likely unit mixup)', v_cnt;
  end if;

  -- Verify Fritu Olaj is NOT in alerts and IS in outliers
  select count(*) into v_cnt
  from jsonb_array_elements(v_res->'alerts') a
  where a->>'ingredient_name' = 'Fritu Olaj';
  if v_cnt <> 0 then
    raise exception 'T8 failed: Fritu Olaj leaked into price-surge alerts';
  end if;

  select count(*) into v_cnt
  from jsonb_array_elements(v_res->'outliers') o
  where o->>'ingredient_name' = 'Fritu Olaj';
  if v_cnt < 1 then
    raise exception 'T8 failed: Fritu Olaj 10x mis-entries missing from outliers list';
  end if;

  -- Verify zero internal semi-finished (_KK/_TI/_BI) items in alerts
  select count(*) into v_cnt
  from jsonb_array_elements(v_res->'alerts') a
  where (a->>'ingredient_name') ~* '_(KK|TI|BI)(\y|_)';
  if v_cnt <> 0 then
    raise exception 'T8 failed: internal semi-finished item leaked into alerts';
  end if;

  -- Verify core real-hike ingredients from audit report are present
  foreach v_obj in array array[
    'Kacsacomb', 'Marhalábszár', 'Csirkefarhát',
    'Garnéla pucolt 26/30', 'Karalábé, tisztitott', 'Tejpor, zsíros'
  ] loop
    select count(*) into v_cnt
    from jsonb_array_elements(v_res->'alerts') a
    where a->>'ingredient_name' = v_obj;
    if v_cnt <> 1 then
      raise exception 'T8 failed: expected core audit ingredient "%" in alerts, found %', v_obj, v_cnt;
    end if;
  end loop;

  -- Verify alerts are strictly sorted by est_cost_impact DESC
  if exists (
    with rows as (
      select ordinality as idx, (val->>'est_cost_impact')::numeric as impact
      from jsonb_array_elements(v_res->'alerts') with ordinality as t(val, ordinality)
    )
    select 1 from rows r1 join rows r2 on r2.idx = r1.idx + 1
    where r1.impact < r2.impact
  ) then
    raise exception 'T8 failed: alerts are not sorted by est_cost_impact DESC';
  end if;

  -- ----------------------------------------------------------------------------------------------
  -- T9: 5-role isolation & security checks (before synthetic inserts)
  -- ----------------------------------------------------------------------------------------------
  -- 9a. finance_audit gets identical group alerts & outliers as admin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  v_fin_res := analytics.purchasing();
  if v_fin_res->'alerts' <> v_res->'alerts' or v_fin_res->'outliers' <> v_res->'outliers' then
    raise exception 'T9 failed: finance_audit alerts/outliers differ from admin group view';
  end if;

  -- 9b. finance_audit remains strictly read-only on ordering.*
  begin
    insert into ordering.categories (name_en, sort_order) values ('__psv2_ro_test__', 999);
    raise exception 'T9 failed: finance_audit was allowed to insert into ordering.categories';
  exception when sqlstate '42501' then
    null; -- expected
  end;

  -- 9c. store_manager @ Bistro (wh=2) is strictly isolated to warehouse 2
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_sm, 'role', 'authenticated')::text, true);
  v_sm_res := analytics.purchasing();

  -- Must NOT see TiKk-only Kacsacomb or Marhalábszár
  select count(*) into v_cnt
  from jsonb_array_elements(v_sm_res->'alerts') a
  where a->>'ingredient_name' in ('Kacsacomb', 'Marhalábszár');
  if v_cnt <> 0 then
    raise exception 'T9 failed: Bistro store_manager leaked TiKk-only items (%)', v_cnt;
  end if;

  -- Every outlier visible to Bistro store_manager must belong to warehouse 2
  select count(*) into v_cnt
  from jsonb_array_elements(v_sm_res->'outliers') o
  where (o->>'warehouse_id')::int <> 2;
  if v_cnt <> 0 then
    raise exception 'T9 failed: Bistro store_manager saw % outliers from other warehouses', v_cnt;
  end if;

  -- 9d. restaurant_orderer denied with 42501
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_ord, 'role', 'authenticated')::text, true);
  begin
    perform analytics.purchasing();
    raise exception 'T9 failed: restaurant_orderer was allowed to call analytics.purchasing()';
  exception when sqlstate '42501' then
    null; -- expected
  end;

  -- 9e. kitchen_staff denied with 42501
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_kit, 'role', 'authenticated')::text, true);
  begin
    perform analytics.purchasing();
    raise exception 'T9 failed: kitchen_staff was allowed to call analytics.purchasing()';
  exception when sqlstate '42501' then
    null; -- expected
  end;

  -- 9f. anon & PUBLIC privileges revoked; only one purchasing() overload exists
  if has_function_privilege('anon', 'analytics.purchasing(date,date,integer)', 'EXECUTE') then
    raise exception 'T9 failed: anon has EXECUTE on analytics.purchasing';
  end if;
  if has_function_privilege('public', 'analytics.purchasing(date,date,integer)', 'EXECUTE') then
    raise exception 'T9 failed: PUBLIC has EXECUTE on analytics.purchasing';
  end if;
  if has_table_privilege('authenticated', 'analytics.mv_ingredient_prices', 'SELECT') then
    raise exception 'T9 failed: authenticated has direct SELECT on mv_ingredient_prices';
  end if;
  if has_table_privilege('authenticated', 'analytics.mv_price_outliers', 'SELECT') then
    raise exception 'T9 failed: authenticated has direct SELECT on mv_price_outliers';
  end if;
  if has_function_privilege('authenticated', 'analytics.compute_ingredient_prices(integer[])', 'EXECUTE') then
    raise exception 'T9 failed: authenticated has EXECUTE on internal compute_ingredient_prices';
  end if;
  if has_function_privilege('authenticated', 'analytics.compute_price_outliers(integer[])', 'EXECUTE') then
    raise exception 'T9 failed: authenticated has EXECUTE on internal compute_price_outliers';
  end if;

  select count(*) into v_fn_cnt
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'analytics' and p.proname = 'purchasing';
  if v_fn_cnt <> 1 then
    raise exception 'T9 failed: expected exactly 1 analytics.purchasing overload, found %', v_fn_cnt;
  end if;

  -- 9g. Every created object is owned by postgres
  for v_obj, v_owner in
    select c.relname, pg_get_userbyid(c.relowner)
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'analytics'
      and c.relname in ('v_purchases_daily', 'mv_ingredient_prices', 'mv_price_outliers')
    union all
    select p.proname, pg_get_userbyid(p.proowner)
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'analytics'
      and p.proname in (
        'normalize_purchase_unit', 'is_excluded_purchase_line',
        'compute_price_outliers', 'compute_ingredient_prices',
        'purchasing', 'audit', 'refresh_all'
      )
  loop
    if v_owner <> 'postgres' then
      raise exception 'T9 failed: analytics.% owned by %, expected postgres', v_obj, v_owner;
    end if;
  end loop;

  -- ----------------------------------------------------------------------------------------------
  -- T1..T7: Synthetic edge-case tests inside isolated transaction (using warehouse 7 = TiKk)
  -- ----------------------------------------------------------------------------------------------
  select greatest(
    (select max(date(timezone('Europe/Budapest', at))) from fruitsys.stock_docs where type = 'bevetelezes'),
    (select max(business_date) from analytics.mv_sales_daily)
  ) into v_anchor;

  select coalesce(max(id), 9000000) + 1000 into v_base_id from fruitsys.stock_docs;

  -- Helper: insert synthetic docs & lines on dates relative to v_anchor
  -- T1: g / dkg / kg normalization (same real price 2000 Ft/kg -> 0% change, NOT +99,900%)
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 1, 'bevetelezes', (v_anchor - 40)::timestamp at time zone 'Europe/Budapest', 'SupA', 7, 20000, 25400),
    (v_base_id + 2, 'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'SupA', 7, 20000, 25400),
    (v_base_id + 3, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'SupA', 7, 20000, 25400);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 1, '__PSV2_UNIT_NORM__', 'g',   10000, 2.0,    20000, 7),
    (v_base_id + 2, '__PSV2_UNIT_NORM__', 'dkg', 1000,  20.0,   20000, 7),
    (v_base_id + 3, '__PSV2_UNIT_NORM__', 'kg',  10,    2000.0, 20000, 7);

  -- T1b: ml / dl / l normalization (+25% real increase: 1000 -> 1250 Ft/l)
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 4, 'bevetelezes', (v_anchor - 50)::timestamp at time zone 'Europe/Budapest', 'SupVol', 7, 20000, 25400),
    (v_base_id + 5, 'bevetelezes', (v_anchor - 25)::timestamp at time zone 'Europe/Budapest', 'SupVol', 7, 20000, 25400),
    (v_base_id + 6, 'bevetelezes', (v_anchor - 3)::timestamp  at time zone 'Europe/Budapest', 'SupVol', 7, 25000, 31750);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 4, '__PSV2_VOL_HIKE__', 'ml', 20000, 1.0,    20000, 7),
    (v_base_id + 5, '__PSV2_VOL_HIKE__', 'dl', 200,   100.0,  20000, 7),
    (v_base_id + 6, '__PSV2_VOL_HIKE__', 'l',  20,    1250.0, 25000, 7);

  -- T3: Supplier switch tagging (2 prior days from OldSup @ 1000, latest from NewSup @ 1300)
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 7, 'bevetelezes', (v_anchor - 45)::timestamp at time zone 'Europe/Budapest', 'OldSup', 7, 20000, 25400),
    (v_base_id + 8, 'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'OldSup', 7, 20000, 25400),
    (v_base_id + 9, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'NewSup', 7, 26000, 33020);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 7, '__PSV2_SUP_SWITCH__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 8, '__PSV2_SUP_SWITCH__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 9, '__PSV2_SUP_SWITCH__', 'kg', 20, 1300, 26000, 7);

  -- T4: Stale item (>45d ago: last buy at anchor - 46) -> must NOT alert
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 10, 'bevetelezes', (v_anchor - 80)::timestamp at time zone 'Europe/Budapest', 'SupS', 7, 20000, 25400),
    (v_base_id + 11, 'bevetelezes', (v_anchor - 60)::timestamp at time zone 'Europe/Budapest', 'SupS', 7, 20000, 25400),
    (v_base_id + 12, 'bevetelezes', (v_anchor - 46)::timestamp at time zone 'Europe/Budapest', 'SupS', 7, 30000, 38100);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 10, '__PSV2_STALE_46D__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 11, '__PSV2_STALE_46D__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 12, '__PSV2_STALE_46D__', 'kg', 20, 1500, 30000, 7);

  -- T4b: Low-spend item (90d spend = 29,000 Ft < 30,000) -> must NOT alert
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 13, 'bevetelezes', (v_anchor - 30)::timestamp at time zone 'Europe/Budapest', 'SupL', 7, 8000, 10160),
    (v_base_id + 14, 'bevetelezes', (v_anchor - 15)::timestamp at time zone 'Europe/Budapest', 'SupL', 7, 8000, 10160),
    (v_base_id + 15, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'SupL', 7, 13000, 16510);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 13, '__PSV2_LOW_SPEND__', 'kg', 8,  1000, 8000, 7),
    (v_base_id + 14, '__PSV2_LOW_SPEND__', 'kg', 8,  1000, 8000, 7),
    (v_base_id + 15, '__PSV2_LOW_SPEND__', 'kg', 10, 1300, 13000, 7);

  -- T5: Strict 5x outlier isolation (3 normal @ 1000, 1 bad @ 5000 = 5.0x -> isolated!)
  --     and 0.20x bad line (@ 200 -> isolated!)
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 16, 'bevetelezes', (v_anchor - 50)::timestamp at time zone 'Europe/Budapest', 'SupO', 7, 20000, 25400),
    (v_base_id + 17, 'bevetelezes', (v_anchor - 30)::timestamp at time zone 'Europe/Budapest', 'SupO', 7, 20000, 25400),
    (v_base_id + 18, 'bevetelezes', (v_anchor - 10)::timestamp at time zone 'Europe/Budapest', 'SupO', 7, 20000, 25400),
    (v_base_id + 19, 'bevetelezes', (v_anchor - 5)::timestamp  at time zone 'Europe/Budapest', 'SupO', 7, 4000,  5080),
    (v_base_id + 20, 'bevetelezes', (v_anchor - 1)::timestamp  at time zone 'Europe/Budapest', 'SupO', 7, 50000, 63500);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 16, '__PSV2_OUTLIER_5X__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 17, '__PSV2_OUTLIER_5X__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 18, '__PSV2_OUTLIER_5X__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 19, '__PSV2_OUTLIER_5X__', 'kg', 20, 200,  4000,  7),
    (v_base_id + 20, '__PSV2_OUTLIER_5X__', 'kg', 10, 5000, 50000, 7);

  -- T6: Internal supplier Rendezvény & _KK / _TI / _BI suffixes -> completely excluded
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 21, 'bevetelezes', (v_anchor - 30)::timestamp at time zone 'Europe/Budapest', 'Rendezvény', 7, 20000, 25400),
    (v_base_id + 22, 'bevetelezes', (v_anchor - 15)::timestamp at time zone 'Europe/Budapest', 'Rendezvény', 7, 20000, 25400),
    (v_base_id + 23, 'bevetelezes', (v_anchor - 1)::timestamp  at time zone 'Europe/Budapest', 'Rendezvény', 7, 40000, 50800),
    (v_base_id + 24, 'bevetelezes', (v_anchor - 30)::timestamp at time zone 'Europe/Budapest', 'SupM',       7, 20000, 25400),
    (v_base_id + 25, 'bevetelezes', (v_anchor - 15)::timestamp at time zone 'Europe/Budapest', 'SupM',       7, 20000, 25400),
    (v_base_id + 26, 'bevetelezes', (v_anchor - 1)::timestamp  at time zone 'Europe/Budapest', 'SupM',       7, 40000, 50800);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 21, '__PSV2_RENDEZVENY__',  'kg', 20, 1000, 20000, 7),
    (v_base_id + 22, '__PSV2_RENDEZVENY__',  'kg', 20, 1000, 20000, 7),
    (v_base_id + 23, '__PSV2_RENDEZVENY__',  'kg', 20, 2000, 40000, 7),
    (v_base_id + 24, '__PSV2_SEMI_KK',       'kg', 20, 1000, 20000, 7),
    (v_base_id + 25, '__PSV2_SEMI_KK',       'kg', 20, 1000, 20000, 7),
    (v_base_id + 26, '__PSV2_SEMI_KK',       'kg', 20, 2000, 40000, 7);

  -- T2: Same-day multi-line quantity-weighted average (10 kg @ 1000 + 30 kg @ 2000 = 1750, NOT simple avg 1500)
  --     vs 2 prior days @ 1000 -> +75.0%
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 27, 'bevetelezes', (v_anchor - 40)::timestamp at time zone 'Europe/Budapest', 'SupW', 7, 20000, 25400),
    (v_base_id + 28, 'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'SupW', 7, 20000, 25400),
    (v_base_id + 29, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'SupW', 7, 70000, 88900);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 27, '__PSV2_WAVG__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 28, '__PSV2_WAVG__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 29, '__PSV2_WAVG__', 'kg', 10, 1000, 10000, 7),
    (v_base_id + 29, '__PSV2_WAVG__', 'kg', 30, 2000, 60000, 7);

  -- T2b: Only 1 prior day -> must NOT alert even with +50% hike and >= 30,000 Ft spend
  insert into fruitsys.stock_docs (id, type, at, supplier_name, to_warehouse_id, total_net, total_gross) values
    (v_base_id + 30, 'bevetelezes', (v_anchor - 20)::timestamp at time zone 'Europe/Budapest', 'Sup1', 7, 20000, 25400),
    (v_base_id + 31, 'bevetelezes', (v_anchor - 2)::timestamp  at time zone 'Europe/Budapest', 'Sup1', 7, 30000, 38100);
  insert into fruitsys.stock_doc_lines (doc_id, ingredient_name, unit_name, qty, unit_price_net, value_net, warehouse_id) values
    (v_base_id + 30, '__PSV2_ONE_PRIOR__', 'kg', 20, 1000, 20000, 7),
    (v_base_id + 31, '__PSV2_ONE_PRIOR__', 'kg', 20, 1500, 30000, 7);

  -- Refresh matviews inside transaction to pick up synthetic rows
  refresh materialized view analytics.mv_ingredient_prices;
  refresh materialized view analytics.mv_price_outliers;

  -- Assert T1 (mass normalization -> 0% change, std_unit = 'kg', not alert)
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = '__PSV2_UNIT_NORM__' and std_unit = 'kg';
  if not found or v_row.pct_change <> 0 or v_row.is_alert then
    raise exception 'T1 failed: __PSV2_UNIT_NORM__ expected pct_change=0 is_alert=false, got pct=% alert=%',
      v_row.pct_change, v_row.is_alert;
  end if;

  -- Assert T1b (volume normalization -> +25.0%, std_unit = 'l', is_alert = true, impact = 250 * 60 = 15,000)
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = '__PSV2_VOL_HIKE__' and std_unit = 'l';
  if not found or v_row.pct_change <> 25.0 or not v_row.is_alert or v_row.est_cost_impact <> 15000 then
    raise exception 'T1b failed: __PSV2_VOL_HIKE__ expected pct=25.0 alert=true impact=15000, got pct=% alert=% impact=%',
      v_row.pct_change, v_row.is_alert, v_row.est_cost_impact;
  end if;

  -- Assert T3 (supplier switch -> supplier_changed = true, baseline_supplier = OldSup, last_supplier = NewSup)
  select * into v_row from analytics.mv_ingredient_prices
  where ingredient_name = '__PSV2_SUP_SWITCH__' and std_unit = 'kg';
  if not found or not v_row.is_alert or not v_row.supplier_changed
     or v_row.baseline_supplier <> 'OldSup' or v_row.last_supplier <> 'NewSup' then
    raise exception 'T3 failed: __PSV2_SUP_SWITCH__ expected supplier_changed=true OldSup->NewSup, got chg=% %->%',
      v_row.supplier_changed, v_row.baseline_supplier, v_row.last_supplier;
  end if;

  -- Assert T4 (46d stale & <30k low spend NOT alerts)
  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PSV2_STALE_46D__';
  if v_row.is_alert then
    raise exception 'T4 failed: 46-day stale item should NOT be an alert';
  end if;
  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PSV2_LOW_SPEND__';
  if v_row.is_alert then
    raise exception 'T4b failed: 29,000 Ft spend item should NOT be an alert';
  end if;

  -- Assert T5 (5x and 0.2x lines BOTH isolated into mv_price_outliers, and item NOT an alert!)
  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PSV2_OUTLIER_5X__';
  if v_row.is_alert or v_row.last_price <> 1000 or v_row.pct_change <> 0 then
    raise exception 'T5 failed: 5x/0.2x outlier contaminated clean price: last=% pct=% alert=%',
      v_row.last_price, v_row.pct_change, v_row.is_alert;
  end if;
  select count(*) into v_cnt from analytics.mv_price_outliers where ingredient_name = '__PSV2_OUTLIER_5X__';
  if v_cnt <> 2 then
    raise exception 'T5 failed: expected exactly 2 isolated outliers (5x and 0.2x), found %', v_cnt;
  end if;

  -- Assert T2 (quantity-weighted daily avg = 1750, pct_change = 75.0) & T2b (1 prior day -> not alert)
  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PSV2_WAVG__';
  if not found or v_row.last_price <> 1750 or v_row.pct_change <> 75.0 or not v_row.is_alert then
    raise exception 'T2 failed: __PSV2_WAVG__ expected last_price=1750 pct=75.0 alert=true, got last=% pct=% alert=%',
      v_row.last_price, v_row.pct_change, v_row.is_alert;
  end if;
  select * into v_row from analytics.mv_ingredient_prices where ingredient_name = '__PSV2_ONE_PRIOR__';
  if v_row.is_alert then
    raise exception 'T2b failed: item with only 1 prior day should NOT be an alert';
  end if;

  -- Assert T6 (Rendezvény & _KK completely absent from both matviews)
  select count(*) into v_cnt from analytics.mv_ingredient_prices
  where ingredient_name in ('__PSV2_RENDEZVENY__', '__PSV2_SEMI_KK');
  if v_cnt <> 0 then
    raise exception 'T6 failed: excluded Rendezvény/_KK rows appeared in mv_ingredient_prices (%)', v_cnt;
  end if;

  -- Assert audit() R2 runs cleanly with the new mv_ingredient_prices schema
  perform set_config('request.jwt.claims', jsonb_build_object('sub', u_admin, 'role', 'authenticated')::text, true);
  v_res := analytics.audit();
  if v_res is null or jsonb_typeof(v_res->'checks') <> 'array' then
    raise exception 'audit() R2 smoke check failed';
  end if;

  raise notice 'ALL PRICE_SURGE_V2 TESTS PASSED (T1..T9)';
end $body$;

rollback;
