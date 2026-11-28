-- ============================================================
-- Integration tests for migration 010 (delivery notes, packed, deliver_items).
-- Run AFTER migrations 001..010. Everything is rolled back at the end.
-- ============================================================
begin;

do $body$
declare
  u_orderer uuid := gen_random_uuid();
  u_driver  uuid := gen_random_uuid();
  u_staff   uuid := gen_random_uuid();
  loc_store uuid; loc_central uuid; cat_make uuid; cat_buy uuid;
  v jsonb; v_order uuid; v_make uuid; v_buy uuid; v_no bigint; v_no2 bigint;
  v_qty numeric; v_status text; o record;
begin
  insert into auth.users (id, email) values (u_orderer, 'd-orderer@x'), (u_driver, 'd-driver@x'), (u_staff, 'd-staff@x');
  insert into ordering.locations (code, name_en, is_central, address) values ('DLS', 'Delivery Store', false, '1011 Budapest, Fő u. 1')
    returning id into loc_store;
  select id into loc_central from ordering.locations where is_central and is_active order by created_at limit 1;
  if loc_central is null then
    insert into ordering.locations (code, name_en, is_central) values ('DLC', 'Delivery Central', true) returning id into loc_central;
  end if;
  insert into ordering.profiles (user_id, role, location_id, full_name) values
    (u_orderer, 'restaurant_orderer', loc_store, 'Orderer'), (u_driver, 'driver', null, 'Dani'), (u_staff, 'kitchen_manager', null, 'Chef');
  insert into ordering.catalog_items (name_en, name_hu, default_fulfillment, order_unit, shelf_life_days, allergens, storage_info)
    values ('D Dumplings', 'D gombóc', 'make', 'bag', 5, '{gluten,egg}', '-18 °C') returning id into cat_make;
  insert into ordering.catalog_items (name_en, default_fulfillment, order_unit)
    values ('D Oil', 'purchase', 'can') returning id into cat_buy;
  -- enough central stock for the make line
  perform ordering.add_batch(loc_central, cat_make, 10, current_date, null, 'test');

  perform set_config('request.jwt.claims', json_build_object('sub', u_orderer, 'role', 'authenticated')::text, true);
  v := ordering.submit_order(loc_store, 'urgent',
        jsonb_build_array(jsonb_build_object('id', cat_make, 'qty', 4), jsonb_build_object('id', cat_buy, 'qty', 2)),
        '[]'::jsonb, null, null, null, null);
  v_order := (v->>'orderId')::uuid;
  select id into v_make from ordering.order_items where order_id = v_order and catalog_item_id = cat_make;
  select id into v_buy  from ordering.order_items where order_id = v_order and catalog_item_id = cat_buy;

  -- ---------- D1: orders are numbered ----------
  select no into v_no from ordering.orders where id = v_order;
  if v_no is null then raise exception 'D1 FAIL: new order has no number'; end if;
  raise notice 'D1 PASS: order numbered #%', v_no;

  -- ---------- D2: stores cannot pack or deliver ----------
  begin
    perform ordering.set_orders_packed(array[v_order], true);
    raise exception 'D2 FAIL: orderer packed an order';
  exception when others then if sqlerrm like 'D2 FAIL%' then raise; end if; end;
  begin
    perform ordering.deliver_items(array[v_make], null);
    raise exception 'D2 FAIL: orderer delivered';
  exception when others then if sqlerrm like 'D2 FAIL%' then raise; end if; end;
  raise notice 'D2 PASS: stores cannot pack or deliver';

  -- ---------- D3: packed stamp with name, and undo ----------
  perform set_config('request.jwt.claims', json_build_object('sub', u_driver, 'role', 'authenticated')::text, true);
  perform ordering.set_orders_packed(array[v_order], true);
  select * into o from ordering.orders where id = v_order;
  if o.packed_at is null or o.packed_by <> u_driver or o.packed_by_name <> 'Dani' then
    raise exception 'D3 FAIL: packed stamp wrong (% % %)', o.packed_at, o.packed_by, o.packed_by_name;
  end if;
  perform ordering.set_orders_packed(array[v_order], false);
  select * into o from ordering.orders where id = v_order;
  if o.packed_at is not null or o.packed_by_name is not null then raise exception 'D3 FAIL: undo packed'; end if;
  raise notice 'D3 PASS: packed / unpacked';

  -- ---------- D4: a pending line cannot be delivered; nothing changes ----------
  begin
    perform ordering.deliver_items(array[v_make], 'Anna');
    raise exception 'D4 FAIL: delivered a pending line';
  exception when others then if sqlerrm like 'D4 FAIL%' then raise; end if; end;
  select dispatch_status into v_status from ordering.order_items where id = v_make;
  if v_status <> 'pending' then raise exception 'D4 FAIL: status changed to %', v_status; end if;
  raise notice 'D4 PASS: pending lines are refused';

  -- ---------- D5: ready + bought lines delivered in one step ----------
  perform set_config('request.jwt.claims', json_build_object('sub', u_staff, 'role', 'authenticated')::text, true);
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', v_make, 'fulfilled', 3)));  -- short: 3 of 4
  perform ordering.mark_item_bought(v_buy);
  perform set_config('request.jwt.claims', json_build_object('sub', u_driver, 'role', 'authenticated')::text, true);
  v := ordering.deliver_items(array[v_make, v_buy], '  Anna  ');
  if (v->>'delivered')::int <> 2 then raise exception 'D5 FAIL: delivered %', v; end if;
  if exists (select 1 from ordering.order_items where id in (v_make, v_buy) and dispatch_status <> 'received') then
    raise exception 'D5 FAIL: lines not received';
  end if;
  select coalesce(sum(qty), 0) into v_qty from ordering.stock_batches where location_id = loc_store and catalog_item_id = cat_make;
  if v_qty <> 3 then raise exception 'D5 FAIL: store got % (want the short qty 3)', v_qty; end if;
  select coalesce(sum(qty), 0) into v_qty from ordering.stock_batches where location_id = loc_central and catalog_item_id = cat_make;
  -- production books the 3 into the central kitchen, delivery takes them out again
  if v_qty <> 10 then raise exception 'D5 FAIL: central has % (want 10)', v_qty; end if;
  select coalesce(sum(qty), 0) into v_qty from ordering.stock_batches where location_id = loc_store and catalog_item_id = cat_buy;
  if v_qty <> 2 then raise exception 'D5 FAIL: store got % oil (want 2)', v_qty; end if;
  select * into o from ordering.orders where id = v_order;
  if o.delivered_at is null or o.received_by <> 'Anna' then raise exception 'D5 FAIL: order stamp % %', o.delivered_at, o.received_by; end if;
  if not exists (select 1 from ordering.audit_log where action = 'delivery.delivered' and target like '%Delivery Store%') then
    raise exception 'D5 FAIL: no audit entry';
  end if;
  raise notice 'D5 PASS: dispatch + receive in one step, short qty booked, order stamped';

  -- ---------- D6: delivering again is refused; delivered orders cannot be (un)packed ----------
  begin
    perform ordering.deliver_items(array[v_make], null);
    raise exception 'D6 FAIL: delivered twice';
  exception when others then if sqlerrm like 'D6 FAIL%' then raise; end if; end;
  v := ordering.set_orders_packed(array[v_order], true);
  if (v->>'updated')::int <> 0 then raise exception 'D6 FAIL: packed a delivered order'; end if;
  raise notice 'D6 PASS: no double delivery';

  -- ---------- D7: lines already out for delivery (old flow) are received ----------
  perform set_config('request.jwt.claims', json_build_object('sub', u_orderer, 'role', 'authenticated')::text, true);
  v := ordering.submit_order(loc_store, 'urgent', jsonb_build_array(jsonb_build_object('id', cat_make, 'qty', 2)),
        '[]'::jsonb, null, null, null, null);
  select id into v_make from ordering.order_items where order_id = (v->>'orderId')::uuid;
  select no into v_no2 from ordering.orders where id = (v->>'orderId')::uuid;
  if v_no2 <= v_no then raise exception 'D7 FAIL: numbers not increasing (% then %)', v_no, v_no2; end if;
  perform set_config('request.jwt.claims', json_build_object('sub', u_staff, 'role', 'authenticated')::text, true);
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', v_make, 'fulfilled', 2)));
  perform ordering.dispatch_items(array[v_make]);
  v := ordering.deliver_items(array[v_make], null);
  select dispatch_status into v_status from ordering.order_items where id = v_make;
  if v_status <> 'received' then raise exception 'D7 FAIL: %', v_status; end if;
  select coalesce(sum(qty), 0) into v_qty from ordering.stock_batches where location_id = loc_store and catalog_item_id = cat_make;
  if v_qty <> 5 then raise exception 'D7 FAIL: store has % (want 5)', v_qty; end if;
  raise notice 'D7 PASS: old in-flight lines are received';

  -- ---------- D8: a part delivery leaves the rest open and un-packed ----------
  perform set_config('request.jwt.claims', json_build_object('sub', u_orderer, 'role', 'authenticated')::text, true);
  v := ordering.submit_order(loc_store, 'urgent',
        jsonb_build_array(jsonb_build_object('id', cat_make, 'qty', 1), jsonb_build_object('id', cat_buy, 'qty', 1)),
        '[]'::jsonb, null, null, null, null);
  v_order := (v->>'orderId')::uuid;
  select id into v_make from ordering.order_items where order_id = v_order and catalog_item_id = cat_make;
  perform set_config('request.jwt.claims', json_build_object('sub', u_staff, 'role', 'authenticated')::text, true);
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', v_make, 'fulfilled', 1)));
  perform ordering.set_orders_packed(array[v_order], true);
  perform ordering.deliver_items(array[v_make], null);
  select * into o from ordering.orders where id = v_order;
  if o.packed_at is not null then raise exception 'D8 FAIL: still packed with an open line'; end if;
  if o.delivered_at is null then raise exception 'D8 FAIL: no delivered stamp'; end if;
  raise notice 'D8 PASS: part delivery clears packed for the rest';

  raise notice 'ALL DELIVERY TESTS PASSED (rolled back)';
end $body$;

rollback;
