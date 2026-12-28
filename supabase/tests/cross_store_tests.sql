-- Integration tests for migration 014 (cross-store write guard). Rolled back at the end.
-- Proves: (A) a logged-in account with no profile cannot write; (B) a store user cannot touch
-- another store via the previously-unguarded RPCs; (C) the internal-only RPCs lost the direct-call
-- right; and that every legitimate own-store + admin cross-store flow still works unchanged.
begin;

-- ---- Layer C: the app-facing roles lost EXECUTE on the internal-only / legacy write RPCs --------
do $priv$
begin
  assert not has_function_privilege('authenticated', 'ordering.consume_fifo(uuid,uuid,numeric,text,uuid)', 'execute'),       'C consume_fifo still callable';
  assert not has_function_privilege('authenticated', 'ordering.sync_loc_qty(uuid,uuid)', 'execute'),                          'C sync_loc_qty still callable';
  assert not has_function_privilege('authenticated', 'ordering.adjust_loc_stock(uuid,uuid,numeric,text,text,uuid)', 'execute'),'C adjust_loc_stock still callable';
  assert not has_function_privilege('authenticated', 'ordering.set_loc_stock(uuid,uuid,numeric,text)', 'execute'),            'C set_loc_stock still callable';
  assert not has_function_privilege('authenticated', 'ordering.adjust_stock(uuid,numeric,text,text,uuid)', 'execute'),        'C adjust_stock still callable';
  assert not has_function_privilege('authenticated', 'ordering.set_stock(uuid,numeric,text)', 'execute'),                     'C set_stock still callable';
  -- the still-used RPCs stay callable
  assert has_function_privilege('authenticated', 'ordering.add_batch(uuid,uuid,numeric,date,date,text)', 'execute'),          'C add_batch must stay callable';
  assert has_function_privilege('authenticated', 'ordering.set_total_fifo(uuid,uuid,numeric,text)', 'execute'),               'C set_total_fifo must stay callable';
  assert has_function_privilege('authenticated', 'ordering.send_back(uuid,uuid,numeric,text)', 'execute'),                    'C send_back must stay callable';
  assert has_function_privilege('authenticated', 'ordering.receive_return(uuid)', 'execute'),                                 'C receive_return must stay callable';
  raise notice '014 layer C (revokes): ok';
end $priv$;

do $body$
declare
  u_a uuid := gen_random_uuid();     -- store_manager at store A
  u_b uuid := gen_random_uuid();     -- store_manager at store B
  u_boss uuid := gen_random_uuid();  -- admin, no location (group-wide)
  u_ghost uuid := gen_random_uuid(); -- logged-in but NO ordering.profiles row (my_role() is NULL)
  cen uuid; loc_a uuid; loc_b uuid; it uuid; bid_a uuid; bid_b uuid; ret uuid; v numeric; ok boolean;
begin
  insert into auth.users (id, email) values
    (u_a,'x-a@x'),(u_b,'x-b@x'),(u_boss,'x-boss@x'),(u_ghost,'x-ghost@x');
  -- central kitchen is whatever send_back() picks (oldest active central); create one only if the
  -- DB has none, so this test is portable to both a prod-restore and a fresh schema.
  select id into cen from ordering.locations where is_central and is_active order by created_at limit 1;
  if cen is null then
    insert into ordering.locations (code, name_en, is_central) values ('XCEN','X Central', true) returning id into cen;
  end if;
  insert into ordering.locations (code, name_en, is_central) values ('XA','X Store A', false) returning id into loc_a;
  insert into ordering.locations (code, name_en, is_central) values ('XB','X Store B', false) returning id into loc_b;
  insert into ordering.profiles (user_id, role, location_id, full_name) values
    (u_a,'store_manager', loc_a, 'A-Mgr'),
    (u_b,'store_manager', loc_b, 'B-Mgr'),
    (u_boss,'admin', null, 'Boss');
  -- NB: u_ghost deliberately has NO profiles row.
  insert into ordering.catalog_items (name_en, kind, stock_unit, shelf_life_days) values ('X Item','ingredient','g',30) returning id into it;

  -- seed one batch at each store so cross-store targets exist
  perform set_config('request.jwt.claim.sub', u_a::text, true);
  bid_a := ordering.add_batch(loc_a, it, 100, current_date, null, 'seed A');
  perform set_config('request.jwt.claim.sub', u_b::text, true);
  bid_b := ordering.add_batch(loc_b, it, 100, current_date, null, 'seed B');

  -- =========================================================================
  -- B. store A must NOT be able to write store B (now acting as store A)
  -- =========================================================================
  perform set_config('request.jwt.claim.sub', u_a::text, true);
  assert ordering.my_role()::text = 'store_manager' and ordering.my_location() = loc_a, 'identity A wrong';

  begin perform ordering.add_batch(loc_b, it, 999, current_date, null, 'attack'); ok:=false; exception when others then ok:=true; end;
  assert ok, 'B1 add_batch to other store must fail';

  begin perform ordering.add_loc_item(loc_b, it); ok:=false; exception when others then ok:=true; end;
  assert ok, 'B2 add_loc_item to other store must fail';

  begin perform ordering.set_total_fifo(loc_b, it, 5, 'attack'); ok:=false; exception when others then ok:=true; end;
  assert ok, 'B3 set_total_fifo on other store must fail';

  begin perform ordering.send_back(loc_b, it, 10, 'attack'); ok:=false; exception when others then ok:=true; end;
  assert ok, 'B4 send_back from other store must fail';

  begin perform ordering.scrap_batch(bid_b, 'attack'); ok:=false; exception when others then ok:=true; end;
  assert ok, 'B5 scrap_batch of other store''s batch must fail';

  -- store B's stock is completely untouched by all the attacks above
  select coalesce(sum(qty),0) into v from ordering.stock_batches where location_id = loc_b and catalog_item_id = it;
  assert v = 100, 'B6 store B stock must be unchanged (100), got '||v;
  assert exists (select 1 from ordering.stock_batches where id = bid_b and qty = 100), 'B6b store B batch intact';
  assert not exists (select 1 from ordering.location_stock where location_id = loc_b and catalog_item_id <> it), 'B6c no stray loc rows';

  -- direct table DML across stores is still refused by RLS (defense already present; sanity check)
  -- (checked separately below under role authenticated)

  -- =========================================================================
  -- A. a logged-in account with NO profile cannot write anything
  -- =========================================================================
  perform set_config('request.jwt.claim.sub', u_ghost::text, true);
  assert ordering.my_role() is null, 'ghost should have null role';

  begin perform ordering.add_batch(loc_a, it, 5, current_date, null, 'ghost'); ok:=false; exception when others then ok:=true; end;
  assert ok, 'A1 ghost add_batch must fail';
  -- direct DML hits the Layer-A trigger
  begin insert into ordering.location_stock(location_id, catalog_item_id, qty) values (loc_a, it, 1); ok:=false; exception when others then ok:=true; end;
  assert ok, 'A2 ghost direct insert must fail (guard_app_member)';

  -- a BACKEND write (no JWT subject at all) must NOT be blocked by Layer A
  perform set_config('request.jwt.claim.sub', '', true);
  assert auth.uid() is null, 'no-jwt should yield null uid';
  insert into ordering.stock_batches(location_id, catalog_item_id, qty, produced_on) values (loc_a, it, 1, current_date);
  assert exists (select 1 from ordering.stock_batches where location_id=loc_a and qty=1 and note is null), 'A3 backend write must succeed';
  delete from ordering.stock_batches where location_id=loc_a and qty=1 and note is null;  -- undo the probe

  -- =========================================================================
  -- Regression: every legitimate OWN-store flow still works for store A
  -- =========================================================================
  perform set_config('request.jwt.claim.sub', u_a::text, true);
  perform ordering.add_batch(loc_a, it, 50, current_date, null, 'own add');
  select coalesce(sum(qty),0) into v from ordering.stock_batches where location_id=loc_a and catalog_item_id=it;
  assert v = 150, 'R1 own add_batch ok, expected 150 got '||v;

  perform ordering.set_total_fifo(loc_a, it, 40, 'own count');  -- reduce 150 -> 40 via FIFO
  select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
  assert v = 40, 'R2 own set_total_fifo ok, expected 40 got '||v;

  perform ordering.add_loc_item(loc_a, it);   -- idempotent own-store op
  ret := ordering.send_back(loc_a, it, 10, 'own return');   -- own -> central
  assert exists (select 1 from ordering.stock_returns where id = ret and from_location = loc_a and to_location = cen and status='pending'), 'R3 own send_back ok';
  select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
  assert v = 30, 'R3b send_back drew own stock down to 30, got '||v;

  -- own stocktake full flow (already guarded in 011 — regression that 014 didn't break it)
  declare st uuid;
  begin
    st := ordering.stocktake_start(loc_a, 'reg');
    perform ordering.stocktake_count(st, it, 25);
    perform ordering.stocktake_close(st, false);
    select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
    assert v = 25, 'R4 own stocktake applied, expected 25 got '||v;
  end;

  -- own supplier receipt (already guarded) still works
  perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_a, 'lines',
    jsonb_build_array(jsonb_build_object('item_id', it, 'unit_name','g','unit_factor',1,'qty',10,'unit_price_net',1))));
  select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
  assert v = 35, 'R5 own goods receipt ok, expected 35 got '||v;

  -- scrap own batch (add a fresh one first; the seed batch was FIFO-consumed above)
  bid_a := ordering.add_batch(loc_a, it, 5, current_date, null, 'to scrap');
  select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
  assert v = 40, 'R6a pre-scrap stock 40, got '||v;
  perform ordering.scrap_batch(bid_a, 'own scrap');
  assert not exists (select 1 from ordering.stock_batches where id = bid_a), 'R6 own scrap_batch removed the batch';
  select qty into v from ordering.location_stock where location_id=loc_a and catalog_item_id=it;
  assert v = 35, 'R6b stock back to 35 after scrap, got '||v;

  -- =========================================================================
  -- Admin keeps full cross-store reach (central kitchen operates every site)
  -- =========================================================================
  perform set_config('request.jwt.claim.sub', u_boss::text, true);
  assert ordering.my_role()::text = 'admin', 'identity boss wrong';
  perform ordering.add_batch(loc_b, it, 7, current_date, null, 'admin cross');       -- writes store B
  perform ordering.set_total_fifo(loc_a, it, 99, 'admin cross');                     -- writes store A
  perform ordering.receive_return(ret);                                              -- receives the return at central
  assert (select status from ordering.stock_returns where id = ret) = 'received', 'R7 admin receive_return ok';
  select qty into v from ordering.location_stock where location_id = cen and catalog_item_id = it;
  assert v = 10, 'R7b central received the 10 units, got '||coalesce(v::text,'null');

  raise notice 'cross-store tests: all passed';
end $body$;

-- ---- RLS cross-store sanity, as the store A user (direct PostgREST-style DML) -------------------
set local role authenticated;
select set_config('request.jwt.claim.sub', (select user_id::text from ordering.profiles where full_name='A-Mgr'), true);
do $rls$ begin
  -- store A can read its own stock but not store B's
  assert exists (select 1 from ordering.location_stock ls where ls.location_id = ordering.my_location()), 'RLS own stock visible';
  assert not exists (select 1 from ordering.location_stock ls where ls.location_id <> ordering.my_location()
                     and ls.location_id in (select id from ordering.locations where code='XB')), 'RLS store B stock leaked';
  -- store A cannot directly update store B's stock row
  declare n int; begin
    update ordering.location_stock set qty = qty + 1 where location_id in (select id from ordering.locations where code='XB');
    get diagnostics n = row_count; assert n = 0, 'RLS store B direct update must affect 0 rows';
  end;
  raise notice 'RLS cross-store sanity: ok';
end $rls$;
reset role;

rollback;
