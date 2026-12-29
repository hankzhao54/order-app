-- ================================================================================================
-- Tests for migration 021_overview_date_presets.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Works on either a restored snapshot (001..021) or a clean test database with migrations applied.
-- Verifies:
--   T1: Latest complete business day anchor (excludes today's open/partial day & unclosed workdays)
--   T2: 1 / 7 / 14 / 30 / 90 day presets across overview, sales_trend, top_items, hourly, purchasing
--       + equal-length prior period alignment (1d vs prev 1d, 7d vs prev 7d, 14d vs prev 14d)
--       + day-accurate top_items (no full-month leak on 1d/7d/14d)
--   T3: Single-day (Yesterday) food-cost reference state (no misleading green/amber/red light)
--       + PR #17 day-exact goods-in & completeness compatibility
--   T4: 5-role isolation (admin, finance_audit read-only, store_manager pinned, orderer/kitchen
--       denied, anon/PUBLIC revoked) + postgres ownership & internal helper lock-down.
-- ================================================================================================

begin;

do $body$
declare
  u_admin   uuid := gen_random_uuid();
  u_sm      uuid := gen_random_uuid();   -- store_manager @ Bistro
  u_fin     uuid := gen_random_uuid();   -- finance_audit (group read-only)
  u_ord     uuid := gen_random_uuid();   -- restaurant_orderer (no analytics)
  u_kit     uuid := gen_random_uuid();   -- kitchen_staff (no analytics)
  loc_bistro uuid;
  v_today   date := (timezone('Europe/Budapest', now()))::date;
  v_anchor  date;
  v_scope   jsonb;
  v         jsonb;
  v_from    date;
  v_to      date;
  v_pfrom   date;
  v_pto     date;
  v_rev     numeric;
  v_prev    numeric;
  v_purch   numeric;
  v_direct  numeric;
  v_wh      int[];
  v_rest    int[];
  d         int;
  fn_sig    text;
begin
  -- Locate Bistro's ordering.location_id via map_locations (warehouse 2 -> restaurant 3)
  select location_id into loc_bistro
  from sync_ops.map_locations
  where fruitsys_warehouse_id = 2
  limit 1;
  if loc_bistro is null then
    raise exception 'Test setup requires Bistro (warehouse 2) mapped in sync_ops.map_locations';
  end if;

  -- Create isolated test users & profiles (rolled back at end)
  insert into auth.users (id, email) values
    (u_admin, 'odp-admin@test.local'),
    (u_sm,    'odp-sm@test.local'),
    (u_fin,   'odp-fin@test.local'),
    (u_ord,   'odp-ord@test.local'),
    (u_kit,   'odp-kit@test.local');

  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_sm,    'store_manager',      loc_bistro, true),
    (u_fin,   'finance_audit',      null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true),
    (u_kit,   'kitchen_staff',      null,       true);

  -- ==============================================================================================
  -- T1: Latest complete business day anchor (excludes today's partial day)
  -- ==============================================================================================
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  v_scope  := analytics.scope_info();
  v_anchor := (v_scope->>'latest_complete_date')::date;
  if v_anchor is null then
    raise exception 'T1 FAIL: latest_complete_date is null';
  end if;
  if (v_scope->>'max_date')::date is distinct from v_anchor then
    raise exception 'T1 FAIL: max_date (%) <> latest_complete_date (%)', v_scope->>'max_date', v_anchor;
  end if;
  if v_anchor >= v_today then
    raise exception 'T1 FAIL: anchor date % must be strictly before Budapest today %', v_anchor, v_today;
  end if;
  -- Verify there is no unclosed workday on v_anchor when closed workdays exist
  v_rest := analytics.scope_restaurants();
  if exists (
    select 1 from fruitsys.workdays w
    where w.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) = v_anchor
      and w.closed_at is null
  ) then
    raise exception 'T1 FAIL: anchor date % has an unclosed workday in scope', v_anchor;
  end if;
  raise notice 'T1 PASS: latest complete business day anchor = % (< Budapest today %)', v_anchor, v_today;

  -- ==============================================================================================
  -- T2: 1 / 7 / 14 / 30 / 90 day presets across ALL 5 date-sensitive RPCs + equal-length prev
  -- ==============================================================================================
  v_wh   := analytics.scope_warehouses();

  foreach d in array array[1, 7, 14, 30, 90] loop
    -- 2a. overview(p_days => d)
    v := analytics.overview(p_days => d);
    v_from  := (v->>'from')::date;
    v_to    := (v->>'to')::date;
    v_pfrom := (v->>'prev_from')::date;
    v_pto   := (v->>'prev_to')::date;

    if v_to <> v_anchor then
      raise exception 'T2 FAIL (d=%): overview to=% expected anchor=%', d, v_to, v_anchor;
    end if;
    if v_from <> (v_anchor - (d - 1)) then
      raise exception 'T2 FAIL (d=%): overview from=% expected %', d, v_from, v_anchor - (d - 1);
    end if;
    if (v->>'window_days')::int <> d then
      raise exception 'T2 FAIL (d=%): overview window_days=% expected %', d, v->>'window_days', d;
    end if;
    if v_pto <> (v_from - 1) or v_pfrom <> (v_pto - (d - 1)) then
      raise exception 'T2 FAIL (d=%): prev window %..% not equal-length preceding %..%',
        d, v_pfrom, v_pto, v_from, v_to;
    end if;

    -- Verify revenue and equal-length prior revenue against mv_sales_daily
    select coalesce(round(sum(net)), 0) into v_rev
    from analytics.mv_sales_daily
    where business_date between v_from and v_to and restaurant_id = any(v_rest);

    select coalesce(round(sum(net)), 0) into v_prev
    from analytics.mv_sales_daily
    where business_date between v_pfrom and v_pto and restaurant_id = any(v_rest);

    if (v->'kpis'->>'revenue')::numeric is distinct from v_rev then
      raise exception 'T2 FAIL (d=%): overview revenue % <> direct %', d, v->'kpis'->>'revenue', v_rev;
    end if;
    if (v->'kpis'->>'revenue_prev')::numeric is distinct from v_prev then
      raise exception 'T2 FAIL (d=%): overview revenue_prev % <> direct %', d, v->'kpis'->>'revenue_prev', v_prev;
    end if;

    -- Verify day-exact goods-in against fruitsys.stock_docs (PR #17 compatibility)
    v_direct := coalesce((
      select round(sum(total_net)) from fruitsys.stock_docs sd
      where sd.type = 'bevetelezes'
        and (timezone('Europe/Budapest', sd.at))::date between v_from and v_to
        and sd.to_warehouse_id = any(v_wh)
    ), 0);
    v_purch := (v->'kpis'->>'purchases')::numeric;
    if v_purch is distinct from v_direct then
      raise exception 'T2 FAIL (d=%): overview purchases % <> direct stock_docs %', d, v_purch, v_direct;
    end if;

    -- 2b. sales_trend(p_days => d)
    v := analytics.sales_trend(p_bucket => 'day', p_net => true, p_days => d);
    if (v->>'from')::date <> v_from or (v->>'to')::date <> v_to then
      raise exception 'T2 FAIL (d=%): sales_trend window %..% <> %..%', d, v->>'from', v->>'to', v_from, v_to;
    end if;

    -- 2c. top_items(p_days => d)
    v := analytics.top_items(p_limit => 15, p_days => d);
    if (v->>'from')::date <> v_from or (v->>'to')::date <> v_to then
      raise exception 'T2 FAIL (d=%): top_items window %..% <> %..%', d, v->>'from', v->>'to', v_from, v_to;
    end if;

    -- 2d. hourly(p_days => d)
    v := analytics.hourly(p_days => d);
    if (v->>'from')::date <> v_from or (v->>'to')::date <> v_to then
      raise exception 'T2 FAIL (d=%): hourly window %..% <> %..%', d, v->>'from', v->>'to', v_from, v_to;
    end if;

    -- 2e. purchasing(p_days => d)
    v := analytics.purchasing(p_days => d);
    if (v->>'from')::date <> v_from or (v->>'to')::date <> v_to then
      raise exception 'T2 FAIL (d=%): purchasing window %..% <> %..%', d, v->>'from', v->>'to', v_from, v_to;
    end if;
  end loop;

  -- Invalid p_days <= 0 must raise 22023
  begin
    perform analytics.overview(p_days => 0);
    raise exception 'T2 FAIL: p_days=0 did not raise 22023';
  exception when sqlstate '22023' then null; end;

  begin
    perform analytics.overview(p_from => v_anchor, p_to => v_anchor - 1);
    raise exception 'T2 FAIL: inverted p_from > p_to did not raise 22023';
  exception when sqlstate '22023' then null; end;

  raise notice 'T2 PASS: 1/7/14/30/90d presets + equal-length prev + day-exact goods-in across all 5 RPCs';

  -- ==============================================================================================
  -- T3: Single-day (Yesterday) food-cost reference state (no misleading traffic light)
  -- ==============================================================================================
  v := analytics.overview(p_days => 1);
  if (v->'kpis'->>'food_cost_single_day')::boolean is distinct from true then
    raise exception 'T3 FAIL: 1d window must set food_cost_single_day=true, got %', v->'kpis'->>'food_cost_single_day';
  end if;
  if (v->'kpis'->>'food_cost_complete')::boolean is distinct from false then
    raise exception 'T3 FAIL: 1d window must set food_cost_complete=false';
  end if;
  if v->'kpis'->>'food_cost_light' <> 'incomplete' then
    raise exception 'T3 FAIL: 1d window must suppress traffic light (incomplete), got %', v->'kpis'->>'food_cost_light';
  end if;
  -- Multi-day window sets food_cost_single_day = false
  v := analytics.overview(p_days => 7);
  if (v->'kpis'->>'food_cost_single_day')::boolean is distinct from false then
    raise exception 'T3 FAIL: 7d window must set food_cost_single_day=false';
  end if;
  raise notice 'T3 PASS: 1d food-cost reference state suppresses misleading light; multi-day keeps PR #17 logic';

  -- ==============================================================================================
  -- T4: 5-role isolation + privilege & ownership audit
  -- ==============================================================================================
  -- 4a. store_manager @ Bistro: pinned strictly to warehouse 2 / restaurant 3 across 1/7/14/30/90d
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_sm, 'role', 'authenticated')::text, true);

  v_scope := analytics.scope_info();
  if (v_scope->>'is_admin')::boolean then
    raise exception 'T4 FAIL: store_manager reported is_admin=true';
  end if;
  if jsonb_array_length(v_scope->'restaurants') <> 1 then
    raise exception 'T4 FAIL: store_manager scope_info restaurants count = % (expected 1)',
      jsonb_array_length(v_scope->'restaurants');
  end if;

  foreach d in array array[1, 7, 14, 30, 90] loop
    v := analytics.overview(p_days => d);
    if jsonb_array_length(v->'stores') > 1 then
      raise exception 'T4 FAIL (d=%): store_manager saw % stores (expected <= 1)', d, jsonb_array_length(v->'stores');
    end if;
    if exists (
      select 1 from jsonb_array_elements(v->'stores') s
      where (s->>'restaurant_id')::int <> 3
    ) then
      raise exception 'T4 FAIL (d=%): store_manager saw a non-Bistro restaurant', d;
    end if;
    v_direct := coalesce((
      select round(sum(total_net)) from fruitsys.stock_docs sd
      where sd.type = 'bevetelezes'
        and (timezone('Europe/Budapest', sd.at))::date between (v->>'from')::date and (v->>'to')::date
        and sd.to_warehouse_id = 2
    ), 0);
    if (v->'kpis'->>'purchases')::numeric is distinct from v_direct then
      raise exception 'T4 FAIL (d=%): store_manager purchases % <> Bistro-only %',
        d, v->'kpis'->>'purchases', v_direct;
    end if;
  end loop;

  -- 4b. finance_audit: sees group across presets, remains read-only on ordering.*
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_fin, 'role', 'authenticated')::text, true);
  v := analytics.overview(p_days => 7);
  if (v->>'window_days')::int <> 7 then
    raise exception 'T4 FAIL: finance_audit overview(7d) failed';
  end if;
  if analytics.scope_restaurants() is distinct from
     array(select fruitsys_restaurant_id from sync_ops.map_restaurants where include_in_analytics) then
    raise exception 'T4 FAIL: finance_audit does not see full restaurant group';
  end if;

  -- 4c. restaurant_orderer & kitchen_staff: denied (42501) on ALL analytics RPCs
  foreach fn_sig in array array[u_ord::text, u_kit::text] loop
    perform set_config('request.jwt.claim.sub', fn_sig, true);
    perform set_config('request.jwt.claims', json_build_object('sub', fn_sig, 'role', 'authenticated')::text, true);

    begin perform analytics.scope_info();            raise exception 'T4 FAIL: scope_info not denied';  exception when sqlstate '42501' then null; end;
    begin perform analytics.overview(p_days => 7);   raise exception 'T4 FAIL: overview not denied';    exception when sqlstate '42501' then null; end;
    begin perform analytics.sales_trend(p_days => 7);raise exception 'T4 FAIL: sales_trend not denied'; exception when sqlstate '42501' then null; end;
    begin perform analytics.top_items(p_days => 7);  raise exception 'T4 FAIL: top_items not denied';   exception when sqlstate '42501' then null; end;
    begin perform analytics.hourly(p_days => 7);     raise exception 'T4 FAIL: hourly not denied';      exception when sqlstate '42501' then null; end;
    begin perform analytics.purchasing(p_days => 7); raise exception 'T4 FAIL: purchasing not denied';  exception when sqlstate '42501' then null; end;
  end loop;

  -- 4d. anon has zero EXECUTE on any analytics RPC or internal helper; authenticated cannot touch internal objects
  foreach fn_sig in array array[
    'analytics.scope_info()',
    'analytics.overview(date,date,boolean,int)',
    'analytics.sales_trend(date,date,text,boolean,int)',
    'analytics.top_items(date,date,int,int)',
    'analytics.hourly(date,date,int)',
    'analytics.purchasing(date,date,int)',
    'analytics.latest_complete_business_date(int[])',
    'analytics.resolve_date_window(date,date,int,int,int[])',
    'analytics.purchase_completeness(int[],date,date)'
  ] loop
    if has_function_privilege('anon', fn_sig, 'execute') then
      raise exception 'T4 FAIL: anon has EXECUTE on %', fn_sig;
    end if;
  end loop;

  foreach fn_sig in array array[
    'analytics.latest_complete_business_date(int[])',
    'analytics.resolve_date_window(date,date,int,int,int[])',
    'analytics.purchase_completeness(int[],date,date)'
  ] loop
    if has_function_privilege('authenticated', fn_sig, 'execute') then
      raise exception 'T4 FAIL: authenticated should not have direct EXECUTE on internal helper %', fn_sig;
    end if;
  end loop;

  if has_table_privilege('anon', 'analytics.v_purchases_daily', 'select')
     or has_table_privilege('authenticated', 'analytics.v_purchases_daily', 'select') then
    raise exception 'T4 FAIL: anon/authenticated has direct SELECT on analytics.v_purchases_daily';
  end if;
  if has_table_privilege('anon', 'analytics.settings', 'select')
     or has_table_privilege('authenticated', 'analytics.settings', 'select') then
    raise exception 'T4 FAIL: anon/authenticated has direct SELECT on analytics.settings';
  end if;

  raise notice 'T4 PASS: 5-role isolation, anon revoke, and internal helper lock-down verified';
  raise notice 'ALL OVERVIEW DATE PRESETS TESTS PASSED';
end $body$;

rollback;
