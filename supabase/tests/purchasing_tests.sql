-- Integration tests for migration 011 (goods receipts + stocktakes). Rolled back at the end.
begin;

do $body$
declare
  u_store uuid := gen_random_uuid(); u_other uuid := gen_random_uuid(); u_boss uuid := gen_random_uuid();
  loc_a uuid; loc_b uuid; it uuid; it2 uuid; sup uuid; r uuid; st uuid; st2 uuid; v numeric; j jsonb; ok boolean;
begin
  insert into auth.users (id, email) values (u_store, 'p-store@x'), (u_other, 'p-other@x'), (u_boss, 'p-boss@x');
  insert into ordering.locations (code, name_en, is_central) values ('PA', 'Store A', false) returning id into loc_a;
  insert into ordering.locations (code, name_en, is_central) values ('PB', 'Store B', false) returning id into loc_b;
  insert into ordering.profiles (user_id, role, location_id, full_name) values
    (u_store, 'store_manager', loc_a, 'Anna'), (u_other, 'store_manager', loc_b, 'Bela'), (u_boss, 'admin', null, 'Boss');
  insert into ordering.catalog_items (name_en, kind, stock_unit, shelf_life_days) values ('P Flour', 'ingredient', 'g', 30) returning id into it;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values ('P Oil', 'ingredient', 'cl') returning id into it2;
  insert into ordering.suppliers (name) values ('P Supplier') returning id into sup;

  -- P1 store manager receives at own site: stock in base unit, price per base unit, pack remembered
  perform set_config('request.jwt.claim.sub', u_store::text, true);
  r := ordering.post_goods_receipt(jsonb_build_object('location_id', loc_a, 'supplier_id', sup, 'invoice_no', 'INV-1', 'lines', jsonb_build_array(
        jsonb_build_object('item_id', it, 'unit_name', '2,5kg zsák', 'unit_factor', 2500, 'qty', 2, 'unit_price_net', 1000, 'vat_rate', 27),
        jsonb_build_object('item_id', it2, 'unit_name', 'cl', 'unit_factor', 1, 'qty', 500, 'unit_price_net', 3, 'vat_rate', 27))));
  select qty into v from ordering.location_stock where location_id = loc_a and catalog_item_id = it;
  assert v = 5000, 'P1 stock should be 5000 g, got ' || v;
  select last_price into v from ordering.catalog_items where id = it;
  assert v = 0.4, 'P1 price per g should be 0.4, got ' || v;
  select total_net into v from ordering.goods_receipts where id = r;
  assert v = 3500, 'P1 total net should be 3500, got ' || v;
  assert (select supplier_name from ordering.goods_receipts where id = r) = 'P Supplier', 'P1 supplier name snapshot';
  assert exists (select 1 from ordering.item_units where catalog_item_id = it and name = '2,5kg zsák' and factor = 2500), 'P1 pack remembered';
  assert exists (select 1 from ordering.stock_moves where catalog_item_id = it and reason = 'purchase' and delta = 5000), 'P1 move logged';
  assert (select expires_on from ordering.stock_batches where location_id = loc_a and catalog_item_id = it) = current_date + 30, 'P1 expiry from shelf life';

  -- P2 cannot receive at another site
  begin
    perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_b, 'lines', jsonb_build_array(jsonb_build_object('item_id', it, 'qty', 1))));
    ok := false;
  exception when others then ok := true; end;
  assert ok, 'P2 other site must fail';

  -- P3 bad lines rejected
  begin
    perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_a, 'lines', jsonb_build_array(jsonb_build_object('item_id', it, 'qty', 0))));
    ok := false;
  exception when others then ok := true; end;
  assert ok, 'P3 zero qty must fail';
  begin
    perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_a, 'lines', '[]'::jsonb));
    ok := false;
  exception when others then ok := true; end;
  assert ok, 'P3 empty receipt must fail';

  -- P4 void takes the stock back out
  perform ordering.void_goods_receipt(r, 'wrong invoice');
  select qty into v from ordering.location_stock where location_id = loc_a and catalog_item_id = it;
  assert v = 0, 'P4 stock back to 0, got ' || v;
  assert (select voided_at is not null from ordering.goods_receipts where id = r), 'P4 marked voided';
  begin perform ordering.void_goods_receipt(r, 'again'); ok := false; exception when others then ok := true; end;
  assert ok, 'P4 double void must fail';

  -- P5 stocktake: start snapshots expected, one open per site, count, close applies
  r := ordering.post_goods_receipt(jsonb_build_object('location_id', loc_a, 'lines', jsonb_build_array(
        jsonb_build_object('item_id', it, 'unit_name', 'g', 'unit_factor', 1, 'qty', 1000, 'unit_price_net', 0.5),
        jsonb_build_object('item_id', it2, 'unit_name', 'cl', 'unit_factor', 1, 'qty', 200, 'unit_price_net', 3))));
  st := ordering.stocktake_start(loc_a, 'monthly');
  st2 := ordering.stocktake_start(loc_a);
  assert st = st2, 'P5 second start returns the open count';
  assert (select expected_qty from ordering.stocktake_lines where stocktake_id = st and catalog_item_id = it) = 1000, 'P5 expected snapshot';
  perform ordering.stocktake_count(st, it, 800);
  assert (select counted_by_name from ordering.stocktake_lines where stocktake_id = st and catalog_item_id = it) = 'Anna', 'P5 counter name';

  -- P6 other site cannot count here
  perform set_config('request.jwt.claim.sub', u_other::text, true);
  begin perform ordering.stocktake_count(st, it, 1); ok := false; exception when others then ok := true; end;
  assert ok, 'P6 other site must fail';

  -- P7 close without zeroing: counted item adjusted, uncounted left alone, values stored
  perform set_config('request.jwt.claim.sub', u_store::text, true);
  j := ordering.stocktake_close(st, false);
  assert (j->>'applied')::int = 1, 'P7 one line applied, got ' || j;
  assert (select qty from ordering.location_stock where location_id = loc_a and catalog_item_id = it) = 800, 'P7 flour now 800';
  assert (select qty from ordering.location_stock where location_id = loc_a and catalog_item_id = it2) = 200, 'P7 oil untouched';
  select value_counted into v from ordering.stocktakes where id = st;
  assert v = 800 * 0.5 + 200 * 3, 'P7 value counted, got ' || v;
  assert (select status from ordering.stocktakes where id = st) = 'closed', 'P7 closed';
  begin perform ordering.stocktake_count(st, it, 1); ok := false; exception when others then ok := true; end;
  assert ok, 'P7 closed count is read-only';

  -- P8 close with zeroing uncounted
  st := ordering.stocktake_start(loc_a);
  perform ordering.stocktake_count(st, it, 750);
  perform ordering.stocktake_close(st, true);
  assert (select qty from ordering.location_stock where location_id = loc_a and catalog_item_id = it2) = 0, 'P8 oil zeroed';
  assert (select counted_by_name from ordering.stocktake_lines where stocktake_id = st and catalog_item_id = it2) = '(not counted)', 'P8 marked';

  -- P9 cancel leaves stock alone and allows a new count
  st := ordering.stocktake_start(loc_a);
  perform ordering.stocktake_count(st, it, 1);
  perform ordering.stocktake_cancel(st);
  assert (select qty from ordering.location_stock where location_id = loc_a and catalog_item_id = it) = 750, 'P9 untouched after cancel';
  st2 := ordering.stocktake_start(loc_a);
  assert st2 <> st, 'P9 new count after cancel';

  -- P10 admin can work any site; RLS hides other sites' receipts
  perform set_config('request.jwt.claim.sub', u_boss::text, true);
  perform ordering.stocktake_count(st2, it, 700);
  perform ordering.post_goods_receipt(jsonb_build_object('location_id', loc_b, 'lines', jsonb_build_array(jsonb_build_object('item_id', it, 'unit_name', 'g', 'unit_factor', 1, 'qty', 10))));

  raise notice 'purchasing tests: all passed';
end $body$;

-- P10b RLS as the store user (A) cannot see site B's receipt
set local role authenticated;
select set_config('request.jwt.claim.sub', (select user_id::text from ordering.profiles where full_name = 'Anna'), true);
do $t$ begin
  assert not exists (select 1 from ordering.goods_receipts r where r.location_id <> ordering.my_location()), 'P10 RLS leak';
  assert exists (select 1 from ordering.goods_receipts r where r.location_id = ordering.my_location()), 'P10 own receipts visible';
  raise notice 'RLS ok';
end $t$;
reset role;

rollback;
