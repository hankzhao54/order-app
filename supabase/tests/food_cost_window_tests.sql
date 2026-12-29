-- ============================================================
-- Tests for migration 019_food_cost_window.sql
--
-- HOW TO RUN: apply migrations 001..019 then paste this whole file into the SQL editor (or psql).
-- Everything runs inside a transaction that ends with ROLLBACK — no data is left behind.
-- Runs as a superuser/postgres for setup; signed-in users are simulated via request.jwt.claim.sub
-- (+ request.jwt.claims) so ordering.my_role()/my_location() resolve. Every check RAISES on failure;
-- success prints NOTICEs and finally "ALL FOOD-COST WINDOW TESTS PASSED".
--
-- Data-independent: expected purchase totals are recomputed from fruitsys.stock_docs for the same
-- window and warehouse scope the function used, so the file passes on any restored prod snapshot
-- that still has regular purchasing at Bistro(2)/Neo(5) and a current central kitchen(7).
-- ============================================================

begin;

do $body$
declare
  u_admin   uuid := gen_random_uuid();
  u_sm      uuid := gen_random_uuid();   -- store_manager @ Bistro
  u_fin     uuid := gen_random_uuid();   -- finance_audit
  u_ord     uuid := gen_random_uuid();   -- restaurant_orderer (no analytics)
  loc_bistro uuid := 'b28fac7d-3ab7-4147-b51d-ccd095a47357';  -- map_locations wh 2 / restaurant 3
  v jsonb; v_wh int[]; v_from date; v_to date;
  v_purch numeric; v_direct numeric; v_mid date; v_a numeric; v_b numeric;
  v_minb date; v_maxb date; n int; v_last date;
begin
  -- ---------- fixtures ----------
  insert into auth.users (id, email) values
    (u_admin,'fcw-admin@test.local'), (u_sm,'fcw-sm@test.local'),
    (u_fin,'fcw-fin@test.local'), (u_ord,'fcw-ord@test.local');
  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin,'admin',null,true),
    (u_sm,'store_manager',loc_bistro,true),
    (u_fin,'finance_audit',null,true),
    (u_ord,'restaurant_orderer',loc_bistro,true);

  v_maxb := (select max(business_date) from analytics.mv_sales_daily);
  v_minb := (select min(business_date) from analytics.mv_sales_daily);

  -- ============================================================
  -- Helper semantics: become a user, then overview() / scope use that role.
  -- ============================================================
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_admin,'role','authenticated')::text, true);
  v_wh := analytics.scope_warehouses();   -- admin => all analytics warehouses

  -- ---------- T1: goods-in equals a direct day-window sum of stock_docs, each doc once ----------
  -- Four windows: 30d, 90d, cross-year, all-history.
  for v_from, v_to in
    select * from (values
      (v_maxb-29, v_maxb),
      (v_maxb-89, v_maxb),
      (date '2025-12-15', date '2026-01-15'),
      (v_minb, v_maxb)
    ) w(f,t)
  loop
    v := analytics.overview(v_from, v_to, true);
    v_purch := (v->'kpis'->>'purchases')::numeric;
    v_direct := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
       where sd.type='bevetelezes'
         and (timezone('Europe/Budapest',sd.at))::date between v_from and v_to
         and sd.to_warehouse_id = any(v_wh)),0);
    if v_purch is distinct from v_direct then
      raise exception 'T1 FAIL: window % .. %: overview purchases % <> direct stock_docs sum %',
        v_from, v_to, v_purch, v_direct;
    end if;
  end loop;
  raise notice 'T1 PASS: goods-in matches direct day-window stock_docs sum (30d/90d/cross-year/all)';

  -- ---------- T2: endpoints inclusive, each doc counted exactly once ----------
  v_from := v_maxb-89; v_to := v_maxb; v_mid := v_maxb-45;
  v_a := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date between v_from and v_mid
       and sd.to_warehouse_id = any(v_wh)),0);
  v_b := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date between v_mid+1 and v_to
       and sd.to_warehouse_id = any(v_wh)),0);
  v := analytics.overview(v_from, v_to, true);
  v_purch := (v->'kpis'->>'purchases')::numeric;
  -- Splitting the window at mid must reproduce the whole (no gap at the boundary, no double count).
  -- Rounding is done once per sub-sum, so allow at most 1 Ft of rounding slack per split point.
  if abs(v_purch - (v_a + v_b)) > 1 then
    raise exception 'T2 FAIL: boundary split %+% = % <> whole-window %', v_a, v_b, v_a+v_b, v_purch;
  end if;
  -- A single-day window equals exactly that day's docs (endpoint fully inclusive).
  v_last := (select max((timezone('Europe/Budapest',sd.at))::date) from fruitsys.stock_docs sd
             where sd.type='bevetelezes' and sd.to_warehouse_id = any(v_wh));
  v := analytics.overview(v_last, v_last, true);
  v_direct := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date = v_last
       and sd.to_warehouse_id = any(v_wh)),0);
  if (v->'kpis'->>'purchases')::numeric is distinct from v_direct then
    raise exception 'T2 FAIL: single-day window % not inclusive (% <> %)', v_last,
      (v->'kpis'->>'purchases')::numeric, v_direct;
  end if;
  raise notice 'T2 PASS: endpoints inclusive, each document counted once';

  -- ---------- T3: data-incompleteness flag ----------
  -- (a) current 30-day window is incomplete; ratio still shown; light suppressed.
  v := analytics.overview(null, null, true);
  if (v->'kpis'->>'food_cost_complete')::boolean <> false then
    raise exception 'T3 FAIL: current 30d window should be flagged incomplete';
  end if;
  if v->'kpis'->>'food_cost_light' <> 'incomplete' then
    raise exception 'T3 FAIL: light should be "incomplete", got %', v->'kpis'->>'food_cost_light';
  end if;
  if (v->'kpis'->>'food_cost_pct') is null then
    raise exception 'T3 FAIL: ratio number should still be shown when incomplete';
  end if;
  -- Bistro(2) & Neo(5) are stale (last doc weeks before window end) and must be listed with last_doc.
  if not exists (select 1 from jsonb_array_elements(v->'kpis'->'food_cost_dq'->'stores') s
                 where (s->>'warehouse_id')::int = 2 and (s->>'last_doc') is not null) then
    raise exception 'T3 FAIL: Bistro(2) not listed in incomplete stores';
  end if;
  if not exists (select 1 from jsonb_array_elements(v->'kpis'->'food_cost_dq'->'stores') s
                 where (s->>'warehouse_id')::int = 5) then
    raise exception 'T3 FAIL: Neo(5) not listed in incomplete stores';
  end if;
  -- Central kitchen(7), a current daily purchaser, must NOT be flagged.
  if exists (select 1 from jsonb_array_elements(v->'kpis'->'food_cost_dq'->'stores') s
             where (s->>'warehouse_id')::int = 7) then
    raise exception 'T3 FAIL: central kitchen(7) wrongly flagged incomplete';
  end if;
  -- Irregular warehouses (Tigris 3, Time Out 11) are never eligible -> never flagged.
  if exists (select 1 from jsonb_array_elements(v->'kpis'->'food_cost_dq'->'stores') s
             where (s->>'warehouse_id')::int in (3,11)) then
    raise exception 'T3 FAIL: non-regular warehouse flagged incomplete';
  end if;
  -- (b) a dense historical month is complete (not falsely flagged by today''s staleness).
  v := analytics.overview(date '2026-02-01', date '2026-02-28', true);
  if (v->'kpis'->>'food_cost_complete')::boolean <> true then
    raise exception 'T3 FAIL: Feb-2026 window should be complete, dq=%', v->'kpis'->'food_cost_dq';
  end if;
  raise notice 'T3 PASS: incompleteness flag correct (stale tail flagged, dense history not, ratio kept)';

  -- ---------- T4: role scoping ----------
  -- store_manager @ Bistro: scope is exactly warehouse 2, one store row.
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_sm,'role','authenticated')::text, true);
  v_wh := analytics.scope_warehouses();
  if v_wh is distinct from array[2] then
    raise exception 'T4 FAIL: store_manager scope_warehouses = % (expected {2})', v_wh;
  end if;
  v := analytics.overview(v_maxb-89, v_maxb, true);
  v_direct := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date between v_maxb-89 and v_maxb
       and sd.to_warehouse_id = 2),0);
  if (v->'kpis'->>'purchases')::numeric is distinct from v_direct then
    raise exception 'T4 FAIL: store_manager goods-in % <> Bistro-only direct %',
      (v->'kpis'->>'purchases')::numeric, v_direct;
  end if;
  if jsonb_array_length(v->'stores') <> 1 then
    raise exception 'T4 FAIL: store_manager should see exactly one store, saw %', jsonb_array_length(v->'stores');
  end if;

  -- finance_audit: sees all analytics warehouses, same as admin.
  perform set_config('request.jwt.claim.sub', u_fin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_fin,'role','authenticated')::text, true);
  v_wh := analytics.scope_warehouses();  -- direct assignment (same form overview() uses)
  if (select array_agg(x order by x) from unnest(v_wh) x) is distinct from
     array(select fruitsys_warehouse_id from sync_ops.map_locations
            where include_in_analytics order by fruitsys_warehouse_id) then
    raise exception 'T4 FAIL: finance_audit does not see all analytics warehouses';
  end if;

  -- restaurant_orderer: analytics is denied entirely (42501), for overview and purchasing.
  perform set_config('request.jwt.claim.sub', u_ord::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_ord,'role','authenticated')::text, true);
  begin
    perform analytics.overview(null,null,true);
    raise exception 'T4 FAIL: restaurant_orderer was NOT denied overview()';
  exception when sqlstate '42501' then null; end;
  begin
    perform analytics.purchasing(null,null);
    raise exception 'T4 FAIL: restaurant_orderer was NOT denied purchasing()';
  exception when sqlstate '42501' then null; end;
  raise notice 'T4 PASS: role scoping (store_manager pinned, finance_audit all, orderer denied)';

  -- ---------- T5: purchasing() window alignment & scope ----------
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_admin,'role','authenticated')::text, true);
  v_wh := analytics.scope_warehouses();
  v_from := v_maxb-89; v_to := v_maxb;
  v := analytics.purchasing(v_from, v_to);
  -- trend covers exactly the window: sum of monthly nets == direct window sum (allow per-month rounding).
  select coalesce(sum((t->>'net')::numeric),0) into v_a
    from jsonb_array_elements(v->'trend') t;
  v_direct := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date between v_from and v_to
       and sd.to_warehouse_id = any(v_wh)),0);
  select count(*) into n from jsonb_array_elements(v->'trend') t;  -- months in window
  if abs(v_a - v_direct) > greatest(n,1) then
    raise exception 'T5 FAIL: purchasing trend sum % <> direct window sum % (months=%)', v_a, v_direct, n;
  end if;
  if (v->>'from')::date <> v_from or (v->>'to')::date <> v_to then
    raise exception 'T5 FAIL: purchasing from/to does not echo the requested window';
  end if;
  -- scope: store_manager sees only Bistro suppliers (their warehouse).
  perform set_config('request.jwt.claim.sub', u_sm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',u_sm,'role','authenticated')::text, true);
  v := analytics.purchasing(v_from, v_to);
  select coalesce(sum((t->>'net')::numeric),0) into v_a from jsonb_array_elements(v->'trend') t;
  v_direct := coalesce((select round(sum(total_net)) from fruitsys.stock_docs sd
     where sd.type='bevetelezes' and (timezone('Europe/Budapest',sd.at))::date between v_from and v_to
       and sd.to_warehouse_id = 2),0);
  select count(*) into n from jsonb_array_elements(v->'trend') t;
  if abs(v_a - v_direct) > greatest(n,1) then
    raise exception 'T5 FAIL: store_manager purchasing trend % <> Bistro-only %', v_a, v_direct;
  end if;
  raise notice 'T5 PASS: purchasing trend/suppliers aligned to the day window and scoped';

  raise notice 'ALL FOOD-COST WINDOW TESTS PASSED';
end $body$;

rollback;
