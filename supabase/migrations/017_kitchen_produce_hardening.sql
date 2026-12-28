-- 017: round-2 hardening for the kitchen_staff print-produce workspace (on top of 016, LIVE)
-- ================================================================================================
-- Additive, re-runnable. MUST be applied as supabase_admin (owner of the 016/011 SECURITY DEFINER
-- functions on this VPS, which is the only superuser; `postgres` is not). 016 is LIVE and is NOT
-- modified here — every change is a fresh constraint / CREATE OR REPLACE / grant.
--
-- Fixes (round-2 review items):
--   1. batch_code year collision: the daily counter resets to 01 each calendar date and the code
--      CK-MMDD-NN has no year, so next year's same-day first ticket hit the global UNIQUE(batch_code)
--      and broke printing. -> scope uniqueness to (produced_on, batch_code); produced_on carries the
--      year, so CK-1228-01 in 2026 and in 2027 no longer collide.
--   2. ticket qty must equal the ACTUAL stock-in, and over-production is booked (Option A, approved):
--      plan M, make N>M -> the M is booked to the order lines as before, the surplus (N-M) is booked
--      as ONE extra central batch under the SAME ticket (unlinked to any line, noted as over-plan);
--      ticket.qty is computed server-side = sum of all batches = N. Under-production stays (short).
--      Lines already completed by the manager are NO LONGER silently skipped -> a clear error so the
--      staff reloads and reconfirms. p_qty is strictly validated against what the lines absorb.
--   3. idempotency now also compares the set of order lines, not just product + qty.
--   4. NaN / +/-Infinity / absurdly large quantities are rejected here AND at the receiving and
--      stocktake entry points (Postgres: NaN > 0 is TRUE, so the old `qty <= 0` let NaN through).
--   5. undo: a whole-ticket reversal that also reverses the over-plan surplus batch, refuses when
--      the produced stock was already used (no negative / silent under-deduction), and a per-line
--      reset that delegates to it so a manager undoing one line of a run undoes the run cleanly.
--  10. the 016 kitchen_* RPCs still carried the implicit PUBLIC/anon EXECUTE -> revoked here.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. batch_code uniqueness scoped to the production day (year-safe)
-- ------------------------------------------------------------------------------------------------
alter table ordering.kitchen_tickets drop constraint if exists kitchen_tickets_batch_code_key;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'kitchen_tickets_day_code_key') then
    alter table ordering.kitchen_tickets
      add constraint kitchen_tickets_day_code_key unique (produced_on, batch_code);
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 2. sane-quantity guard. Rejects NULL, NaN, +/-Infinity, <= 0 and absurdly large values.
--    (NaN != NaN is TRUE only for NaN; NaN <= 0 is FALSE but NaN > 1e9 is TRUE; +Inf > 1e9 TRUE;
--     -Inf <= 0 TRUE — so the four tests below cover every pathological input.)
-- ------------------------------------------------------------------------------------------------
create or replace function ordering._assert_sane_qty(p numeric, p_what text default 'Quantity')
returns void language plpgsql immutable as $$
begin
  if p is null       then raise exception '% is required', p_what using errcode = '22023'; end if;
  if p != p          then raise exception '% is not a number', p_what using errcode = '22023'; end if; -- NaN
  if p <= 0          then raise exception '% must be greater than 0', p_what using errcode = '22023'; end if;
  if p > 1e9         then raise exception '% is unreasonably large', p_what using errcode = '22023'; end if;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 3. receiving + stocktake entry points: live 011 definitions + the sane-qty guard, nothing else
--    changed. CREATE OR REPLACE keeps their existing owner / grants.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.post_goods_receipt(p jsonb) returns uuid
language plpgsql security definer set search_path to 'ordering','public' as $$
declare
  v_loc uuid := (p->>'location_id')::uuid;
  v_day date := coalesce(nullif(p->>'received_on','')::date, current_date);
  v_id uuid; l jsonb; v_item uuid; v_qty numeric; v_fac numeric; v_price numeric; v_vat numeric;
  v_base numeric; v_bid uuid; v_life int; n int := 0; v_sup text;
begin
  if v_loc is null then raise exception 'Location missing'; end if;
  if not ordering._can_stock(v_loc) then raise exception 'You can only receive goods at your own location'; end if;
  if jsonb_array_length(coalesce(p->'lines','[]')) = 0 then raise exception 'Add at least one line'; end if;
  if v_day > current_date + 1 then raise exception 'Delivery date is in the future'; end if;

  select name into v_sup from ordering.suppliers where id = nullif(p->>'supplier_id','')::uuid;
  insert into ordering.goods_receipts (location_id, supplier_id, supplier_name, invoice_no, received_on, note, created_by_name)
  values (v_loc, nullif(p->>'supplier_id','')::uuid, coalesce(v_sup, nullif(trim(p->>'supplier_name'),'')),
          nullif(trim(p->>'invoice_no'),''), v_day, nullif(trim(p->>'note'),''), ordering._my_name())
  returning id into v_id;

  for l in select * from jsonb_array_elements(p->'lines') loop
    v_item := (l->>'item_id')::uuid;
    v_qty := (l->>'qty')::numeric;
    v_fac := coalesce(nullif(l->>'unit_factor','')::numeric, 1);
    v_price := coalesce(nullif(l->>'unit_price_net','')::numeric, 0);
    v_vat := coalesce(nullif(l->>'vat_rate','')::numeric, 27);
    perform ordering._assert_sane_qty(v_qty, 'Quantity');   -- 017: also rejects NaN / Infinity / huge
    perform ordering._assert_sane_qty(v_fac, 'Pack size');  -- 017: factor must be finite and > 0
    if v_price < 0 or v_price != v_price or v_price > 1e9 then raise exception 'Price is invalid'; end if;
    v_base := v_qty * v_fac;

    select shelf_life_days into v_life from ordering.catalog_items where id = v_item;
    if not found then raise exception 'Unknown item'; end if;
    insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
    values (v_loc, v_item, v_base, v_day, case when v_life is not null then v_day + v_life end, 'GR')
    returning id into v_bid;
    insert into ordering.stock_moves (catalog_item_id, delta, reason, note, created_by, location_id)
    values (v_item, v_base, 'purchase', coalesce(v_sup, p->>'supplier_name'), auth.uid(), v_loc);
    insert into ordering.location_stock (location_id, catalog_item_id, qty) values (v_loc, v_item, 0)
      on conflict (location_id, catalog_item_id) do nothing;
    perform ordering.sync_loc_qty(v_loc, v_item);

    insert into ordering.goods_receipt_lines (receipt_id, catalog_item_id, unit_name, unit_factor, qty, unit_price_net, vat_rate, batch_id)
    values (v_id, v_item, coalesce(nullif(l->>'unit_name',''), '?'), v_fac, v_qty, v_price, v_vat, v_bid);

    if v_price > 0 then
      update ordering.catalog_items set last_price = v_price / v_fac, last_price_at = now(), vat_rate = v_vat where id = v_item;
    end if;
    if coalesce(l->>'unit_name','') <> '' then
      insert into ordering.item_units (catalog_item_id, name, factor) values (v_item, l->>'unit_name', v_fac)
      on conflict (catalog_item_id, name) do nothing;
    end if;
    n := n + 1;
  end loop;

  update ordering.goods_receipts r set
    total_net = (select coalesce(sum(qty * unit_price_net),0) from ordering.goods_receipt_lines where receipt_id = v_id),
    total_gross = (select coalesce(sum(qty * unit_price_net * (1 + vat_rate/100)),0) from ordering.goods_receipt_lines where receipt_id = v_id)
  where r.id = v_id;

  perform ordering.log_audit('receipt.posted', coalesce(v_sup, p->>'supplier_name', '-'),
    jsonb_build_object('receipt', v_id, 'lines', n, 'invoice', p->>'invoice_no'));
  return v_id;
end $$;

create or replace function ordering.stocktake_count(p_id uuid, p_item uuid, p_qty numeric) returns void
language plpgsql security definer set search_path to 'ordering','public' as $$
declare s record;
begin
  select * into s from ordering.stocktakes where id = p_id;
  if not found or s.status <> 'open' then raise exception 'This count is already closed'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location'; end if;
  if p_qty is not null then                                   -- null still clears the count
    if p_qty != p_qty then raise exception 'Quantity is not a number' using errcode = '22023'; end if; -- NaN
    if p_qty < 0      then raise exception 'Quantity cannot be negative'; end if;                        -- also -Infinity
    if p_qty > 1e9    then raise exception 'Quantity is unreasonably large' using errcode = '22023'; end if; -- also +Infinity
  end if;
  insert into ordering.stocktake_lines (stocktake_id, catalog_item_id, expected_qty, counted_qty, counted_at, counted_by_name)
  values (p_id, p_item,
          coalesce((select qty from ordering.location_stock where location_id = s.location_id and catalog_item_id = p_item), 0),
          p_qty, case when p_qty is not null then now() end, case when p_qty is not null then ordering._my_name() end)
  on conflict (stocktake_id, catalog_item_id) do update
    set counted_qty = excluded.counted_qty, counted_at = excluded.counted_at, counted_by_name = excluded.counted_by_name;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 4. kitchen_produce_ticket: Option A (book the surplus), strict qty validation, line-set
--    idempotency, NaN guard, and a hard error (no silent skip) for already-handled lines.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.kitchen_produce_ticket(
  p_token text, p_item uuid, p_qty numeric, p_rows jsonb default '[]'::jsonb)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare
  v_role text := ordering.my_role()::text;
  v_central uuid; existing ordering.kitchen_tickets;
  r record; it record; v_fulfilled numeric; v_to ordering.item_dispatch_status;
  v_name text; v_unit text; v_life int; v_bday date; v_exp date;
  v_n int; v_code text; v_batch uuid; v_line_ids uuid[] := '{}'; v_id uuid;
  v_req_ids uuid[]; v_booked numeric := 0; v_surplus numeric; v_qty_final numeric;
begin
  if not coalesce(v_role in ('kitchen_staff','kitchen_manager','admin'), false) then
    raise exception 'Only central-kitchen staff can print-produce' using errcode = '42501';
  end if;
  if p_token is null or length(trim(p_token)) = 0 then raise exception 'client_token is required'; end if;
  if p_item is null then raise exception 'product is required'; end if;
  perform ordering._assert_sane_qty(p_qty, 'Quantity');   -- 017: NaN / Infinity / huge / <= 0

  -- the set of order lines this call claims to produce, sorted (for stable idempotency comparison)
  select coalesce(array_agg((x->>'id')::uuid order by (x->>'id')), '{}')
    into v_req_ids
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) x;

  select id into v_central from ordering.locations where is_central and is_active order by created_at limit 1;
  if v_central is null then raise exception 'No active central kitchen'; end if;
  perform ordering._assert_can_stock(v_central);

  -- idempotent fast path: same token -> return it, but reject a DIFFERENT payload (product, qty OR lines)
  select * into existing from ordering.kitchen_tickets where client_token = p_token;
  if found then
    if existing.catalog_item_id is distinct from p_item
       or existing.qty <> p_qty
       or existing.order_item_ids is distinct from v_req_ids then
      raise exception 'client_token already used for a different ticket' using errcode = '22023';
    end if;
    return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = existing.id);
  end if;

  select name_en, order_unit, shelf_life_days into v_name, v_unit, v_life
    from ordering.catalog_items where id = p_item;
  if v_name is null then raise exception 'unknown product'; end if;
  v_bday := (now() at time zone 'Europe/Budapest')::date;
  v_exp  := case when v_life is not null then v_bday + v_life end;

  begin  -- subtxn: a concurrent same-token insert rolls back ALL stock, not just the ticket row
    if jsonb_array_length(coalesce(p_rows, '[]'::jsonb)) = 0 then
      -- ad-hoc: one finished-product batch straight into central stock
      insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
      values (v_central, p_item, p_qty, v_bday, v_exp, 'produced (ad-hoc ticket)')
      returning id into v_batch;
      insert into ordering.stock_moves (catalog_item_id, delta, reason, created_by, location_id, note)
      values (p_item, p_qty, 'produced', auth.uid(), v_central, 'ad-hoc ticket');
      perform ordering.sync_loc_qty(v_central, p_item);
      v_qty_final := p_qty;
    else
      -- planned: produce each requested line; a line already handled elsewhere is a hard error
      for r in select (x->>'id')::uuid as id, (x->>'fulfilled')::numeric as fulfilled
                 from jsonb_array_elements(p_rows) x order by (x->>'id')
      loop
        select * into it from ordering.order_items where id = r.id for update;
        if not found then raise exception 'Order line % no longer exists', r.id using errcode = '40001'; end if;
        if it.catalog_item_id is distinct from p_item then
          raise exception 'Order line does not match the product being produced';
        end if;
        if it.fulfillment_type <> 'make' then
          raise exception '"%": not a production line', it.item_name_snapshot;
        end if;
        if it.dispatch_status <> 'pending' then
          -- someone (e.g. the manager at /kitchen) already handled this line -> reload & reconfirm
          raise exception '"%" was already completed by someone else — reload and try again',
            it.item_name_snapshot using errcode = '40001';
        end if;
        perform ordering._assert_sane_qty(r.fulfilled, 'Produced quantity');
        v_fulfilled := least(r.fulfilled, it.quantity);   -- the order line never over-books
        v_to := case when v_fulfilled >= it.quantity then 'ready' else 'short' end;
        update ordering.order_items
           set dispatch_status = v_to, status = 'done', fulfilled_qty = v_fulfilled,
               unavail_reason = null, handled_by = auth.uid()
         where id = it.id;
        insert into ordering.stock_batches
          (location_id, catalog_item_id, qty, produced_on, expires_on, note, source_order_item_id)
        values (v_central, it.catalog_item_id, v_fulfilled, v_bday, v_exp, 'produced for order line', it.id);
        insert into ordering.stock_moves (catalog_item_id, delta, reason, order_item_id, created_by, location_id)
        values (it.catalog_item_id, v_fulfilled, 'produced', it.id, auth.uid(), v_central);
        perform ordering.sync_loc_qty(v_central, it.catalog_item_id);
        v_line_ids := array_append(v_line_ids, it.id);
        v_booked := v_booked + v_fulfilled;
      end loop;
      if array_length(v_line_ids, 1) is null then
        raise exception 'No order lines to produce — reload' using errcode = '40001';
      end if;

      -- Option A: the total actually made (p_qty) minus what the lines absorbed is booked as ONE
      -- extra central batch under this ticket. p_qty must be >= what the lines absorbed.
      v_surplus := p_qty - v_booked;
      if v_surplus < -0.0005 then
        raise exception 'Quantity (%) is less than the % already allocated to the order lines',
          p_qty, v_booked using errcode = '22023';
      end if;
      if v_surplus > 0.0005 then
        insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
        values (v_central, p_item, v_surplus, v_bday, v_exp, 'produced (over-plan surplus)')
        returning id into v_batch;
        insert into ordering.stock_moves (catalog_item_id, delta, reason, created_by, location_id, note)
        values (p_item, v_surplus, 'produced', auth.uid(), v_central, 'over-plan surplus');
        perform ordering.sync_loc_qty(v_central, p_item);
        v_qty_final := v_booked + v_surplus;   -- = p_qty, = sum of all this ticket's batches
      else
        v_qty_final := v_booked;
      end if;
    end if;

    v_bday := (now() at time zone 'Europe/Budapest')::date;
    insert into ordering.kitchen_ticket_seq (day, n) values (v_bday, 1)
      on conflict (day) do update set n = ordering.kitchen_ticket_seq.n + 1
      returning n into v_n;
    v_code := 'CK-' || to_char(v_bday, 'MMDD') || '-' || lpad(v_n::text, 2, '0');

    insert into ordering.kitchen_tickets
      (client_token, batch_code, location_id, catalog_item_id, item_name_snapshot, unit_snapshot, qty,
       order_item_ids, stock_batch_id, produced_on, expires_on, shelf_life_days, produced_by, produced_by_name)
    values
      (p_token, v_code, v_central, p_item, v_name, v_unit, v_qty_final,
       v_line_ids, v_batch, v_bday, v_exp, v_life, auth.uid(), ordering._my_name())
    returning id into v_id;
  exception when unique_violation then
    -- a concurrent call with the SAME token won the race: its work is committed, ours rolled back
    select * into existing from ordering.kitchen_tickets where client_token = p_token;
    if not found then raise; end if;
    if existing.catalog_item_id is distinct from p_item
       or existing.qty <> p_qty
       or existing.order_item_ids is distinct from v_req_ids then
      raise exception 'client_token already used for a different ticket' using errcode = '22023';
    end if;
    return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = existing.id);
  end;

  perform ordering.log_audit('kitchen.produce', v_name,
    jsonb_build_object('batch', v_code, 'qty', v_qty_final, 'lines', v_line_ids,
                       'surplus', coalesce(nullif(v_surplus, 0), 0)));
  return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = v_id);
end $$;

-- ------------------------------------------------------------------------------------------------
-- 5a. kitchen_reset_ticket: undo a WHOLE production ticket (its per-line batches + the over-plan
--     surplus batch). Refuses if any of the produced stock was already shipped/consumed, so stock
--     is never driven negative nor silently under-deducted. Manager/admin only (is_staff()).
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.kitchen_reset_ticket(p_ticket uuid)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare k ordering.kitchen_tickets; v_remaining numeric; v_original numeric; v_line uuid; it record;
begin
  if not ordering.is_staff() then
    raise exception 'Only kitchen staff can undo a production ticket' using errcode = '42501';
  end if;
  select * into k from ordering.kitchen_tickets where id = p_ticket for update;
  if not found then raise exception 'Ticket no longer exists'; end if;

  -- lock + total every batch this ticket booked (per-line via source_order_item_id + the surplus/ad-hoc batch)
  perform 1 from ordering.stock_batches
   where (source_order_item_id = any (k.order_item_ids) or id = k.stock_batch_id)
     and location_id = k.location_id and catalog_item_id = k.catalog_item_id
   for update;
  select coalesce(sum(qty), 0) into v_remaining from ordering.stock_batches
   where (source_order_item_id = any (k.order_item_ids) or id = k.stock_batch_id)
     and location_id = k.location_id and catalog_item_id = k.catalog_item_id;

  v_original := k.qty;   -- server-computed at creation = sum of all this ticket's batches
  if v_remaining < v_original - 0.0005 then
    raise exception 'Cannot undo ticket %: % % of the produced stock was already used',
      k.batch_code, round(v_original - v_remaining, 3), coalesce(k.unit_snapshot, '')
      using errcode = '40001';
  end if;

  if v_remaining > 0 then
    delete from ordering.stock_batches
     where (source_order_item_id = any (k.order_item_ids) or id = k.stock_batch_id)
       and location_id = k.location_id and catalog_item_id = k.catalog_item_id;
    insert into ordering.stock_moves (catalog_item_id, delta, reason, created_by, location_id, note)
    values (k.catalog_item_id, -v_remaining, 'production undone', auth.uid(), k.location_id,
            'ticket ' || k.batch_code || ' undone');
    perform ordering.sync_loc_qty(k.location_id, k.catalog_item_id);
  end if;

  foreach v_line in array coalesce(k.order_item_ids, '{}') loop
    select * into it from ordering.order_items where id = v_line for update;
    if found and it.dispatch_status in ('ready','short') then
      delete from ordering.stock_reservations where order_item_id = it.id;
      update ordering.order_items
         set dispatch_status = 'pending', status = 'pending', fulfilled_qty = null, unavail_reason = null
       where id = it.id;
    end if;
  end loop;

  delete from ordering.kitchen_tickets where id = k.id;
  perform ordering.log_audit('kitchen.undo', k.item_name_snapshot,
    jsonb_build_object('batch', k.batch_code, 'qty', v_original, 'lines', k.order_item_ids));
  return jsonb_build_object('reset', true, 'ticket', k.batch_code,
                            'lines', coalesce(array_length(k.order_item_ids, 1), 0));
end $$;

-- ------------------------------------------------------------------------------------------------
-- 5b. kitchen_reset_item: per-line manager undo. If the line was produced on a print-ticket, undo
--     the WHOLE ticket (so the surplus batch is never orphaned and the sums stay consistent with
--     the printed label). Otherwise the live 016 per-line accounting is unchanged.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.kitchen_reset_item(p_item uuid)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare it record; v_net numeric; v_remaining numeric := 0; v_loc uuid; b record; k ordering.kitchen_tickets;
begin
  if not ordering.is_staff() then
    raise exception 'Only kitchen staff can reset order lines';
  end if;

  -- a print-ticket line -> undo the entire run (lines + over-plan surplus) as one consistent unit
  select * into k from ordering.kitchen_tickets where p_item = any (order_item_ids) limit 1;
  if found then
    return ordering.kitchen_reset_ticket(k.id);
  end if;

  select * into it from ordering.order_items where id = p_item for update;
  if not found then raise exception 'Order line no longer exists'; end if;
  if it.dispatch_status not in ('ready','short','unavailable','procuring') then
    raise exception '"%": cannot reset from % (already left the kitchen)',
      it.item_name_snapshot, it.dispatch_status;
  end if;

  if it.dispatch_status in ('ready','short') then
    delete from ordering.stock_reservations where order_item_id = it.id;

    for b in select * from ordering.stock_batches where source_order_item_id = it.id for update
    loop
      v_remaining := v_remaining + b.qty;
      v_loc := b.location_id;
    end loop;

    select coalesce(sum(delta), 0) into v_net
      from ordering.stock_moves
     where order_item_id = it.id and reason in ('produced','production undone');

    if v_net > 0 then
      if v_remaining < v_net then
        raise exception
          'Cannot undo "%": % of the produced stock was already used elsewhere',
          it.item_name_snapshot, v_net - v_remaining;
      end if;
      delete from ordering.stock_batches where source_order_item_id = it.id;
      insert into ordering.stock_moves (catalog_item_id, delta, reason, order_item_id, created_by, location_id)
      values (it.catalog_item_id, -v_net, 'production undone', it.id, auth.uid(), v_loc);
      perform ordering.sync_loc_qty(v_loc, it.catalog_item_id);
    end if;
  end if;

  if it.dispatch_status = 'procuring' then
    delete from ordering.procurement_tasks where source_order_item_id = it.id and status = 'pending';
  end if;

  update ordering.order_items
     set dispatch_status = 'pending', status = 'pending', fulfilled_qty = null, unavail_reason = null
   where id = it.id;

  return jsonb_build_object('reset', true);
end $$;

-- ------------------------------------------------------------------------------------------------
-- 6. grants: the kitchen_* RPCs carried the implicit PUBLIC/anon EXECUTE from CREATE -> revoke it
--    (authenticated keeps its explicit grant; the in-body role checks still decide who may do what).
-- ------------------------------------------------------------------------------------------------
revoke execute on function
  ordering.kitchen_catalog(),
  ordering.kitchen_stock(),
  ordering.kitchen_production_queue(),
  ordering.kitchen_open_stocktake(),
  ordering.kitchen_stocktake_lines(uuid),
  ordering.kitchen_produce_ticket(text, uuid, numeric, jsonb),
  ordering.kitchen_ticket_record_print(uuid, text),
  ordering.kitchen_reset_item(uuid),
  ordering.kitchen_reset_ticket(uuid),
  ordering._assert_sane_qty(numeric, text)
from public, anon;

grant execute on function
  ordering.kitchen_reset_ticket(uuid),
  ordering._assert_sane_qty(numeric, text)
to authenticated;
