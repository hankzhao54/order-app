-- ============================================================
-- Integration tests for migration 016 (kitchen_staff print = production).
-- Run AFTER migrations 001..016 (and 013/014, which are live on the VPS) on an
-- ISOLATED database restored from a production backup, as `supabase_admin`.
-- Everything is rolled back at the end. Every check RAISES on failure.
-- ============================================================
begin;

do $body$
declare
  u_ks      uuid := gen_random_uuid();   -- kitchen_staff bound to the central kitchen
  u_ks_bad  uuid := gen_random_uuid();   -- kitchen_staff bound to a STORE (must be denied)
  u_mgr     uuid := gen_random_uuid();   -- kitchen_manager
  u_sm      uuid := gen_random_uuid();   -- store_manager (price still visible)
  u_fin     uuid := gen_random_uuid();   -- finance_audit (read-only)
  u_ord     uuid := gen_random_uuid();   -- restaurant_orderer
  loc_central uuid; loc_store uuid;
  cat_make uuid; cat_make2 uuid;
  v_order uuid; v_line uuid; v_line2 uuid;
  tk jsonb; v_code text; v_batch_moves int; v_ls numeric; v_cnt int; v_attempts int; n int;
begin
  -- ---------- fixtures (as supabase_admin; auth.uid() is null so guards are no-ops) ----------
  select id into loc_central from ordering.locations where is_central and is_active order by created_at limit 1;
  if loc_central is null then
    insert into ordering.locations (code, name_en, is_central) values ('KPC','Kitchen Print Central', true) returning id into loc_central;
  end if;
  insert into ordering.locations (code, name_en, is_central) values ('KPS','Kitchen Print Store', false) returning id into loc_store;

  insert into auth.users (id, email) values
    (u_ks,'t-ks@x'),(u_ks_bad,'t-ksbad@x'),(u_mgr,'t-mgr@x'),(u_sm,'t-sm@x'),(u_fin,'t-fin@x'),(u_ord,'t-ord@x');
  insert into ordering.profiles (user_id, role, location_id) values
    (u_ks,'kitchen_staff', loc_central),
    (u_ks_bad,'kitchen_staff', loc_store),
    (u_mgr,'kitchen_manager', null),
    (u_sm,'store_manager', loc_store),
    (u_fin,'finance_audit', null),
    (u_ord,'restaurant_orderer', loc_store);

  insert into ordering.catalog_items (name_en, default_fulfillment, order_unit, shelf_life_days, kind, last_price, vat_rate)
    values ('KP Tonkotsu','make','L',3,'product', 1234.5, 27) returning id into cat_make;
  insert into ordering.catalog_items (name_en, default_fulfillment, order_unit, shelf_life_days, kind, last_price, vat_rate)
    values ('KP Chili Oil','make','L',14,'product', 999, 27) returning id into cat_make2;

  -- a submitted store order with two make lines of the same two products
  insert into ordering.orders (location_id, order_type, status) values (loc_store,'urgent','submitted') returning id into v_order;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make, 'KP Tonkotsu','L', 12, 'make','pending') returning id into v_line;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make2,'KP Chili Oil','L', 4, 'make','pending') returning id into v_line2;

  -- =========================================================================================
  -- OWNER: every new function must be owned by supabase_admin (superuser on this VPS)
  -- =========================================================================================
  select count(*) into v_cnt from pg_proc p
    join pg_namespace ns on ns.oid = p.pronamespace
    join pg_roles r on r.oid = p.proowner
   where ns.nspname='ordering'
     and p.proname in ('kitchen_produce_ticket','kitchen_ticket_record_print','kitchen_catalog',
                       'kitchen_stock','kitchen_production_queue','kitchen_open_stocktake',
                       'kitchen_stocktake_lines','kitchen_reset_item','_kitchen_can_use')
     and r.rolname <> 'supabase_admin';
  if v_cnt <> 0 then raise exception 'OWNER FAIL: % new functions not owned by supabase_admin', v_cnt; end if;
  raise notice 'OWNER PASS: new functions owned by supabase_admin';

  -- =========================================================================================
  -- A. Permissions on the produce RPC
  -- =========================================================================================
  -- restaurant_orderer cannot produce
  perform set_config('request.jwt.claims', json_build_object('sub', u_ord, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_produce_ticket('tok-ord', cat_make, 1, '[]'::jsonb);
    raise exception 'A FAIL: orderer produced';
  exception when others then if sqlerrm like 'A FAIL%' then raise; end if; end;

  -- kitchen_staff bound to a STORE (not central) is denied by _assert_can_stock
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks_bad, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_produce_ticket('tok-bad', cat_make, 1, '[]'::jsonb);
    raise exception 'A FAIL: off-central kitchen_staff produced';
  exception when others then if sqlerrm like 'A FAIL%' then raise; end if; end;

  -- finance_audit (read-only) is denied (role check and/or zz_guard_readonly on the ticket insert)
  perform set_config('request.jwt.claims', json_build_object('sub', u_fin, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_produce_ticket('tok-fin', cat_make, 1, '[]'::jsonb);
    raise exception 'A FAIL: finance_audit produced';
  exception when others then if sqlerrm like 'A FAIL%' then raise; end if; end;
  raise notice 'A PASS: only central-kitchen staff may print-produce';

  -- =========================================================================================
  -- B. Idempotency: same client_token 10x (ad-hoc) books exactly once
  -- =========================================================================================
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  for n in 1..10 loop
    tk := ordering.kitchen_produce_ticket('tok-idem', cat_make2, 4, '[]'::jsonb);
  end loop;
  select count(*) into v_cnt from ordering.kitchen_tickets where client_token='tok-idem';
  if v_cnt <> 1 then raise exception 'B FAIL: % tickets for one token', v_cnt; end if;
  select count(*) into v_batch_moves from ordering.stock_moves
    where catalog_item_id=cat_make2 and reason='produced' and location_id=loc_central;
  if v_batch_moves <> 1 then raise exception 'B FAIL: % produced moves (expected 1)', v_batch_moves; end if;
  select qty into v_ls from ordering.location_stock where location_id=loc_central and catalog_item_id=cat_make2;
  if v_ls <> 4 then raise exception 'B FAIL: central stock % (expected 4)', v_ls; end if;
  v_code := tk->>'batch_code';
  if v_code !~ '^CK-[0-9]{4}-[0-9]{2}$' then raise exception 'B FAIL: bad batch code %', v_code; end if;
  raise notice 'B PASS: 10x same token = 1 ticket, 1 booking, code %', v_code;

  -- =========================================================================================
  -- C. Same token, DIFFERENT content -> reject
  -- =========================================================================================
  begin
    perform ordering.kitchen_produce_ticket('tok-idem', cat_make, 4, '[]'::jsonb);  -- different product
    raise exception 'C FAIL: reused token with different content accepted';
  exception when others then
    if sqlerrm like 'C FAIL%' then raise; end if;
    if sqlerrm not like '%different ticket%' then raise exception 'C FAIL: wrong error %', sqlerrm; end if;
  end;
  raise notice 'C PASS: same token + different content rejected';

  -- =========================================================================================
  -- D. Planned production funnels to order lines; the later path never re-books
  -- =========================================================================================
  -- kitchen_staff print-produces the Tonkotsu line (12 L)
  tk := ordering.kitchen_produce_ticket('tok-plan1', cat_make, 12,
        jsonb_build_array(jsonb_build_object('id', v_line, 'fulfilled', 12)));
  if (select dispatch_status from ordering.order_items where id=v_line) <> 'ready' then raise exception 'D FAIL: line not ready'; end if;
  select count(*) into v_cnt from ordering.stock_batches where source_order_item_id=v_line;
  if v_cnt <> 1 then raise exception 'D FAIL: % batches for the line', v_cnt; end if;
  select qty into v_ls from ordering.location_stock where location_id=loc_central and catalog_item_id=cat_make;
  if v_ls <> 12 then raise exception 'D FAIL: central tonkotsu %', v_ls; end if;

  -- the manager now tries kitchen_set_produced on the SAME line -> already handled, no second batch
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', v_line, 'fulfilled', 12)));
    raise exception 'D FAIL: manager re-produced a ready line';
  exception when others then if sqlerrm like 'D FAIL%' then raise; end if; end;
  select count(*) into v_cnt from ordering.stock_batches where source_order_item_id=v_line;
  if v_cnt <> 1 then raise exception 'D FAIL: double batch after manager retry (%).', v_cnt; end if;
  raise notice 'D PASS: planned produce + no double-book from the manager path';

  -- =========================================================================================
  -- E. Two people, two tokens, same task: second books nothing
  -- =========================================================================================
  -- manager produces the Chili Oil line first
  perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', v_line2, 'fulfilled', 4)));
  select count(*) into v_cnt from ordering.stock_batches where source_order_item_id=v_line2;
  if v_cnt <> 1 then raise exception 'E FAIL: setup'; end if;
  -- kitchen_staff print-produces the SAME line with a different token -> nothing to book
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_produce_ticket('tok-plan2', cat_make2, 4,
      jsonb_build_array(jsonb_build_object('id', v_line2, 'fulfilled', 4)));
    raise exception 'E FAIL: second path booked an already-done task';
  exception when others then
    if sqlerrm like 'E FAIL%' then raise; end if;
    if sqlerrm not like '%already completed%' then raise exception 'E FAIL: wrong error %', sqlerrm; end if;
  end;
  select count(*) into v_cnt from ordering.stock_batches where source_order_item_id=v_line2;
  if v_cnt <> 1 then raise exception 'E FAIL: double batch (%).', v_cnt; end if;
  select count(*) into v_cnt from ordering.kitchen_tickets where client_token='tok-plan2';
  if v_cnt <> 0 then raise exception 'E FAIL: ghost ticket for no-op produce'; end if;
  raise notice 'E PASS: two tokens one task = booked once';

  -- =========================================================================================
  -- F. Reprint many times: print_attempts grows, NOTHING is re-booked
  -- =========================================================================================
  -- baseline booking counts for the ad-hoc token-idem ticket
  tk := (select to_jsonb(t) from ordering.kitchen_tickets t where client_token='tok-idem');
  select count(*) into v_batch_moves from ordering.stock_moves where reason='produced';
  perform ordering.kitchen_ticket_record_print((tk->>'id')::uuid, 'failed');
  perform ordering.kitchen_ticket_record_print((tk->>'id')::uuid, 'printed');
  perform ordering.kitchen_ticket_record_print((tk->>'id')::uuid, 'printed');
  select print_attempts, print_status into v_attempts, v_code from ordering.kitchen_tickets where id=(tk->>'id')::uuid;
  if v_attempts <> 3 then raise exception 'F FAIL: attempts % (expected 3)', v_attempts; end if;
  if v_code <> 'printed' then raise exception 'F FAIL: status % (expected printed)', v_code; end if;
  select count(*) into v_cnt from ordering.stock_moves where reason='produced';
  if v_cnt <> v_batch_moves then raise exception 'F FAIL: reprint changed bookings (% -> %)', v_batch_moves, v_cnt; end if;
  raise notice 'F PASS: reprint x3 -> attempts=3, zero re-booking';

  -- =========================================================================================
  -- G. Undo (manager only) reverses the booking and clears the ticket; staff cannot undo
  -- =========================================================================================
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  begin
    perform ordering.kitchen_reset_item(v_line);
    raise exception 'G FAIL: kitchen_staff reset a line';
  exception when others then if sqlerrm like 'G FAIL%' then raise; end if; end;
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  perform ordering.kitchen_reset_item(v_line);  -- undo the tok-plan1 production
  if (select dispatch_status from ordering.order_items where id=v_line) <> 'pending' then raise exception 'G FAIL: line not reset'; end if;
  select count(*) into v_cnt from ordering.stock_batches where source_order_item_id=v_line;
  if v_cnt <> 0 then raise exception 'G FAIL: batch not removed on reset'; end if;
  select coalesce(qty,0) into v_ls from ordering.location_stock where location_id=loc_central and catalog_item_id=cat_make;
  if v_ls <> 0 then raise exception 'G FAIL: central tonkotsu % after reset (expected 0)', v_ls; end if;
  select count(*) into v_cnt from ordering.kitchen_tickets where client_token='tok-plan1';
  if v_cnt <> 0 then raise exception 'G FAIL: ticket not cleared on reset'; end if;
  raise notice 'G PASS: undo reverses booking + clears ticket; staff cannot undo';

  -- =========================================================================================
  -- H. Price lockout enforced by RLS for kitchen_staff; other roles unchanged
  --    (run as the real `authenticated` DB role so RLS is NOT bypassed)
  -- =========================================================================================
  perform set_config('role', 'authenticated', true);

  -- kitchen_staff: catalog, goods receipts, stocktakes, item_prices all return NOTHING
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  select count(*) into v_cnt from ordering.catalog_items;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read % catalog rows', v_cnt; end if;
  select count(*) into v_cnt from ordering.item_prices;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read item_prices'; end if;
  select count(*) into v_cnt from ordering.goods_receipts;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read goods_receipts'; end if;
  select count(*) into v_cnt from ordering.goods_receipt_lines;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read goods_receipt_lines'; end if;
  select count(*) into v_cnt from ordering.stocktakes;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read stocktakes'; end if;
  select count(*) into v_cnt from ordering.stocktake_lines;
  if v_cnt <> 0 then raise exception 'H FAIL: kitchen_staff read stocktake_lines'; end if;

  -- but the price-free RPC still gives it the products it needs (no price column exists on it)
  select count(*) into v_cnt from ordering.kitchen_catalog() where id = cat_make;
  if v_cnt <> 1 then raise exception 'H FAIL: kitchen_catalog() hid a product'; end if;

  -- store_manager still reads catalog WITH the cost column, exactly as before
  perform set_config('request.jwt.claims', json_build_object('sub', u_sm, 'role','authenticated')::text, true);
  select count(*) into v_cnt from ordering.catalog_items where id=cat_make and last_price is not null;
  if v_cnt <> 1 then raise exception 'H FAIL: store_manager lost catalog price access'; end if;
  raise notice 'H PASS: kitchen_staff price lockout; other roles unchanged';

  perform set_config('role', 'supabase_admin', true);
  raise notice 'ALL KITCHEN PRINT TESTS PASSED (rolled back)';
end $body$;

rollback;
