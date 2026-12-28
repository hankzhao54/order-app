-- ============================================================
-- Integration tests for migration 017 (kitchen produce hardening).
-- Run AFTER migrations 001..017 on an ISOLATED database restored from a
-- production backup, as `supabase_admin`. Everything rolls back at the end.
-- Every check RAISES on failure.
-- ============================================================
begin;

do $body$
declare
  u_ks  uuid := gen_random_uuid();   -- kitchen_staff bound to the central kitchen
  u_mgr uuid := gen_random_uuid();   -- kitchen_manager (may undo)
  loc_central uuid; loc_store uuid;
  cat_make uuid;
  v_order uuid; v_la uuid; v_lb uuid; v_lx uuid; v_ly uuid;
  tk jsonb; v_cnt int; v_qty numeric; v_sum numeric; v_code text; v_today date;
  v_surplus_batch uuid; v_bad boolean;
begin
  v_today := (now() at time zone 'Europe/Budapest')::date;

  -- ---------- fixtures (auth.uid() null -> guards are no-ops) ----------
  select id into loc_central from ordering.locations where is_central and is_active order by created_at limit 1;
  if loc_central is null then
    insert into ordering.locations (code, name_en, is_central) values ('KPC2','Central 017', true) returning id into loc_central;
  end if;
  insert into ordering.locations (code, name_en, is_central) values ('KPS2','Store 017', false) returning id into loc_store;

  insert into auth.users (id, email) values (u_ks,'t17-ks@x'),(u_mgr,'t17-mgr@x');
  insert into ordering.profiles (user_id, role, location_id) values
    (u_ks,'kitchen_staff', loc_central), (u_mgr,'kitchen_manager', null);

  insert into ordering.catalog_items (name_en, default_fulfillment, order_unit, shelf_life_days, kind, last_price, vat_rate)
    values ('KP17 Broth','make','L',3,'product', 500, 27) returning id into cat_make;

  insert into ordering.orders (location_id, order_type, status) values (loc_store,'urgent','submitted') returning id into v_order;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make, 'KP17 Broth','L', 12, 'make','pending') returning id into v_la;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make, 'KP17 Broth','L', 8, 'make','pending') returning id into v_lb;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make, 'KP17 Broth','L', 12, 'make','pending') returning id into v_lx;
  insert into ordering.order_items (order_id, catalog_item_id, item_name_snapshot, unit_snapshot, quantity, fulfillment_type, dispatch_status)
    values (v_order, cat_make, 'KP17 Broth','L', 12, 'make','pending') returning id into v_ly;

  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);

  -- =========================================================================================
  -- 1. batch_code uniqueness is scoped to (produced_on, batch_code): a same-day same-number
  --    ticket from LAST YEAR must not block this year's printing (item 1).
  -- =========================================================================================
  -- drop the old global unique, composite present
  if exists (select 1 from pg_constraint where conname='kitchen_tickets_batch_code_key') then
    raise exception '1 FAIL: old global unique(batch_code) still present';
  end if;
  if not exists (select 1 from pg_constraint where conname='kitchen_tickets_day_code_key') then
    raise exception '1 FAIL: composite unique(produced_on,batch_code) missing';
  end if;
  -- preset a LAST-YEAR ticket whose code equals what today's first ticket would use
  insert into ordering.kitchen_tickets
    (client_token, batch_code, location_id, catalog_item_id, item_name_snapshot, unit_snapshot, qty,
     produced_on)
  values
    ('tok-lastyear', 'CK-'||to_char(v_today,'MMDD')||'-01', loc_central, cat_make, 'KP17 Broth','L', 5,
     (v_today - interval '1 year')::date);
  -- this year's ad-hoc produce must still succeed (no unique violation)
  tk := ordering.kitchen_produce_ticket('tok-thisyear', cat_make, 5, '[]'::jsonb);
  if (tk->>'produced_on')::date <> v_today then raise exception '1 FAIL: produced_on wrong'; end if;
  -- duplicate (produced_on, batch_code) must be rejected
  v_bad := false;
  begin
    insert into ordering.kitchen_tickets (client_token, batch_code, location_id, catalog_item_id,
       item_name_snapshot, unit_snapshot, qty, produced_on)
    values ('tok-dup', tk->>'batch_code', loc_central, cat_make, 'KP17 Broth','L', 1, v_today);
  exception when unique_violation then v_bad := true; end;
  if not v_bad then raise exception '1 FAIL: duplicate (produced_on,batch_code) accepted'; end if;
  raise notice '1 PASS: batch_code year-safe (composite unique)';

  -- =========================================================================================
  -- 2. Over-production (Option A): plan 12, make 15 -> line booked 12, surplus 3 as an extra
  --    central batch on the SAME ticket; ticket.qty = 15 = sum of batches (item 2 / req 1).
  -- =========================================================================================
  tk := ordering.kitchen_produce_ticket('tok-over', cat_make, 15,
        jsonb_build_array(jsonb_build_object('id', v_la, 'fulfilled', 15)));
  if (select dispatch_status from ordering.order_items where id=v_la) <> 'ready' then raise exception '2 FAIL: line not ready'; end if;
  select qty into v_qty from ordering.stock_batches where source_order_item_id=v_la;
  if v_qty <> 12 then raise exception '2 FAIL: line batch % (expected 12)', v_qty; end if;
  select count(*), coalesce(sum(qty),0) into v_cnt, v_qty from ordering.stock_batches
    where catalog_item_id=cat_make and location_id=loc_central and source_order_item_id is null and note like '%over-plan%';
  if v_cnt <> 1 or v_qty <> 3 then raise exception '2 FAIL: surplus batch cnt=% qty=% (expected 1 / 3)', v_cnt, v_qty; end if;
  if (tk->>'qty')::numeric <> 15 then raise exception '2 FAIL: ticket qty % (expected 15)', tk->>'qty'; end if;
  -- ticket.qty must equal the sum of all its batches
  select coalesce(sum(qty),0) into v_sum from ordering.stock_batches
    where (source_order_item_id = any(array[v_la]) or id=(tk->>'stock_batch_id')::uuid);
  if v_sum <> 15 then raise exception '2 FAIL: batch sum % (expected 15)', v_sum; end if;
  select qty into v_qty from ordering.location_stock where location_id=loc_central and catalog_item_id=cat_make;
  if v_qty <> 20 then raise exception '2 FAIL: central stock % (5 adhoc + 15 = expected 20)', v_qty; end if;  -- 5 from test 1 adhoc
  raise notice '2 PASS: over-production booked surplus; ticket qty = sum of batches';

  -- undo the over-ticket (manager) -> both the line batch and the surplus batch reverse
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  perform ordering.kitchen_reset_item(v_la);
  if (select dispatch_status from ordering.order_items where id=v_la) <> 'pending' then raise exception '2 FAIL: line not reset'; end if;
  select count(*) into v_cnt from ordering.stock_batches
    where catalog_item_id=cat_make and location_id=loc_central and (source_order_item_id=v_la or note like '%over-plan%');
  if v_cnt <> 0 then raise exception '2 FAIL: % batches left after undo', v_cnt; end if;
  select qty into v_qty from ordering.location_stock where location_id=loc_central and catalog_item_id=cat_make;
  if v_qty <> 5 then raise exception '2 FAIL: central stock % after undo (expected 5 adhoc)', v_qty; end if;
  if exists (select 1 from ordering.kitchen_tickets where client_token='tok-over') then raise exception '2 FAIL: ticket not deleted'; end if;
  raise notice '2b PASS: undo reverses line batch + surplus batch';

  -- =========================================================================================
  -- 3. Under-production: plan 12, make 8 -> short, booked 8, no surplus, ticket.qty 8.
  -- =========================================================================================
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  tk := ordering.kitchen_produce_ticket('tok-under', cat_make, 8,
        jsonb_build_array(jsonb_build_object('id', v_la, 'fulfilled', 8)));
  if (select dispatch_status from ordering.order_items where id=v_la) <> 'short' then raise exception '3 FAIL: line not short'; end if;
  if (tk->>'qty')::numeric <> 8 then raise exception '3 FAIL: ticket qty % (expected 8)', tk->>'qty'; end if;
  if (tk->>'stock_batch_id') is not null then raise exception '3 FAIL: unexpected surplus batch'; end if;
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  perform ordering.kitchen_reset_item(v_la);  -- clean up
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  raise notice '3 PASS: under-production -> short, no surplus';

  -- =========================================================================================
  -- 4. Multi-line over-production + WHOLE-TICKET undo from a single line (req 3 / req 5).
  --    plan 12 + 8 = 20, make 25 -> both lines full, surplus 5; reset ONE line -> whole run undone.
  -- =========================================================================================
  tk := ordering.kitchen_produce_ticket('tok-multi', cat_make, 25,
        jsonb_build_array(jsonb_build_object('id', v_la, 'fulfilled', 15),
                          jsonb_build_object('id', v_lb, 'fulfilled', 10)));
  if (tk->>'qty')::numeric <> 25 then raise exception '4 FAIL: ticket qty % (expected 25)', tk->>'qty'; end if;
  select coalesce(sum(qty),0) into v_qty from ordering.stock_batches
    where catalog_item_id=cat_make and location_id=loc_central
      and (source_order_item_id in (v_la,v_lb) or id=(tk->>'stock_batch_id')::uuid);
  if v_qty <> 25 then raise exception '4 FAIL: batch sum % (expected 25)', v_qty; end if;
  -- manager resets only v_la -> the entire ticket (v_la AND v_lb AND surplus) must reverse
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  perform ordering.kitchen_reset_item(v_la);
  if (select dispatch_status from ordering.order_items where id=v_la) <> 'pending' then raise exception '4 FAIL: v_la not reset'; end if;
  if (select dispatch_status from ordering.order_items where id=v_lb) <> 'pending' then raise exception '4 FAIL: sibling v_lb not reset'; end if;
  select count(*) into v_cnt from ordering.stock_batches
    where catalog_item_id=cat_make and location_id=loc_central
      and (source_order_item_id in (v_la,v_lb) or note like '%over-plan%');
  if v_cnt <> 0 then raise exception '4 FAIL: % batches left after whole-ticket undo', v_cnt; end if;
  if exists (select 1 from ordering.kitchen_tickets where client_token='tok-multi') then raise exception '4 FAIL: ticket not deleted'; end if;
  raise notice '4 PASS: multi-line over-production; single-line reset undoes the whole run';

  -- =========================================================================================
  -- 5. Idempotency now compares the order-line SET too (item 3): same token + product + qty but
  --    a different line -> rejected, and the other line is untouched.
  -- =========================================================================================
  perform set_config('request.jwt.claims', json_build_object('sub', u_ks, 'role','authenticated')::text, true);
  perform ordering.kitchen_produce_ticket('tok-lines', cat_make, 12,
        jsonb_build_array(jsonb_build_object('id', v_lx, 'fulfilled', 12)));
  v_bad := false;
  begin
    perform ordering.kitchen_produce_ticket('tok-lines', cat_make, 12,
        jsonb_build_array(jsonb_build_object('id', v_ly, 'fulfilled', 12)));
  exception when others then
    if sqlerrm like '%different ticket%' then v_bad := true; else raise; end if;
  end;
  if not v_bad then raise exception '5 FAIL: same token + different line accepted'; end if;
  if (select dispatch_status from ordering.order_items where id=v_ly) <> 'pending' then raise exception '5 FAIL: other line was touched'; end if;
  raise notice '5 PASS: idempotency compares the line set';

  -- =========================================================================================
  -- 6. NaN / Infinity / absurdly large rejected at produce, receiving and stocktake (item 4).
  -- =========================================================================================
  for v_code in select unnest(array['NaN','Infinity','1e12']) loop
    v_bad := false;
    begin perform ordering.kitchen_produce_ticket('tok-bad-'||v_code, cat_make, v_code::numeric, '[]'::jsonb);
    exception when others then v_bad := true; end;
    if not v_bad then raise exception '6 FAIL: produce accepted %', v_code; end if;
  end loop;
  -- receiving
  v_bad := false;
  begin perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_central,
    'lines', jsonb_build_array(jsonb_build_object('item_id', cat_make, 'qty', 'NaN'))));
  exception when others then v_bad := true; end;
  if not v_bad then raise exception '6 FAIL: receiving accepted NaN qty'; end if;
  -- stocktake: NaN rejected, but null still allowed (clears)
  declare v_st uuid; begin
    v_st := ordering.stocktake_start(loc_central, 'test017');
    v_bad := false;
    begin perform ordering.stocktake_count(v_st, cat_make, 'Infinity'::numeric);
    exception when others then v_bad := true; end;
    if not v_bad then raise exception '6 FAIL: stocktake accepted Infinity'; end if;
    perform ordering.stocktake_count(v_st, cat_make, null);  -- must NOT raise
  end;
  raise notice '6 PASS: NaN/Infinity/huge rejected at produce + receiving + stocktake';

  -- =========================================================================================
  -- 7. Undo must refuse when the produced stock was already used (req 4 / req 5): no negative,
  --    no silent under-deduction.
  -- =========================================================================================
  -- v_ly is still pending (test 5 left it untouched): plan 12, make 15 -> line batch 12 + surplus 3
  tk := ordering.kitchen_produce_ticket('tok-consume', cat_make, 15,
        jsonb_build_array(jsonb_build_object('id', v_ly, 'fulfilled', 15)));
  -- simulate dispatch consuming 5 L from the line batch: now batch sum (7 + 3) < ticket.qty 15
  update ordering.stock_batches set qty = qty - 5 where source_order_item_id = v_ly;
  perform set_config('request.jwt.claims', json_build_object('sub', u_mgr, 'role','authenticated')::text, true);
  v_bad := false;
  begin perform ordering.kitchen_reset_ticket((tk->>'id')::uuid);
  exception when others then if sqlerrm like '%already used%' then v_bad := true; else raise; end if; end;
  if not v_bad then raise exception '7 FAIL: undo did not refuse after consumption'; end if;
  if not exists (select 1 from ordering.kitchen_tickets where id=(tk->>'id')::uuid) then raise exception '7 FAIL: ticket vanished on refused undo'; end if;
  raise notice '7 PASS: undo refuses after the produced stock was used';

  -- =========================================================================================
  -- 8. Grants (item 10): anon has NO execute on the kitchen_* RPCs; authenticated still does.
  -- =========================================================================================
  if has_function_privilege('anon','ordering.kitchen_produce_ticket(text,uuid,numeric,jsonb)','EXECUTE')
     then raise exception '8 FAIL: anon may execute kitchen_produce_ticket'; end if;
  if has_function_privilege('anon','ordering.kitchen_reset_ticket(uuid)','EXECUTE')
     then raise exception '8 FAIL: anon may execute kitchen_reset_ticket'; end if;
  if has_function_privilege('anon','ordering.kitchen_catalog()','EXECUTE')
     then raise exception '8 FAIL: anon may execute kitchen_catalog'; end if;
  if has_function_privilege('anon','ordering._assert_sane_qty(numeric,text)','EXECUTE')
     then raise exception '8 FAIL: anon may execute _assert_sane_qty'; end if;
  if not has_function_privilege('authenticated','ordering.kitchen_produce_ticket(text,uuid,numeric,jsonb)','EXECUTE')
     then raise exception '8 FAIL: authenticated lost kitchen_produce_ticket'; end if;
  if not has_function_privilege('authenticated','ordering.kitchen_reset_ticket(uuid)','EXECUTE')
     then raise exception '8 FAIL: authenticated cannot execute kitchen_reset_ticket'; end if;
  raise notice '8 PASS: anon/public execute revoked; authenticated kept';

  perform set_config('role', 'supabase_admin', true);
  raise notice 'ALL 017 TESTS PASSED (rolled back)';
end $body$;

rollback;
