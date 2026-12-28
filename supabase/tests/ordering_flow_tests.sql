-- Legitimate end-to-end regression for migration 014 (items 1-4 of the review ask).
-- Exercises the full ordering, procurement, inventory and other trigger-table flows with the
-- roles the frontend actually uses, and emits a deterministic fingerprint of the resulting order
-- statuses / stock / batches / moves. Run this on a PRE-014 DB and a POST-014 DB and diff the
-- fingerprint: identical output proves 014 does not change any legitimate flow. begin; ... rollback;
-- so nothing persists. All assertions are hard (a 014 regression makes a legit step raise -> abort).
begin;
set local client_min_messages = warning;   -- keep output = fingerprint only
create temp table _fp(k text primary key, v text) on commit drop;
create function pg_temp.fp(k text, v text) returns void language sql as
  $$ insert into _fp values($1,$2) on conflict (k) do update set v = excluded.v $$;
create function pg_temp.as_user(u uuid) returns void language sql as
  $$ select set_config('request.jwt.claim.sub', u::text, true) $$;

do $f$
declare
  u_ro uuid := gen_random_uuid();   -- restaurant_orderer @ store A
  u_sa uuid := gen_random_uuid();   -- store_manager @ store A
  u_sb uuid := gen_random_uuid();   -- store_manager @ store B
  u_km uuid := gen_random_uuid();   -- kitchen_manager (no location)
  u_dr uuid := gen_random_uuid();   -- driver (no location)
  u_ad uuid := gen_random_uuid();   -- admin (no location)
  u_new uuid := gen_random_uuid();  -- a user whose profile is created the service_role way
  cen uuid; loc_a uuid; loc_b uuid;
  mk uuid; pu uuid;                 -- catalog items: a 'make' and a 'purchase'
  ord uuid; li uuid; li2 uuid; task uuid; gr uuid; st uuid; rid uuid; rec jsonb; rv bigint; v numeric; n int;
  line record;
begin
  insert into auth.users (id,email) values (u_ro,'f-ro@x'),(u_sa,'f-sa@x'),(u_sb,'f-sb@x'),
    (u_km,'f-km@x'),(u_dr,'f-dr@x'),(u_ad,'f-ad@x'),(u_new,'f-new@x');
  select id into cen from ordering.locations where is_central and is_active order by created_at limit 1;
  if cen is null then insert into ordering.locations(code,name_en,is_central) values('FCEN','F Central',true) returning id into cen; end if;
  insert into ordering.locations(code,name_en,is_central) values('FA','F Store A',false) returning id into loc_a;
  insert into ordering.locations(code,name_en,is_central) values('FB','F Store B',false) returning id into loc_b;
  insert into ordering.profiles(user_id,role,location_id,full_name) values
    (u_ro,'restaurant_orderer',loc_a,'RO'),(u_sa,'store_manager',loc_a,'SA'),
    (u_sb,'store_manager',loc_b,'SB'),(u_km,'kitchen_manager',null,'KM'),
    (u_dr,'driver',null,'DR'),(u_ad,'admin',null,'AD');
  insert into ordering.catalog_items(name_en,kind,stock_unit,order_unit,default_fulfillment,shelf_life_days)
    values('F Make','product','pcs','pcs','make',14) returning id into mk;
  insert into ordering.catalog_items(name_en,kind,stock_unit,order_unit,default_fulfillment)
    values('F Buy','ingredient','kg','kg','purchase') returning id into pu;

  -- =====================================================================================
  -- ITEM 1a: ordering flow, submitted by restaurant_orderer, km-dispatch + store-receive
  -- =====================================================================================
  perform pg_temp.as_user(u_ro);
  ord := (ordering.submit_order(loc_a,'weekly',
            jsonb_build_array(jsonb_build_object('id',mk,'qty',10), jsonb_build_object('id',pu,'qty',5)),
            '[]'::jsonb, null, date '2027-01-04')->>'orderId')::uuid;
  perform pg_temp.fp('1a.lines_after_submit',
    (select count(*)::text from ordering.order_items where order_id=ord));

  select id into li from ordering.order_items where order_id=ord and catalog_item_id=mk;
  select id into li2 from ordering.order_items where order_id=ord and catalog_item_id=pu;
  perform pg_temp.as_user(u_km);
  perform ordering.update_order_line(li, 8);                 -- edit make qty 10 -> 8
  perform ordering.delete_order_line(li2);                   -- drop the purchase line
  perform pg_temp.fp('1a.lines_after_edit', (select count(*)::text from ordering.order_items where order_id=ord));
  perform pg_temp.fp('1a.make_qty', (select quantity::text from ordering.order_items where id=li));

  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id',li,'fulfilled',8)));
  perform pg_temp.fp('1a.central_after_produce', coalesce((select sum(qty)::text from ordering.stock_batches where location_id=cen and catalog_item_id=mk),'0'));
  perform ordering.kitchen_reset_item(li);                   -- undo production
  perform pg_temp.fp('1a.central_after_reset', coalesce((select sum(qty)::text from ordering.stock_batches where location_id=cen and catalog_item_id=mk),'0'));
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id',li,'fulfilled',8)));  -- redo

  perform ordering.set_orders_packed(array[ord], true);
  perform pg_temp.fp('1a.packed', (select (packed_at is not null)::text from ordering.orders where id=ord));
  perform ordering.dispatch_items(array[li]);                -- km dispatch: consume central
  perform pg_temp.fp('1a.central_after_dispatch', coalesce((select sum(qty)::text from ordering.stock_batches where location_id=cen and catalog_item_id=mk),'0'));
  perform pg_temp.fp('1a.line_after_dispatch', (select dispatch_status::text from ordering.order_items where id=li));

  perform pg_temp.as_user(u_ro);                             -- store A receives its own delivery
  perform ordering.receive_items(array[li]);
  perform pg_temp.fp('1a.storeA_make_stock', coalesce((select qty::text from ordering.location_stock where location_id=loc_a and catalog_item_id=mk),'0'));
  perform pg_temp.fp('1a.line_after_receive', (select dispatch_status::text from ordering.order_items where id=li));

  perform pg_temp.as_user(u_km);
  perform ordering.set_orders_status(array[ord],'complete');
  perform ordering.set_orders_status(array[ord],'archive');
  perform pg_temp.fp('1a.order_status', (select status::text from ordering.orders where id=ord));
  perform pg_temp.fp('1a.moves', (select count(*)::text from ordering.stock_moves where catalog_item_id=mk and created_by in (u_ro,u_km)));

  -- =====================================================================================
  -- ITEM 1b: ordering flow, submitted by store_manager, kitchen_use_stock + driver deliver
  -- =====================================================================================
  perform pg_temp.as_user(u_km);
  perform ordering.add_batch(cen, mk, 20, current_date, null, 'seed central for use-stock');  -- km central stock
  perform pg_temp.as_user(u_sb);
  ord := (ordering.submit_order(loc_b,'weekly',jsonb_build_array(jsonb_build_object('id',mk,'qty',6)),
            '[]'::jsonb, null, date '2027-01-11')->>'orderId')::uuid;
  select id into li from ordering.order_items where order_id=ord and catalog_item_id=mk;
  perform pg_temp.as_user(u_km);
  perform ordering.kitchen_use_stock(li);                    -- reserve 6 at central
  perform pg_temp.fp('1b.reserved', coalesce((select sum(qty)::text from ordering.stock_reservations where location_id=cen and catalog_item_id=mk),'0'));
  perform ordering.set_orders_packed(array[ord], true);
  perform pg_temp.as_user(u_dr);                             -- driver delivers (dispatch+book in one step)
  perform ordering.deliver_items(array[li], 'Driver Dan');
  perform pg_temp.fp('1b.central_make_stock', coalesce((select qty::text from ordering.location_stock where location_id=cen and catalog_item_id=mk),'0'));
  perform pg_temp.fp('1b.storeB_make_stock', coalesce((select qty::text from ordering.location_stock where location_id=loc_b and catalog_item_id=mk),'0'));
  perform pg_temp.fp('1b.line_status', (select dispatch_status::text from ordering.order_items where id=li));
  perform pg_temp.fp('1b.delivered', (select (delivered_at is not null)::text from ordering.orders where id=ord));

  -- ITEM 1c: store user cancels its own still-open order (legit) + km mark_item_unavailable path
  perform pg_temp.as_user(u_sb);
  ord := (ordering.submit_order(loc_b,'weekly',jsonb_build_array(jsonb_build_object('id',pu,'qty',3)),
            '[]'::jsonb, null, date '2027-01-18')->>'orderId')::uuid;
  perform ordering.set_orders_status(array[ord],'cancel');   -- own, submitted, nothing handled
  perform pg_temp.fp('1c.cancelled', (select status::text from ordering.orders where id=ord));

  -- =====================================================================================
  -- ITEM 2: procurement flow
  -- =====================================================================================
  perform pg_temp.as_user(u_sa);                             -- store places a procurement order (buy list)
  ord := (ordering.submit_order(loc_a,'procurement',jsonb_build_array(jsonb_build_object('id',pu,'qty',4)),
            '[]'::jsonb, null, null)->>'orderId')::uuid;
  select id into task from ordering.procurement_tasks where source_order_item_id in
    (select id from ordering.order_items where order_id=ord);
  perform pg_temp.fp('2.task_created', (task is not null)::text);
  perform pg_temp.as_user(u_dr);                             -- driver marks it bought
  perform ordering.set_procurement_task_status(task,'bought', null);
  perform pg_temp.fp('2.task_status_bought', (select status::text from ordering.procurement_tasks where id=task));
  perform pg_temp.as_user(u_km);                             -- km reopens then marks unavailable
  perform ordering.set_procurement_task_status(task,'pending', null);
  perform ordering.set_procurement_task_status(task,'unavailable','out of season');
  perform pg_temp.fp('2.task_status_unavail', (select status::text from ordering.procurement_tasks where id=task));

  -- send_item_to_buyer / mark_item_bought / mark_item_unavailable on a kitchen order line
  perform pg_temp.as_user(u_sa);
  ord := (ordering.submit_order(loc_a,'weekly',jsonb_build_array(jsonb_build_object('id',pu,'qty',2),jsonb_build_object('id',mk,'qty',2)),
            '[]'::jsonb, null, date '2027-02-01')->>'orderId')::uuid;
  select id into li from ordering.order_items where order_id=ord and catalog_item_id=pu;
  select id into li2 from ordering.order_items where order_id=ord and catalog_item_id=mk;
  perform pg_temp.as_user(u_km);
  perform ordering.send_item_to_buyer(li, 'need to buy');    -- -> procuring + task
  perform pg_temp.fp('2.line_procuring', (select dispatch_status::text from ordering.order_items where id=li));
  select id into task from ordering.procurement_tasks where source_order_item_id=li;
  perform pg_temp.as_user(u_dr);
  perform ordering.mark_item_bought(li);                     -- resolves the task + line ready
  perform pg_temp.fp('2.line_bought_ready', (select dispatch_status::text from ordering.order_items where id=li));
  perform pg_temp.as_user(u_km);
  perform ordering.mark_item_unavailable(li2, 'none left');  -- the make line marked unavailable
  perform pg_temp.fp('2.line_unavail', (select dispatch_status::text from ordering.order_items where id=li2));
  -- delete_procurement_task by admin
  perform pg_temp.as_user(u_ad);
  perform ordering.delete_procurement_task(task);
  perform pg_temp.fp('2.task_deleted', (not exists(select 1 from ordering.procurement_tasks where id=task))::text);

  -- =====================================================================================
  -- ITEM 3: inventory other paths (edit_batch, void_goods_receipt, stocktake_cancel own;
  --          km cross-store stock change; receive_return)
  -- =====================================================================================
  perform pg_temp.as_user(u_sb);                             -- store B posts a receipt then voids (own, <48h)
  gr := ordering.post_goods_receipt(jsonb_build_object('location_id',loc_b,'lines',
        jsonb_build_array(jsonb_build_object('item_id',pu,'unit_name','kg','unit_factor',1,'qty',10,'unit_price_net',2))));
  perform pg_temp.fp('3.storeB_buy_after_gr', (select qty::text from ordering.location_stock where location_id=loc_b and catalog_item_id=pu));
  -- edit own batch
  select id into li from ordering.stock_batches where location_id=loc_b and catalog_item_id=pu limit 1;
  perform ordering.edit_batch(li, 7, 'correction');
  perform pg_temp.fp('3.storeB_buy_after_edit', (select qty::text from ordering.location_stock where location_id=loc_b and catalog_item_id=pu));
  perform ordering.void_goods_receipt(gr, 'wrong');
  perform pg_temp.fp('3.storeB_buy_after_void', (select qty::text from ordering.location_stock where location_id=loc_b and catalog_item_id=pu));
  -- own stocktake then cancel
  st := ordering.stocktake_start(loc_b, 'm');
  perform ordering.stocktake_count(st, pu, 1);
  perform ordering.stocktake_cancel(st);
  perform pg_temp.fp('3.stocktake_cancelled', (select status::text from ordering.stocktakes where id=st));

  -- km cross-store stock change (allowed) at store A
  perform pg_temp.as_user(u_km);
  perform ordering.add_batch(loc_a, pu, 5, current_date, null, 'km cross add');
  perform ordering.set_total_fifo(loc_a, pu, 3, 'km cross count');
  perform pg_temp.fp('3.km_cross_storeA_buy', (select qty::text from ordering.location_stock where location_id=loc_a and catalog_item_id=pu));

  -- receive_return: store A sends back to central, km receives at central
  perform pg_temp.as_user(u_sa);
  rid := ordering.send_back(loc_a, pu, 2, 'return');
  perform pg_temp.fp('3.storeA_buy_after_sendback', (select qty::text from ordering.location_stock where location_id=loc_a and catalog_item_id=pu));
  perform pg_temp.as_user(u_km);
  perform ordering.receive_return(rid);
  perform pg_temp.fp('3.return_received', (select status::text from ordering.stock_returns where id=rid));
  perform pg_temp.fp('3.central_buy_after_return', coalesce((select qty::text from ordering.location_stock where location_id=cen and catalog_item_id=pu),'0'));

  -- =====================================================================================
  -- ITEM 4: other trigger-carrying tables
  -- =====================================================================================
  -- location_favorites (store user, own loc)
  perform pg_temp.as_user(u_sa);
  insert into ordering.location_favorites(location_id, catalog_item_id) values(loc_a, mk);
  perform pg_temp.fp('4.loc_fav', (select count(*)::text from ordering.location_favorites where location_id=loc_a));
  -- order_templates + items (store user)
  insert into ordering.order_templates(location_id, name, order_type) values(loc_a,'F Tmpl','weekly') returning id into li;
  insert into ordering.order_template_items(template_id, catalog_item_id, item_name_snapshot, default_qty) values(li, mk, 'F Make', 3);
  perform pg_temp.fp('4.template_items', (select count(*)::text from ordering.order_template_items where template_id=li));
  -- recipes: save (km), restore a version, favorite (any user)
  perform pg_temp.as_user(u_km);
  rec := ordering.save_recipe(jsonb_build_object('en_name','F Recipe','hu_name','F Recept','ingredients','[]'::jsonb,'steps','[]'::jsonb), 'recipe.create');
  perform ordering.save_recipe(jsonb_build_object('id',rec->>'id','en_name','F Recipe v2','hu_name','F Recept','ingredients','[]'::jsonb,'steps','[]'::jsonb), 'recipe.edit');
  select id into rv from ordering.recipe_versions where recipe_id = rec->>'id' order by id desc limit 1;
  perform ordering.restore_recipe_version(rv);
  perform pg_temp.fp('4.recipe_name', (select en_name from ordering.recipes where id = rec->>'id'));
  perform pg_temp.as_user(u_ro);
  insert into ordering.recipe_favorites(user_id, recipe_id) values(u_ro, rec->>'id');
  perform pg_temp.fp('4.recipe_fav', (select count(*)::text from ordering.recipe_favorites where recipe_id = rec->>'id'));
  -- admin direct DML on catalog / locations / profiles
  perform pg_temp.as_user(u_ad);
  update ordering.catalog_items set name_en = 'F Make (edited)' where id = mk;
  update ordering.locations set name_en = 'F Store A (edited)' where id = loc_a;
  update ordering.profiles set full_name = 'SA edited' where user_id = u_sa;
  perform pg_temp.fp('4.admin_catalog_edit', (select name_en from ordering.catalog_items where id=mk));
  perform pg_temp.fp('4.admin_profile_edit', (select full_name from ordering.profiles where user_id=u_sa));
  -- admin-create-user the real way: service_role has NO end-user JWT (auth.uid() null) -> Layer A no-op
  perform set_config('request.jwt.claim.sub', '', true);
  insert into ordering.profiles(user_id, role, full_name) values(u_new, 'store_manager', 'Service Created');
  perform pg_temp.fp('4.service_role_profile_insert', (select full_name from ordering.profiles where user_id=u_new));

  raise notice 'ordering flow tests: all legitimate flows passed';
end $f$;

select k || ' = ' || v as fingerprint from _fp order by k;
rollback;
