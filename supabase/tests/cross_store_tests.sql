-- Security tests for migration 014 (cross-store write guard). begin; ... rollback; — nothing persists.
-- Covers: (C) EXECUTE revokes; (5) by-id / by-param cross-store attacks for store_manager AND
-- restaurant_orderer against another store's live records, plus a no-profile account against every
-- frontend write RPC; and (6) hardened rejection assertions — a rejection only counts when the error
-- is SQLSTATE 42501 or a known authorization/ownership message, so an unrelated error (not-found,
-- bad-state, check_violation) is NOT mistaken for the guard working. Each attack also asserts the
-- target's data did not change; a call that neither raises nor changes anything is flagged on its own.
begin;
set local client_min_messages = warning;

-- ---- Layer C: app roles lost direct EXECUTE on internal-only / legacy write RPCs (service_role keeps it)
do $priv$
begin
  assert not has_function_privilege('authenticated','ordering.consume_fifo(uuid,uuid,numeric,text,uuid)','execute'), 'C consume_fifo authenticated';
  assert not has_function_privilege('anon','ordering.consume_fifo(uuid,uuid,numeric,text,uuid)','execute'),          'C consume_fifo anon';
  assert     has_function_privilege('service_role','ordering.consume_fifo(uuid,uuid,numeric,text,uuid)','execute'),   'C consume_fifo service_role must stay';
  assert not has_function_privilege('authenticated','ordering.sync_loc_qty(uuid,uuid)','execute'),                    'C sync_loc_qty';
  assert not has_function_privilege('authenticated','ordering.adjust_loc_stock(uuid,uuid,numeric,text,text,uuid)','execute'),'C adjust_loc_stock';
  assert not has_function_privilege('authenticated','ordering.set_loc_stock(uuid,uuid,numeric,text)','execute'),      'C set_loc_stock';
  assert not has_function_privilege('authenticated','ordering.adjust_stock(uuid,numeric,text,text,uuid)','execute'),  'C adjust_stock';
  assert not has_function_privilege('authenticated','ordering.set_stock(uuid,numeric,text)','execute'),               'C set_stock';
  assert has_function_privilege('authenticated','ordering.add_batch(uuid,uuid,numeric,date,date,text)','execute'),    'C add_batch stays';
  assert has_function_privilege('authenticated','ordering.receive_return(uuid)','execute'),                           'C receive_return stays';
  raise notice '014 layer C (revokes): ok';
end $priv$;

create temp table _res(section text, case_name text, outcome text, detail text) on commit drop;

-- classifier (item 6): outcome of one attack attempt. probe_sql returns the target's state as text.
create function pg_temp.attack(sec text, nm text, call_sql text, probe_sql text) returns void language plpgsql as $fn$
declare before_v text; after_v text; st text; msg text;
begin
  execute probe_sql into before_v;
  begin
    execute call_sql;
    execute probe_sql into after_v;
    if before_v is distinct from after_v then
      insert into _res values(sec,nm,'BREACH','no error; target changed: '||coalesce(before_v,'∅')||' -> '||coalesce(after_v,'∅'));
    else
      insert into _res values(sec,nm,'no_error_no_change','silent no-op; target still '||coalesce(before_v,'∅'));
    end if;
  exception when others then
    st := SQLSTATE; msg := SQLERRM;
    execute probe_sql into after_v;
    if before_v is distinct from after_v then
      insert into _res values(sec,nm,'BREACH_RAISED_BUT_CHANGED',st||': '||left(msg,80));
    elsif st = '42501' or msg ~* '(cross-store write denied|no store profile|not signed in|you can only|not your location|only kitchen|only the kitchen|only staff|only the driver|only a manager|only the creator|your account cannot|your account has no|you cannot reopen|permission denied for)' then
      insert into _res values(sec,nm,'denied',st||': '||left(msg,70));
    else
      insert into _res values(sec,nm,'OTHER_ERROR',st||': '||left(msg,80));
    end if;
  end;
end $fn$;
create function pg_temp.as_user(u uuid) returns void language sql as
  $$ select set_config('request.jwt.claim.sub', coalesce(u::text,''), true) $$;

do $body$
declare
  sm_a uuid := gen_random_uuid();  -- store_manager @ A (owner of the target records)
  sm_b uuid := gen_random_uuid();  -- store_manager @ B (attacker)
  ro_b uuid := gen_random_uuid();  -- restaurant_orderer @ B (attacker)
  km   uuid := gen_random_uuid();  -- kitchen_manager (sets up kitchen state)
  ghost uuid := gen_random_uuid(); -- logged-in, NO profile
  cen uuid; loc_a uuid; loc_b uuid; mk uuid; pu uuid;
  ord_disp uuid; line_disp uuid;   -- store A order with a DISPATCHED line (receive_items target)
  ord_rdy uuid; line_ready uuid;   -- store A order with a READY (dispatchable) line
  ord_open uuid; line_open uuid;   -- store A submitted order + pending line
  batch_a uuid; gr_a uuid; stk_a uuid; task_a uuid; ret_a uuid;
  atk record; v numeric;
begin
  insert into auth.users(id,email) values (sm_a,'c-sma@x'),(sm_b,'c-smb@x'),(ro_b,'c-rob@x'),(km,'c-km@x'),(ghost,'c-ghost@x');
  select id into cen from ordering.locations where is_central and is_active order by created_at limit 1;
  if cen is null then insert into ordering.locations(code,name_en,is_central) values('CCEN','C Central',true) returning id into cen; end if;
  insert into ordering.locations(code,name_en,is_central) values('CA','C Store A',false) returning id into loc_a;
  insert into ordering.locations(code,name_en,is_central) values('CB','C Store B',false) returning id into loc_b;
  insert into ordering.profiles(user_id,role,location_id,full_name) values
    (sm_a,'store_manager',loc_a,'SMA'),(sm_b,'store_manager',loc_b,'SMB'),
    (ro_b,'restaurant_orderer',loc_b,'ROB'),(km,'kitchen_manager',null,'KM');
  insert into ordering.catalog_items(name_en,kind,stock_unit,order_unit,default_fulfillment,shelf_life_days) values('C Make','product','pcs','pcs','make',14) returning id into mk;
  insert into ordering.catalog_items(name_en,kind,stock_unit,order_unit,default_fulfillment) values('C Buy','ingredient','kg','kg','purchase') returning id into pu;

  -- ---- build store A's live records (as the legitimate owner / kitchen) -----------------------
  perform pg_temp.as_user(sm_a);
  gr_a := ordering.post_goods_receipt(jsonb_build_object('location_id',loc_a,'lines',
          jsonb_build_array(jsonb_build_object('item_id',pu,'unit_name','kg','unit_factor',1,'qty',10,'unit_price_net',2))));
  select id into batch_a from ordering.stock_batches where location_id=loc_a and catalog_item_id=pu limit 1;
  stk_a := ordering.stocktake_start(loc_a,'open count');                         -- OPEN stocktake at A
  ret_a := ordering.send_back(loc_a, pu, 2, 'ret');                              -- pending return A->central
  ord_open := (ordering.submit_order(loc_a,'weekly',jsonb_build_array(jsonb_build_object('id',pu,'qty',3)),'[]'::jsonb,null,date '2027-03-01')->>'orderId')::uuid;
  select id into line_open from ordering.order_items where order_id=ord_open;
  task_a := (select id from ordering.procurement_tasks limit 1);                 -- from the store procurement? none yet
  -- make a procurement task owned by store A
  perform ordering.submit_order(loc_a,'procurement',jsonb_build_array(jsonb_build_object('id',pu,'qty',1)),'[]'::jsonb,null,null);
  select pt.id into task_a from ordering.procurement_tasks pt join ordering.order_items oi on oi.id=pt.source_order_item_id
    join ordering.orders o on o.id=oi.order_id where o.location_id=loc_a limit 1;
  -- a dispatched line at A (km produces + dispatches)
  ord_disp := (ordering.submit_order(loc_a,'weekly',jsonb_build_array(jsonb_build_object('id',mk,'qty',4)),'[]'::jsonb,null,date '2027-03-08')->>'orderId')::uuid;
  select id into line_disp from ordering.order_items where order_id=ord_disp;
  perform pg_temp.as_user(km);
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id',line_disp,'fulfilled',4)));
  perform ordering.dispatch_items(array[line_disp]);                             -- now 'dispatched'
  -- a READY (not yet dispatched) line at A, for the no-profile dispatch_items test
  perform pg_temp.as_user(sm_a);
  ord_rdy := (ordering.submit_order(loc_a,'weekly',jsonb_build_array(jsonb_build_object('id',mk,'qty',2)),'[]'::jsonb,null,date '2027-03-15')->>'orderId')::uuid;
  select id into line_ready from ordering.order_items where order_id=ord_rdy;
  perform pg_temp.as_user(km);
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id',line_ready,'fulfilled',2)));  -- -> 'ready'

  -- =============================================================================================
  -- ITEM 5: cross-store attacks. Attacker ∈ {store_manager@B, restaurant_orderer@B}; target = store A.
  -- =============================================================================================
  for atk in select * from (values (sm_b,'sm_b'),(ro_b,'ro_b')) a(uid,lbl) loop
    perform pg_temp.as_user(atk.uid);

    perform pg_temp.attack('5.'||atk.lbl,'edit_batch(other store batch)',
      format('select ordering.edit_batch(%L,999,%L)',batch_a,'x'),
      format('select qty::text from ordering.stock_batches where id=%L',batch_a));
    perform pg_temp.attack('5.'||atk.lbl,'scrap_batch(other store batch)',
      format('select ordering.scrap_batch(%L,%L)',batch_a,'x'),
      format('select coalesce((select qty::text from ordering.stock_batches where id=%L),%L)',batch_a,'GONE'));
    perform pg_temp.attack('5.'||atk.lbl,'void_goods_receipt(other store receipt)',
      format('select ordering.void_goods_receipt(%L,%L)',gr_a,'x'),
      format('select (voided_at is not null)::text from ordering.goods_receipts where id=%L',gr_a));
    perform pg_temp.attack('5.'||atk.lbl,'post_goods_receipt(other store loc)',
      format('select ordering.post_goods_receipt(jsonb_build_object(%L,%L::text,%L,jsonb_build_array(jsonb_build_object(%L,%L::text,%L,1,%L,1,%L,1))))','location_id',loc_a,'lines','item_id',pu,'unit_factor','qty','unit_price_net'),
      format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
    perform pg_temp.attack('5.'||atk.lbl,'add_batch(other store loc)',
      format('select ordering.add_batch(%L,%L,50,current_date,null,%L)',loc_a,pu,'x'),
      format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
    perform pg_temp.attack('5.'||atk.lbl,'set_total_fifo(other store loc)',
      format('select ordering.set_total_fifo(%L,%L,0,%L)',loc_a,pu,'x'),
      format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
    perform pg_temp.attack('5.'||atk.lbl,'add_loc_item(other store loc)',
      format('select ordering.add_loc_item(%L,%L)',loc_a,mk),
      format('select count(*)::text from ordering.location_stock where location_id=%L and catalog_item_id=%L',loc_a,mk));
    perform pg_temp.attack('5.'||atk.lbl,'send_back(other store loc)',
      format('select ordering.send_back(%L,%L,1,%L)',loc_a,pu,'x'),
      format('select count(*)::text from ordering.stock_returns where from_location=%L',loc_a));
    perform pg_temp.attack('5.'||atk.lbl,'receive_return(central-bound return)',
      format('select ordering.receive_return(%L)',ret_a),
      format('select status::text from ordering.stock_returns where id=%L',ret_a));
    perform pg_temp.attack('5.'||atk.lbl,'update_order_line(other store line)',
      format('select ordering.update_order_line(%L,99)',line_open),
      format('select quantity::text from ordering.order_items where id=%L',line_open));
    perform pg_temp.attack('5.'||atk.lbl,'delete_order_line(other store line)',
      format('select ordering.delete_order_line(%L)',line_open),
      format('select count(*)::text from ordering.order_items where id=%L',line_open));
    perform pg_temp.attack('5.'||atk.lbl,'receive_items(other store dispatched)',
      format('select ordering.receive_items(array[%L]::uuid[])',line_disp),
      format('select dispatch_status::text from ordering.order_items where id=%L',line_disp));
    perform pg_temp.attack('5.'||atk.lbl,'set_orders_status(other store cancel)',
      format('select ordering.set_orders_status(array[%L]::uuid[],%L)',ord_open,'cancel'),
      format('select status::text from ordering.orders where id=%L',ord_open));
    perform pg_temp.attack('5.'||atk.lbl,'stocktake_count(other store)',
      format('select ordering.stocktake_count(%L,%L,123)',stk_a,pu),
      format('select coalesce((select counted_qty::text from ordering.stocktake_lines where stocktake_id=%L and catalog_item_id=%L),%L)',stk_a,pu,'none'));
    perform pg_temp.attack('5.'||atk.lbl,'stocktake_close(other store)',
      format('select ordering.stocktake_close(%L,false)',stk_a),
      format('select status::text from ordering.stocktakes where id=%L',stk_a));
    perform pg_temp.attack('5.'||atk.lbl,'stocktake_cancel(other store)',
      format('select ordering.stocktake_cancel(%L)',stk_a),
      format('select status::text from ordering.stocktakes where id=%L',stk_a));
    perform pg_temp.attack('5.'||atk.lbl,'set_procurement_task_status(other store, bought)',
      format('select ordering.set_procurement_task_status(%L,%L,null)',task_a,'bought'),
      format('select status::text from ordering.procurement_tasks where id=%L',task_a));
    perform pg_temp.attack('5.'||atk.lbl,'set_procurement_task_status(other store, reopen)',
      format('select ordering.set_procurement_task_status(%L,%L,null)',task_a,'pending'),
      format('select status::text from ordering.procurement_tasks where id=%L',task_a));
    perform pg_temp.attack('5.'||atk.lbl,'delete_procurement_task(other store)',
      format('select ordering.delete_procurement_task(%L)',task_a),
      format('select count(*)::text from ordering.procurement_tasks where id=%L',task_a));
    perform pg_temp.attack('5.'||atk.lbl,'submit_order(other store id)',
      format('select ordering.submit_order(%L,%L,jsonb_build_array(jsonb_build_object(%L,%L::text,%L,1)),%L::jsonb,null,date %L)',loc_a,'weekly','id',pu,'qty','[]','2027-04-01'),
      format('select count(*)::text from ordering.orders where location_id=%L',loc_a));
  end loop;

  -- =============================================================================================
  -- no-profile account against every frontend write RPC (each must be refused; data unchanged)
  -- =============================================================================================
  perform pg_temp.as_user(ghost);
  perform pg_temp.attack('5.ghost','submit_order',
    format('select ordering.submit_order(%L,%L,jsonb_build_array(jsonb_build_object(%L,%L::text,%L,1)),%L::jsonb,null,date %L)',loc_a,'weekly','id',pu,'qty','[]','2027-05-01'),
    format('select count(*)::text from ordering.orders where location_id=%L',loc_a));
  perform pg_temp.attack('5.ghost','add_batch', format('select ordering.add_batch(%L,%L,5,current_date,null,%L)',loc_a,pu,'g'),
    format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
  perform pg_temp.attack('5.ghost','edit_batch', format('select ordering.edit_batch(%L,1,%L)',batch_a,'g'),
    format('select qty::text from ordering.stock_batches where id=%L',batch_a));
  perform pg_temp.attack('5.ghost','scrap_batch', format('select ordering.scrap_batch(%L,%L)',batch_a,'g'),
    format('select coalesce((select qty::text from ordering.stock_batches where id=%L),%L)',batch_a,'GONE'));
  perform pg_temp.attack('5.ghost','set_total_fifo', format('select ordering.set_total_fifo(%L,%L,0,%L)',loc_a,pu,'g'),
    format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
  perform pg_temp.attack('5.ghost','add_loc_item', format('select ordering.add_loc_item(%L,%L)',loc_a,mk),
    format('select count(*)::text from ordering.location_stock where location_id=%L and catalog_item_id=%L',loc_a,mk));
  perform pg_temp.attack('5.ghost','send_back', format('select ordering.send_back(%L,%L,1,%L)',loc_a,pu,'g'),
    format('select count(*)::text from ordering.stock_returns where from_location=%L',loc_a));
  perform pg_temp.attack('5.ghost','post_goods_receipt',
    format('select ordering.post_goods_receipt(jsonb_build_object(%L,%L::text,%L,jsonb_build_array(jsonb_build_object(%L,%L::text,%L,1,%L,1))))','location_id',loc_a,'lines','item_id',pu,'qty','unit_factor'),
    format('select coalesce(sum(qty),0)::text from ordering.stock_batches where location_id=%L and catalog_item_id=%L',loc_a,pu));
  perform pg_temp.attack('5.ghost','void_goods_receipt', format('select ordering.void_goods_receipt(%L,%L)',gr_a,'g'),
    format('select (voided_at is not null)::text from ordering.goods_receipts where id=%L',gr_a));
  perform pg_temp.attack('5.ghost','receive_return', format('select ordering.receive_return(%L)',ret_a),
    format('select status::text from ordering.stock_returns where id=%L',ret_a));
  perform pg_temp.attack('5.ghost','update_order_line', format('select ordering.update_order_line(%L,9)',line_open),
    format('select quantity::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','delete_order_line', format('select ordering.delete_order_line(%L)',line_open),
    format('select count(*)::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','kitchen_set_produced', format('select ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object(%L,%L::text,%L,1)))','id',line_open,'fulfilled'),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','kitchen_use_stock', format('select ordering.kitchen_use_stock(%L)',line_open),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','kitchen_reset_item', format('select ordering.kitchen_reset_item(%L)',line_disp),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_disp));
  perform pg_temp.attack('5.ghost','mark_item_bought', format('select ordering.mark_item_bought(%L)',line_open),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','mark_item_unavailable', format('select ordering.mark_item_unavailable(%L,%L)',line_open,'g'),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','send_item_to_buyer', format('select ordering.send_item_to_buyer(%L,%L)',line_open,'g'),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_open));
  perform pg_temp.attack('5.ghost','dispatch_items', format('select ordering.dispatch_items(array[%L]::uuid[])',line_ready),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_ready));
  perform pg_temp.attack('5.ghost','deliver_items', format('select ordering.deliver_items(array[%L]::uuid[],null)',line_disp),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_disp));
  perform pg_temp.attack('5.ghost','receive_items', format('select ordering.receive_items(array[%L]::uuid[])',line_disp),
    format('select dispatch_status::text from ordering.order_items where id=%L',line_disp));
  perform pg_temp.attack('5.ghost','set_orders_packed', format('select ordering.set_orders_packed(array[%L]::uuid[],true)',ord_open),
    format('select (packed_at is not null)::text from ordering.orders where id=%L',ord_open));
  perform pg_temp.attack('5.ghost','set_orders_status', format('select ordering.set_orders_status(array[%L]::uuid[],%L)',ord_open,'cancel'),
    format('select status::text from ordering.orders where id=%L',ord_open));
  perform pg_temp.attack('5.ghost','set_procurement_task_status', format('select ordering.set_procurement_task_status(%L,%L,null)',task_a,'bought'),
    format('select status::text from ordering.procurement_tasks where id=%L',task_a));
  perform pg_temp.attack('5.ghost','delete_procurement_task', format('select ordering.delete_procurement_task(%L)',task_a),
    format('select count(*)::text from ordering.procurement_tasks where id=%L',task_a));
  -- loc_a already has an OPEN stocktake, so stocktake_start there returns the existing id with no write
  -- (a genuine silent no-op). loc_b has none, so this call must attempt an INSERT and be denied by Layer A.
  perform pg_temp.attack('5.ghost','stocktake_start(open exists)', format('select ordering.stocktake_start(%L,%L)',loc_a,'g'),
    format('select count(*)::text from ordering.stocktakes where location_id=%L',loc_a));
  perform pg_temp.attack('5.ghost','stocktake_start(must insert)', format('select ordering.stocktake_start(%L,%L)',loc_b,'g'),
    format('select count(*)::text from ordering.stocktakes where location_id=%L',loc_b));
  perform pg_temp.attack('5.ghost','stocktake_count', format('select ordering.stocktake_count(%L,%L,1)',stk_a,pu),
    format('select coalesce((select counted_qty::text from ordering.stocktake_lines where stocktake_id=%L and catalog_item_id=%L),%L)',stk_a,pu,'none'));
  perform pg_temp.attack('5.ghost','stocktake_close', format('select ordering.stocktake_close(%L,false)',stk_a),
    format('select status::text from ordering.stocktakes where id=%L',stk_a));
  perform pg_temp.attack('5.ghost','stocktake_cancel', format('select ordering.stocktake_cancel(%L)',stk_a),
    format('select status::text from ordering.stocktakes where id=%L',stk_a));
  perform pg_temp.attack('5.ghost','save_recipe', format('select ordering.save_recipe(jsonb_build_object(%L,%L,%L,%L,%L,%L::jsonb,%L,%L::jsonb),%L)','en_name','G','hu_name','G','ingredients','[]','steps','[]','recipe.create'),
    format('select count(*)::text from ordering.recipes'));
  perform pg_temp.attack('5.ghost','link_recipe', format('select ordering.link_recipe(%L,%L)',mk,'x'),
    format('select coalesce(recipe_ref,%L) from ordering.catalog_items where id=%L','none',mk));

  raise notice 'attack matrix executed';
end $body$;

-- ---- verdicts (item 6) ----------------------------------------------------------------------
\echo === attack outcomes by type ===
select outcome, count(*) from _res group by outcome order by outcome;
\echo === any BREACH / wrong-error (must be empty) ===
select * from _res where outcome in ('BREACH','BREACH_RAISED_BUT_CHANGED','OTHER_ERROR') order by section, case_name;
\echo === silent no-op cases (flagged: no error AND no change) ===
select section, case_name, detail from _res where outcome = 'no_error_no_change' order by section, case_name;

do $verdict$
declare n_breach int; n_other int; n_denied int; n_silent int;
begin
  select count(*) into n_breach from _res where outcome in ('BREACH','BREACH_RAISED_BUT_CHANGED');
  select count(*) into n_other  from _res where outcome = 'OTHER_ERROR';
  select count(*) into n_denied from _res where outcome = 'denied';
  select count(*) into n_silent from _res where outcome = 'no_error_no_change';
  raise notice 'attacks: denied=%, silent_no_change=%, BREACH=%, OTHER_ERROR=%', n_denied, n_silent, n_breach, n_other;
  assert n_breach = 0, 'CROSS-STORE BREACH: an attack changed another store''s data';
  assert n_other  = 0, 'an attack was refused by a NON-authorization error (see OTHER_ERROR rows)';
end $verdict$;

-- ---- RLS sanity: a store user cannot read/write another store's rows via direct DML --------
-- resolve SMA's uid as postgres (RLS-free) BEFORE dropping to the authenticated role,
-- otherwise profiles RLS hides the row and the jwt sub would be set to NULL.
select set_config('request.jwt.claim.sub', (select user_id::text from ordering.profiles where full_name='SMA'), true);
set local role authenticated;
do $rls$ declare n int; begin
  assert exists (select 1 from ordering.location_stock where location_id = ordering.my_location()), 'RLS own stock visible';
  assert not exists (select 1 from ordering.location_stock ls join ordering.locations l on l.id=ls.location_id where l.code='CB'), 'RLS store B stock leaked';
  update ordering.location_stock set qty = qty + 1 where location_id in (select id from ordering.locations where code='CB');
  get diagnostics n = row_count; assert n = 0, 'RLS store B direct update must touch 0 rows';
  raise notice 'RLS cross-store sanity: ok';
end $rls$;
reset role;

rollback;
