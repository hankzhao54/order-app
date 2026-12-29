-- ================================================================================================
-- Tests for migration 025_dq_unit_price_consistency.sql
--
-- Runs entirely inside a transaction ending with ROLLBACK — zero data persists.
-- Verifies:
--   T1: Neo Jázmin tea (qty=1,246,500 g, book_value=4,986,000 Ft) reports unit_price = 4.0000
--       (matching book_value / qty and fifo_price), NOT 0 from last_price.
--   T2: Darált Sertés Mix_KK, Vörös Marha_KK (Time Out & Czakó), Paradicsom szósz_KK report
--       unit_price = book_value / qty (matching fifo_price) AND identical unit_price inside their
--       unit_price_abnormal issue params (zero cards show two conflicting unit prices).
--   T3: Global invariant across ALL rows of analytics.dq_items():
--         * Every material row with qty > 0 has unit_price != null and qty * unit_price ≈ book_value.
--         * Every material row with qty <= 0 has unit_price IS NULL (no divide by 0/negative).
--         * No card ever has an issue params.unit_price differing from the card's unit_price.
--   T4: Ownership (postgres) and grants (authenticated only, anon/public revoked, orderer denied).
-- ================================================================================================

begin;

do $body$
declare
  u_admin uuid := gen_random_uuid();
  u_ord   uuid := gen_random_uuid();
  loc_bistro uuid;
  v_res   jsonb;
  v_row   jsonb;
  v_iss   jsonb;
  v_qty   numeric;
  v_val   numeric;
  v_up    numeric;
  v_iup   numeric;
  v_cnt_pos int := 0;
  v_cnt_le0 int := 0;
  v_owner text;
begin
  select location_id into loc_bistro from sync_ops.map_locations where fruitsys_warehouse_id = 2 limit 1;

  insert into auth.users (id, email) values
    (u_admin, 'dq25-admin@test.local'),
    (u_ord,   'dq25-ord@test.local');
  insert into ordering.profiles (user_id, role, location_id, is_active) values
    (u_admin, 'admin',              null,       true),
    (u_ord,   'restaurant_orderer', loc_bistro, true);

  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_admin, 'role', 'authenticated')::text, true);

  v_res := analytics.dq_items(null);

  -- T1: Neo Jázmin tea (wh=5)
  select elem into v_row
  from jsonb_array_elements(v_res->'rows') elem
  where elem->>'subject' = 'Jázmin tea' and (elem->>'warehouse_id')::int = 5;

  if v_row is null then
    raise exception 'T1 FAIL: Neo Jázmin tea not found in dq_items';
  end if;
  if abs((v_row->>'unit_price')::numeric - 4.0) > 0.01 then
    raise exception 'T1 FAIL: Neo Jázmin tea unit_price = % (expected 4.0)', v_row->>'unit_price';
  end if;
  raise notice 'T1 PASS: Neo Jázmin tea unit_price = % (matches 4,986,000 / 1,246,500 = 4)', v_row->>'unit_price';

  -- T2: Darált Sertés Mix_KK (wh=7), Vörös Marha_KK (wh=11 & wh=6), Paradicsom szósz_KK (wh=7)
  for v_row in
    select elem from jsonb_array_elements(v_res->'rows') elem
    where (elem->>'subject' = 'Darált Sertés Mix_KK' and (elem->>'warehouse_id')::int = 7)
       or (elem->>'subject' = 'Vörös Marha_KK' and (elem->>'warehouse_id')::int in (6, 11))
       or (elem->>'subject' = 'Paradicsom szósz_KK' and (elem->>'warehouse_id')::int = 7)
  loop
    v_qty := (v_row->>'qty')::numeric;
    v_val := (v_row->>'book_value')::numeric;
    v_up  := (v_row->>'unit_price')::numeric;
    if v_up is null or abs(v_up - (v_val / v_qty)) > 0.01 then
      raise exception 'T2 FAIL (% wh=%): unit_price % <> book_value/qty %',
        v_row->>'subject', v_row->>'warehouse_id', v_up, v_val / v_qty;
    end if;
    for v_iss in select e from jsonb_array_elements(v_row->'issues') e where e->>'code' = 'unit_price_abnormal' loop
      v_iup := (v_iss->'params'->>'unit_price')::numeric;
      if v_iup is distinct from v_up then
        raise exception 'T2 FAIL (% wh=%): issue params.unit_price % <> card unit_price %',
          v_row->>'subject', v_row->>'warehouse_id', v_iup, v_up;
      end if;
    end loop;
  end loop;
  raise notice 'T2 PASS: Darált Sertés Mix_KK, Vörös Marha_KK (wh=6/11), Paradicsom szósz_KK card & issue unit prices match value/qty';

  -- T3: Global invariant across ALL returned dq_items rows
  for v_row in select elem from jsonb_array_elements(v_res->'rows') elem where elem->>'subject_type' = 'material' loop
    v_qty := (v_row->>'qty')::numeric;
    v_val := (v_row->>'book_value')::numeric;
    v_up  := (v_row->>'unit_price')::numeric;

    if v_qty is not null and v_qty > 0 then
      v_cnt_pos := v_cnt_pos + 1;
      if v_val is not null and (v_up is null or abs(v_qty * v_up - v_val) > greatest(1.0, v_qty * 0.0002)) then
        raise exception 'T3 FAIL (% wh=%): qty (%) * unit_price (%) <> book_value (%)',
          v_row->>'subject', v_row->>'warehouse_id', v_qty, v_up, v_val;
      end if;
      for v_iss in select e from jsonb_array_elements(v_row->'issues') e where e->>'code' = 'unit_price_abnormal' loop
        v_iup := (v_iss->'params'->>'unit_price')::numeric;
        if v_iup is not null and v_iup is distinct from v_up then
          raise exception 'T3 FAIL (% wh=%): conflicting unit prices on same card (% vs %)',
            v_row->>'subject', v_row->>'warehouse_id', v_iup, v_up;
        end if;
      end loop;
    elsif v_qty is not null and v_qty <= 0 then
      v_cnt_le0 := v_cnt_le0 + 1;
      if v_up is not null then
        raise exception 'T3 FAIL (% wh=%): qty <= 0 (%) must have NULL unit_price, got %',
          v_row->>'subject', v_row->>'warehouse_id', v_qty, v_up;
      end if;
    end if;
  end loop;
  raise notice 'T3 PASS: global invariants verified across % positive-qty and % non-positive-qty material cards', v_cnt_pos, v_cnt_le0;

  -- T4: Ownership & grants
  select pg_get_userbyid(proowner) into v_owner
  from pg_proc where oid = 'analytics.dq_items(text)'::regprocedure;
  if v_owner <> 'postgres' then
    raise exception 'T4 FAIL: dq_items owner is % (expected postgres)', v_owner;
  end if;
  if has_function_privilege('anon', 'analytics.dq_items(text)', 'execute')
     or has_function_privilege('public', 'analytics.dq_items(text)', 'execute') then
    raise exception 'T4 FAIL: anon/public must not execute dq_items';
  end if;

  perform set_config('request.jwt.claim.sub', u_ord::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', u_ord, 'role', 'authenticated')::text, true);
  begin
    perform analytics.dq_items(null);
    raise exception 'T4 FAIL: restaurant_orderer was not denied dq_items()';
  exception when sqlstate '42501' then null; end;

  raise notice 'T4 PASS: ownership and role/anon grants verified';
  raise notice 'ALL DQ_UNIT_PRICE_CONSISTENCY TESTS PASSED (T1..T4)';
end $body$;

rollback;
