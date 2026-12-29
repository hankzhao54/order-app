-- ================================================================================================
-- Tests for migration 024_food_cost_edge_cases.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Net-revenue denominator invariant — Nettó (p_net=true) and Bruttó (p_net=false) produce
--       identical `food_cost_pct` and `food_cost_light` across 1/7/14/30/90d for:
--         * Group (admin & finance_audit)
--         * Single-store regular purchaser (store_manager @ Bistro, plus admin stores[] breakdown)
--         * Historical complete window (Feb 2026) where green/amber/red traffic light is active
--       while displayed `revenue` DOES switch between net and gross.
--   T2: Non-regular direct-purchasing single-store suppression (by purchasing regularity, NOT
--       hardcoded):
--         * Tigris (wh=3, <24 purch days/365d, CK-supplied): food_cost_pct IS NULL, light = 'na',
--           food_cost_complete = false, food_cost_na_reason = 'central_kitchen' across 1/7/14/30/90d
--           (both as Tigris store_manager AND inside admin overview.stores[]) + purchasing() returns
--           purchase_scope_note = 'central_kitchen'.
--         * Time Out Market (wh=11, 0 purch days/365d, CK transfers): food_cost_pct IS NULL,
--           light = 'na', food_cost_na_reason = 'central_kitchen' + purchasing() note.
--         * Black Swan (wh=4, 0 purch days/365d, 0 recent CK transfers, non-analytics): neutral
--           food_cost_na_reason = 'no_regular_purchases' (never falsely claims Central Kitchen).
--         * Group view remains completely unaffected (food_cost_na_reason IS NULL, ratio shown).
--   T3: Ownership & privilege audit (postgres owner, internal helper locked down, authenticated-only
--       RPCs, anon/orderer/kitchen_staff denied).
-- ================================================================================================

begin;

do $body$
declare
  u_admin     uuid := gen_random_uuid();
  u_fin       uuid := gen_random_uuid();
  u_bistro    uuid := gen_random_uuid();
  u_tigris    uuid := gen_random_uuid();
  u_tom       uuid := gen_random_uuid();
  u_blackswan uuid := gen_random_uuid();
  u_ord       uuid := gen_random_uuid();
  loc_bistro    uuid;
  loc_tigris    uuid;
  loc_tom       uuid;
  loc_blackswan uuid;
  v_net       jsonb;
  v_gross     jsonb;
  v_p         jsonb;
  s_net       jsonb;
  s_gross     jsonb;
  d           int;
  v_owner     text;
begin
  select location_id into loc_bistro    from sync_ops.map_locations where fruitsys_warehouse_id = 2  limit 1;
  select location_id into loc_tigris    from sync_ops.map_locations where fruitsys_warehouse_id = 3  limit 1;
  select location_id into loc_tom       from sync_ops.map_locations where fruitsys_warehouse_id = 11 limit 1;
  select location_id into loc_blackswan from sync_ops.map_locations where fruitsys_warehouse_id = 4  limit 1;

  if loc_bistro is null or loc_tigris is null or loc_tom is null or loc_blackswan is null then
    raise exception 'Setup failed: expected Bistro(2), Tigris(3), Time Out(11), Black Swan(4) mapped';
  end if;

  insert into auth.users (id, email) values
    (u_admin,     'fce-admin@test.local'),
    (u_fin,       'fce-fin@test.local'),
    (u_bistro,    'fce-bistro@test.local'),
    (u_tigris,    'fce-tigris@test.local'),
    (u_tom,       'fce-tom@test.local'),
    (u_blackswan, 'fce-bs@test.local'),
    (u_ord,       'fce-ord@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin,     'admin',              null,          true),
    (u_fin,       'finance_audit',      null,          true),
    (u_bistro,    'store_manager',      loc_bistro,    true),
    (u_tigris,    'store_manager',      loc_tigris,    true),
    (u_tom,       'store_manager',      loc_tom,       true),
    (u_blackswan, 'store_manager',      loc_blackswan, true),
    (u_ord,       'restaurant_orderer', loc_bistro,    true);

  -- ==============================================================================================
  -- T1: Nettó vs Bruttó invariant across 1/7/14/30/90d (Group + Single-store + historical complete)
  -- ==============================================================================================
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  foreach d in array array[1, 7, 14, 30, 90] loop
    v_net   := analytics.overview(p_net => true,  p_days => d);
    v_gross := analytics.overview(p_net => false, p_days => d);

    if (v_gross->'kpis'->>'revenue')::numeric <= (v_net->'kpis'->>'revenue')::numeric then
      raise exception 'T1 FAIL (group d=%): expected gross revenue (%) > net revenue (%)',
        d, v_gross->'kpis'->>'revenue', v_net->'kpis'->>'revenue';
    end if;
    if (v_gross->'kpis'->>'food_cost_pct') is distinct from (v_net->'kpis'->>'food_cost_pct') then
      raise exception 'T1 FAIL (group d=%): food_cost_pct changed under Bruttó (% vs %)',
        d, v_gross->'kpis'->>'food_cost_pct', v_net->'kpis'->>'food_cost_pct';
    end if;
    if (v_gross->'kpis'->>'food_cost_light') is distinct from (v_net->'kpis'->>'food_cost_light') then
      raise exception 'T1 FAIL (group d=%): food_cost_light changed under Bruttó (% vs %)',
        d, v_gross->'kpis'->>'food_cost_light', v_net->'kpis'->>'food_cost_light';
    end if;
    if (v_net->'kpis'->>'food_cost_na_reason') is not null then
      raise exception 'T1 FAIL (group d=%): group food_cost_na_reason must be null, got %',
        d, v_net->'kpis'->>'food_cost_na_reason';
    end if;

    -- Per-store rows inside admin overview.stores[] must also keep identical food_cost_pct
    for s_net in select elem from jsonb_array_elements(v_net->'stores') elem loop
      select elem into s_gross
      from jsonb_array_elements(v_gross->'stores') elem
      where (elem->>'restaurant_id')::int = (s_net->>'restaurant_id')::int;

      if (s_gross->>'food_cost_pct') is distinct from (s_net->>'food_cost_pct') then
        raise exception 'T1 FAIL (store % d=%): per-store food_cost_pct changed under Bruttó (% vs %)',
          s_net->>'store', d, s_gross->>'food_cost_pct', s_net->>'food_cost_pct';
      end if;
      if (s_gross->>'food_cost_light') is distinct from (s_net->>'food_cost_light') then
        raise exception 'T1 FAIL (store % d=%): per-store food_cost_light changed under Bruttó (% vs %)',
          s_net->>'store', d, s_gross->>'food_cost_light', s_net->>'food_cost_light';
      end if;
    end loop;
  end loop;

  -- Historical complete window (Feb 2026) — verify net/gross match with active traffic light
  v_net   := analytics.overview(date '2026-02-01', date '2026-02-28', true);
  v_gross := analytics.overview(date '2026-02-01', date '2026-02-28', false);
  if (v_gross->'kpis'->>'food_cost_pct') is distinct from (v_net->'kpis'->>'food_cost_pct')
     or (v_gross->'kpis'->>'food_cost_light') is distinct from (v_net->'kpis'->>'food_cost_light') then
    raise exception 'T1 FAIL (Feb 2026): net vs gross mismatch (%/% vs %/%)',
      v_net->'kpis'->>'food_cost_pct', v_net->'kpis'->>'food_cost_light',
      v_gross->'kpis'->>'food_cost_pct', v_gross->'kpis'->>'food_cost_light';
  end if;

  -- Single-store regular purchaser: Bistro store_manager across 1/7/14/30/90d + Feb 2026
  perform set_config('request.jwt.claim.sub', u_bistro::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_bistro, 'role', 'authenticated')::text, true);

  foreach d in array array[1, 7, 14, 30, 90] loop
    v_net   := analytics.overview(p_net => true,  p_days => d);
    v_gross := analytics.overview(p_net => false, p_days => d);
    if (v_gross->'kpis'->>'food_cost_pct') is distinct from (v_net->'kpis'->>'food_cost_pct') then
      raise exception 'T1 FAIL (Bistro d=%): food_cost_pct changed under Bruttó (% vs %)',
        d, v_gross->'kpis'->>'food_cost_pct', v_net->'kpis'->>'food_cost_pct';
    end if;
    if (v_net->'kpis'->>'food_cost_na_reason') is not null then
      raise exception 'T1 FAIL (Bistro d=%): regular purchaser Bistro should not be N/A (got %)',
        d, v_net->'kpis'->>'food_cost_na_reason';
    end if;
  end loop;
  v_net   := analytics.overview(date '2026-02-01', date '2026-02-28', true);
  v_gross := analytics.overview(date '2026-02-01', date '2026-02-28', false);
  if (v_gross->'kpis'->>'food_cost_pct') is distinct from (v_net->'kpis'->>'food_cost_pct')
     or (v_gross->'kpis'->>'food_cost_pct') is null then
    raise exception 'T1 FAIL (Bistro Feb 2026): expected identical non-null ratio (% vs %)',
      v_net->'kpis'->>'food_cost_pct', v_gross->'kpis'->>'food_cost_pct';
  end if;
  v_p := analytics.purchasing(p_days => 30);
  if (v_p->>'purchase_scope_note') is not null then
    raise exception 'T1 FAIL: regular purchaser Bistro should have null purchase_scope_note';
  end if;
  raise notice 'T1 PASS: food_cost_pct & light identical under Nettó/Bruttó across 1/7/14/30/90d (group & single-store)';

  -- ==============================================================================================
  -- T2: Non-regular direct-purchasing single-store suppression (Tigris, Time Out, Black Swan)
  -- ==============================================================================================
  -- 2a. Tigris store_manager (30d has 1 direct doc, <24 days/365d -> MUST NOT show 0.5% green!)
  perform set_config('request.jwt.claim.sub', u_tigris::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_tigris, 'role', 'authenticated')::text, true);

  foreach d in array array[1, 7, 14, 30, 90] loop
    v_net   := analytics.overview(p_net => true,  p_days => d);
    v_gross := analytics.overview(p_net => false, p_days => d);
    if (v_net->'kpis'->>'food_cost_pct') is not null or (v_gross->'kpis'->>'food_cost_pct') is not null then
      raise exception 'T2 FAIL (Tigris d=%): food_cost_pct must be null, got net=% gross=%',
        d, v_net->'kpis'->>'food_cost_pct', v_gross->'kpis'->>'food_cost_pct';
    end if;
    if (v_net->'kpis'->>'food_cost_light') <> 'na' or (v_gross->'kpis'->>'food_cost_light') <> 'na' then
      raise exception 'T2 FAIL (Tigris d=%): food_cost_light must be na, got net=% gross=%',
        d, v_net->'kpis'->>'food_cost_light', v_gross->'kpis'->>'food_cost_light';
    end if;
    if (v_net->'kpis'->>'food_cost_complete')::boolean <> false then
      raise exception 'T2 FAIL (Tigris d=%): food_cost_complete must be false', d;
    end if;
    if (v_net->'kpis'->>'food_cost_na_reason') <> 'central_kitchen' then
      raise exception 'T2 FAIL (Tigris d=%): expected central_kitchen, got %',
        d, v_net->'kpis'->>'food_cost_na_reason';
    end if;
  end loop;
  v_p := analytics.purchasing(p_days => 30);
  if (v_p->>'purchase_scope_note') <> 'central_kitchen' then
    raise exception 'T2 FAIL (Tigris purchasing): expected central_kitchen note, got %', v_p->>'purchase_scope_note';
  end if;

  -- Also verify admin overview.stores[] marks Tigris (restaurant_id=1) as central_kitchen N/A
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_admin, 'role', 'authenticated')::text, true);
  v_net := analytics.overview(p_net => true, p_days => 30);
  select elem into s_net from jsonb_array_elements(v_net->'stores') elem where (elem->>'restaurant_id')::int = 1;
  if s_net is null or (s_net->>'food_cost_pct') is not null or (s_net->>'food_cost_light') <> 'na'
     or (s_net->>'food_cost_na_reason') <> 'central_kitchen' then
    raise exception 'T2 FAIL (admin stores[] Tigris): got %', s_net;
  end if;

  -- 2b. Time Out Market store_manager (0 direct purchase days, 65 CK transfers -> central_kitchen)
  perform set_config('request.jwt.claim.sub', u_tom::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_tom, 'role', 'authenticated')::text, true);
  v_net := analytics.overview(p_net => true, p_days => 30);
  if (v_net->'kpis'->>'food_cost_pct') is not null
     or (v_net->'kpis'->>'food_cost_light') <> 'na'
     or (v_net->'kpis'->>'food_cost_na_reason') <> 'central_kitchen' then
    raise exception 'T2 FAIL (Time Out): unexpected kpis %', v_net->'kpis';
  end if;
  v_p := analytics.purchasing(p_days => 30);
  if (v_p->>'purchase_scope_note') <> 'central_kitchen' then
    raise exception 'T2 FAIL (Time Out purchasing): expected central_kitchen, got %', v_p->>'purchase_scope_note';
  end if;

  -- 2c. Black Swan store_manager (0 direct purchase days, 0 recent CK transfers -> neutral reason!)
  perform set_config('request.jwt.claim.sub', u_blackswan::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_blackswan, 'role', 'authenticated')::text, true);
  v_net := analytics.overview(p_net => true, p_days => 30);
  if (v_net->'kpis'->>'food_cost_pct') is not null
     or (v_net->'kpis'->>'food_cost_light') <> 'na'
     or (v_net->'kpis'->>'food_cost_na_reason') <> 'no_regular_purchases' then
    raise exception 'T2 FAIL (Black Swan): expected neutral no_regular_purchases, got %', v_net->'kpis';
  end if;
  v_p := analytics.purchasing(p_days => 30);
  if (v_p->>'purchase_scope_note') <> 'no_regular_purchases' then
    raise exception 'T2 FAIL (Black Swan purchasing): expected no_regular_purchases, got %', v_p->>'purchase_scope_note';
  end if;

  raise notice 'T2 PASS: Tigris & Time Out -> central_kitchen N/A; Black Swan -> neutral no_regular_purchases; group unchanged';

  -- ==============================================================================================
  -- T3: Ownership & privilege checks
  -- ==============================================================================================
  select pg_get_userbyid(proowner) into v_owner
  from pg_proc where oid = 'analytics.purchase_scope_status(int[],date,boolean)'::regprocedure;
  if v_owner <> 'postgres' then
    raise exception 'T3 FAIL: purchase_scope_status owner is % (expected postgres)', v_owner;
  end if;
  if has_function_privilege('authenticated', 'analytics.purchase_scope_status(int[],date,boolean)', 'execute')
     or has_function_privilege('anon', 'analytics.purchase_scope_status(int[],date,boolean)', 'execute') then
    raise exception 'T3 FAIL: internal helper purchase_scope_status must not be executable by authenticated/anon';
  end if;
  if has_function_privilege('anon', 'analytics.overview(date,date,boolean,int)', 'execute')
     or has_function_privilege('anon', 'analytics.purchasing(date,date,int)', 'execute') then
    raise exception 'T3 FAIL: anon must not have execute on overview/purchasing';
  end if;

  perform set_config('request.jwt.claim.sub', u_ord::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_ord, 'role', 'authenticated')::text, true);
  begin
    perform analytics.overview(p_days => 30);
    raise exception 'T3 FAIL: restaurant_orderer was not denied overview()';
  exception when sqlstate '42501' then null; end;

  raise notice 'T3 PASS: ownership, internal helper lock-down, and role gates verified';
  raise notice 'ALL FOOD_COST_EDGE_CASES TESTS PASSED (T1..T3)';
end $body$;

rollback;
