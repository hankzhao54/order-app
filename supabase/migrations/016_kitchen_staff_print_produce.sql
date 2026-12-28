-- 016: kitchen_staff "print-ticket = production" workspace + purchasing-price lockout
-- ================================================================================================
-- Applies on top of 013 (role workspaces / finance_audit read-only) and 014 (cross-store write
-- guard) which are both LIVE on the VPS. Non-destructive, additive, re-runnable.
--
-- MUST be applied as the superuser `supabase_admin` (not `postgres`, which is NOT a superuser on
-- this VPS). The new SECURITY DEFINER functions therefore end up OWNED BY supabase_admin, so they
--   * bypass RLS to read price-free data and self-limit rows to the central kitchen, and
--   * may call the 014-revoked internal helpers (consume_fifo / sync_loc_qty) via their owners.
-- 017+ never needed: everything here is one file.
--
-- What it does
--   1. New business tables `kitchen_tickets` (one print-ticket per production run; the idempotency
--      key `client_token` + the human batch code `#CK-MMDD-NN`) and the daily code counter
--      `kitchen_ticket_seq`. RLS on; kitchen_tickets carries 013's zz_guard_readonly and 014's
--      zz_guard_member like every other business table.
--   2. PURCHASING-PRICE LOCKOUT for kitchen_staff, enforced in the database (not just the UI):
--      a RESTRICTIVE "for select" policy on every price-bearing table (catalog_items,
--      goods_receipts, goods_receipt_lines, stocktakes, stocktake_lines) that subtracts read
--      access for role kitchen_staff ONLY — every other role's policies and result sets are
--      untouched. item_prices already has no permissive read grant for the role. analytics.* is
--      already gated to admin/finance_audit/store_manager in 013.
--   3. Price-free SECURITY DEFINER read RPCs the workspace uses instead of those tables
--      (kitchen_catalog / kitchen_stock / kitchen_production_queue / kitchen_open_stocktake /
--      kitchen_stocktake_lines) — product, unit, shelf life, central stock & counts, never cost.
--   4. Transactional write RPCs: kitchen_produce_ticket (mark produced + stock-in + batch code +
--      ticket, idempotent on client_token, funnels to the SAME order-line accounting as the
--      manager's kitchen_set_produced so the later path never re-books) and
--      kitchen_ticket_record_print (print/fail/reprint — NEVER touches stock).
--   5. kitchen_reset_item (manager/admin only, unchanged accounting) additionally clears the
--      ticket of a line it resets so the workspace shows no ghost.
--
-- ACCOUNTING NOTE: production books FINISHED-PRODUCT stock only (a batch at the central kitchen) —
-- there is NO raw-ingredient deduction anywhere in this system (dispatch later consumes the
-- finished stock FIFO). This RPC follows that existing convention exactly; it invents no new
-- deduction rule.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. Tables
-- ------------------------------------------------------------------------------------------------

-- daily human-batch-code counter (#CK-MMDD-NN by Europe/Budapest day). Internal only.
create table if not exists ordering.kitchen_ticket_seq (
  day date primary key,
  n   int  not null
);
alter table ordering.kitchen_ticket_seq enable row level security;
revoke all on ordering.kitchen_ticket_seq from authenticated, anon;

create table if not exists ordering.kitchen_tickets (
  id                 uuid primary key default gen_random_uuid(),
  client_token       text not null unique,                 -- idempotency key from the device
  batch_code         text not null unique,                 -- e.g. CK-1228-04 (Budapest day)
  location_id        uuid not null references ordering.locations(id),
  catalog_item_id    uuid references ordering.catalog_items(id) on delete set null,
  item_name_snapshot text not null,
  unit_snapshot      text,
  qty                numeric not null check (qty > 0),
  order_item_ids     uuid[] not null default '{}',         -- planned lines produced (empty = ad-hoc)
  stock_batch_id     uuid references ordering.stock_batches(id) on delete set null,  -- ad-hoc batch
  produced_on        date not null,
  expires_on         date,
  shelf_life_days    int,
  print_status       text not null default 'pending' check (print_status in ('pending','printed','failed')),
  print_attempts     int  not null default 0,
  last_printed_at    timestamptz,
  printed_by         uuid,
  printed_by_name    text,
  produced_by        uuid,
  produced_by_name   text,
  note               text,
  created_at         timestamptz not null default now()
);
create index if not exists kitchen_tickets_loc_idx    on ordering.kitchen_tickets (location_id, created_at desc);
create index if not exists kitchen_tickets_unprint_idx on ordering.kitchen_tickets (created_at desc) where print_status <> 'printed';
create index if not exists kitchen_tickets_lines_idx   on ordering.kitchen_tickets using gin (order_item_ids);

alter table ordering.kitchen_tickets enable row level security;
-- read: central-kitchen staff (kitchen_staff bound to central) + kitchen_manager/admin (any). No
-- price lives on this table. No insert/update/delete policy: writes happen only in the RPCs below.
drop policy if exists kt_read on ordering.kitchen_tickets;
create policy kt_read on ordering.kitchen_tickets for select to authenticated
  using (ordering._can_stock(location_id));
grant select on ordering.kitchen_tickets to authenticated;

-- carry the 013/014 guard triggers like every other business table
drop trigger if exists zz_guard_readonly on ordering.kitchen_tickets;
create trigger zz_guard_readonly before insert or update or delete on ordering.kitchen_tickets
  for each row execute function ordering.guard_readonly_role();
drop trigger if exists zz_guard_member on ordering.kitchen_tickets;
create trigger zz_guard_member before insert or update or delete on ordering.kitchen_tickets
  for each row execute function ordering.guard_app_member();

-- ------------------------------------------------------------------------------------------------
-- 2. Purchasing-price lockout for kitchen_staff (RESTRICTIVE = subtracts for this role only).
--    `is distinct from` so a NULL/anon role is never affected; every non-kitchen_staff role keeps
--    its exact current read access. Only SELECT is touched (writes/other commands unchanged).
-- ------------------------------------------------------------------------------------------------
do $$
declare t text; tbls text[] := array[
  'catalog_items','goods_receipts','goods_receipt_lines','stocktakes','stocktake_lines'];
begin
  foreach t in array tbls loop
    execute format('drop policy if exists zz_no_price_kitchen_staff on ordering.%I', t);
    execute format(
      'create policy zz_no_price_kitchen_staff on ordering.%I as restrictive for select to authenticated '
      'using (ordering.my_role()::text is distinct from ''kitchen_staff'')', t);
  end loop;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 3. Price-free read RPCs for the kitchen_staff workspace (owner supabase_admin -> bypass RLS,
--    so they self-limit rows to the central kitchen and expose NO cost column).
-- ------------------------------------------------------------------------------------------------

create or replace function ordering._kitchen_can_use()
returns boolean language sql stable security definer set search_path to 'ordering','public' as $$
  select coalesce(ordering.my_role()::text in ('kitchen_staff','kitchen_manager','admin'), false)
$$;

-- drop-first so re-runs tolerate any return-column change (CREATE OR REPLACE cannot change it)
drop function if exists ordering.kitchen_catalog();
drop function if exists ordering.kitchen_stock();
drop function if exists ordering.kitchen_production_queue();
drop function if exists ordering.kitchen_open_stocktake();
drop function if exists ordering.kitchen_stocktake_lines(uuid);

-- product/ingredient reference WITHOUT last_price / vat_rate / last_price_at
create or replace function ordering.kitchen_catalog()
returns table(id uuid, name_en text, name_hu text, order_unit text, stock_unit text,
              batch_yield_qty numeric, batch_yield_unit text, shelf_life_days int,
              kind text, default_fulfillment ordering.fulfillment_type, recipe_ref text, is_active boolean)
language sql stable security definer set search_path to 'ordering','public' as $$
  select c.id, c.name_en, c.name_hu, c.order_unit, c.stock_unit,
         c.batch_yield_qty, c.batch_yield_unit, c.shelf_life_days,
         c.kind, c.default_fulfillment, c.recipe_ref, c.is_active
  from ordering.catalog_items c
  where ordering._kitchen_can_use() and c.is_active
  order by c.name_en
$$;

-- central-kitchen stock levels (quantity only, never value)
create or replace function ordering.kitchen_stock()
returns table(catalog_item_id uuid, name_en text, name_hu text, stock_unit text,
              qty numeric, updated_at timestamptz, earliest_expiry date)
language sql stable security definer set search_path to 'ordering','public' as $$
  with central as (select id from ordering.locations where is_central and is_active order by created_at limit 1)
  select ls.catalog_item_id, c.name_en, c.name_hu, c.stock_unit, ls.qty, ls.updated_at,
         (select min(b.expires_on) from ordering.stock_batches b
           where b.location_id = ls.location_id and b.catalog_item_id = ls.catalog_item_id and b.qty > 0)
  from ordering.location_stock ls
  join ordering.catalog_items c on c.id = ls.catalog_item_id
  where ordering._kitchen_can_use() and ls.location_id = (select id from central)
  order by c.name_en
$$;

-- today's production queue: central make-lines not yet produced, with the stores they serve.
-- Orders carry NO money anywhere in this system, so nothing sensitive is exposed.
create or replace function ordering.kitchen_production_queue()
returns table(order_item_id uuid, catalog_item_id uuid, name_en text, unit text,
              planned_qty numeric, dispatch_status text, order_location text, order_type text, created_at timestamptz)
language sql stable security definer set search_path to 'ordering','public' as $$
  select i.id, i.catalog_item_id, i.item_name_snapshot, i.unit_snapshot,
         i.quantity, i.dispatch_status::text, l.name_en, o.order_type::text, i.created_at
  from ordering.order_items i
  join ordering.orders o on o.id = i.order_id
  join ordering.locations l on l.id = o.location_id
  where ordering._kitchen_can_use()
    and i.fulfillment_type = 'make'
    and i.dispatch_status = 'pending'
    and o.status in ('submitted','in_progress')
    and o.order_type <> 'procurement'
  order by i.item_name_snapshot, o.created_at
$$;

-- the open stocktake at the central kitchen (no value_* fields)
create or replace function ordering.kitchen_open_stocktake()
returns table(id uuid, no bigint, started_at timestamptz, note text)
language sql stable security definer set search_path to 'ordering','public' as $$
  with central as (select id from ordering.locations where is_central and is_active order by created_at limit 1)
  select s.id, s.no, s.started_at, s.note
  from ordering.stocktakes s
  where ordering._kitchen_can_use() and s.status = 'open' and s.location_id = (select id from central)
$$;

-- lines of a central stocktake (expected/counted counts only, no unit_price)
create or replace function ordering.kitchen_stocktake_lines(p_id uuid)
returns table(catalog_item_id uuid, name_en text, name_hu text, stock_unit text,
              expected_qty numeric, counted_qty numeric, counted_at timestamptz)
language sql stable security definer set search_path to 'ordering','public' as $$
  with central as (select id from ordering.locations where is_central and is_active order by created_at limit 1)
  select sl.catalog_item_id, c.name_en, c.name_hu, c.stock_unit,
         sl.expected_qty, sl.counted_qty, sl.counted_at
  from ordering.stocktake_lines sl
  join ordering.stocktakes s on s.id = sl.stocktake_id
  join ordering.catalog_items c on c.id = sl.catalog_item_id
  where ordering._kitchen_can_use() and sl.stocktake_id = p_id
    and s.location_id = (select id from central)
  order by c.name_en
$$;

-- ------------------------------------------------------------------------------------------------
-- 4. Write RPC: print-ticket = production. Idempotent on client_token; one transaction.
-- ------------------------------------------------------------------------------------------------
-- p_token : device-generated idempotency key (same across retry/double-click/reload/reconnect)
-- p_item  : catalog_item_id being produced (for the label + ad-hoc batch)
-- p_qty   : the production-run total shown on the label (> 0)
-- p_rows  : planned allocations [{"id":"<order_item uuid>","fulfilled":<n>}, ...]; empty = ad-hoc.
--           Each still-pending line is marked produced + booked like kitchen_set_produced; a line
--           already handled (e.g. the manager finished it at /kitchen) is SKIPPED, never re-booked.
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
begin
  if not coalesce(v_role in ('kitchen_staff','kitchen_manager','admin'), false) then
    raise exception 'Only central-kitchen staff can print-produce' using errcode = '42501';
  end if;
  if p_token is null or length(trim(p_token)) = 0 then raise exception 'client_token is required'; end if;
  if p_item is null then raise exception 'product is required'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'quantity must be > 0'; end if;

  select id into v_central from ordering.locations where is_central and is_active order by created_at limit 1;
  if v_central is null then raise exception 'No active central kitchen'; end if;
  perform ordering._assert_can_stock(v_central);  -- kitchen_staff must be bound to the central kitchen

  -- idempotent fast path: this token already produced -> return it (reject a different payload)
  select * into existing from ordering.kitchen_tickets where client_token = p_token;
  if found then
    if existing.catalog_item_id is distinct from p_item or existing.qty <> p_qty then
      raise exception 'client_token already used for a different ticket' using errcode = '22023';
    end if;
    return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = existing.id);
  end if;

  select name_en, order_unit, shelf_life_days into v_name, v_unit, v_life
    from ordering.catalog_items where id = p_item;          -- definer bypasses the restrictive policy
  if v_name is null then raise exception 'unknown product'; end if;
  v_bday := (now() at time zone 'Europe/Budapest')::date;
  v_exp  := case when v_life is not null then v_bday + v_life end;

  begin  -- subtxn so a concurrent same-token insert rolls back ALL stock, not just the ticket row
    if p_rows is null or jsonb_array_length(coalesce(p_rows, '[]'::jsonb)) = 0 then
      -- ad-hoc: one finished-product batch straight into central stock
      insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
      values (v_central, p_item, p_qty, v_bday, v_exp, 'produced (ad-hoc ticket)')
      returning id into v_batch;
      insert into ordering.stock_moves (catalog_item_id, delta, reason, created_by, location_id, note)
      values (p_item, p_qty, 'produced', auth.uid(), v_central, 'ad-hoc ticket');
      perform ordering.sync_loc_qty(v_central, p_item);
    else
      -- planned: produce each STILL-PENDING line (skip ones the other path already booked)
      for r in select (x->>'id')::uuid as id, (x->>'fulfilled')::numeric as fulfilled
                 from jsonb_array_elements(p_rows) x order by (x->>'id')
      loop
        select * into it from ordering.order_items where id = r.id for update;
        if not found then raise exception 'Order line % no longer exists', r.id; end if;
        if it.catalog_item_id is distinct from p_item then
          raise exception 'Order line does not match the product being produced';
        end if;
        if it.dispatch_status <> 'pending' then continue; end if;   -- already handled -> no double-book
        if r.fulfilled is null or r.fulfilled <= 0 then
          raise exception '"%": produced quantity must be > 0', it.item_name_snapshot;
        end if;
        v_fulfilled := least(r.fulfilled, it.quantity);
        v_to := case when v_fulfilled >= it.quantity then 'ready' else 'short' end;
        update ordering.order_items
           set dispatch_status = v_to, status = 'done', fulfilled_qty = v_fulfilled,
               unavail_reason = null, handled_by = auth.uid()
         where id = it.id;
        if it.fulfillment_type = 'make' then
          insert into ordering.stock_batches
            (location_id, catalog_item_id, qty, produced_on, expires_on, note, source_order_item_id)
          values (v_central, it.catalog_item_id, v_fulfilled, v_bday, v_exp, 'produced for order line', it.id);
          insert into ordering.stock_moves (catalog_item_id, delta, reason, order_item_id, created_by, location_id)
          values (it.catalog_item_id, v_fulfilled, 'produced', it.id, auth.uid(), v_central);
          perform ordering.sync_loc_qty(v_central, it.catalog_item_id);
        end if;
        v_line_ids := array_append(v_line_ids, it.id);
      end loop;
      if array_length(v_line_ids, 1) is null then
        -- every selected task was already completed by the other path; nothing to book, no ghost
        raise exception 'All selected tasks were already completed — reload' using errcode = '40001';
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
      (p_token, v_code, v_central, p_item, v_name, v_unit, p_qty,
       v_line_ids, v_batch, v_bday, v_exp, v_life, auth.uid(), ordering._my_name())
    returning id into v_id;
  exception when unique_violation then
    -- a concurrent call with the SAME token won the race: its work is committed, ours rolled back
    select * into existing from ordering.kitchen_tickets where client_token = p_token;
    if not found then raise; end if;
    if existing.catalog_item_id is distinct from p_item or existing.qty <> p_qty then
      raise exception 'client_token already used for a different ticket' using errcode = '22023';
    end if;
    return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = existing.id);
  end;

  perform ordering.log_audit('kitchen.produce', v_name,
    jsonb_build_object('batch', v_code, 'qty', p_qty, 'lines', v_line_ids));
  return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = v_id);
end $$;

-- ------------------------------------------------------------------------------------------------
-- Write RPC: record a print outcome (initial OR reprint). NEVER touches stock / booking.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.kitchen_ticket_record_print(p_ticket uuid, p_outcome text)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare k ordering.kitchen_tickets;
begin
  if not coalesce(ordering.my_role()::text in ('kitchen_staff','kitchen_manager','admin'), false) then
    raise exception 'Only central-kitchen staff can record a print' using errcode = '42501';
  end if;
  if p_outcome not in ('printed','failed') then raise exception 'outcome must be printed or failed'; end if;
  select * into k from ordering.kitchen_tickets where id = p_ticket for update;
  if not found then raise exception 'ticket no longer exists'; end if;
  if not coalesce(ordering._can_stock(k.location_id), false) then
    raise exception 'you may not touch this ticket' using errcode = '42501';
  end if;
  update ordering.kitchen_tickets
     set print_status = p_outcome, print_attempts = print_attempts + 1,
         last_printed_at = now(), printed_by = auth.uid(), printed_by_name = ordering._my_name()
   where id = p_ticket;
  return (select to_jsonb(t) from ordering.kitchen_tickets t where t.id = p_ticket);
end $$;

-- ------------------------------------------------------------------------------------------------
-- 5. kitchen_reset_item: LIVE definition (captured from prod) + clear the ticket of a reset line.
--    is_staff() gate unchanged -> only kitchen_manager/admin may undo. Accounting unchanged.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.kitchen_reset_item(p_item uuid)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare
  it record; v_net numeric; v_remaining numeric := 0; v_loc uuid; b record;
begin
  if not ordering.is_staff() then
    raise exception 'Only kitchen staff can reset order lines';
  end if;

  select * into it from ordering.order_items where id = p_item for update;
  if not found then raise exception 'Order line no longer exists'; end if;
  if it.dispatch_status not in ('ready','short','unavailable','procuring') then
    raise exception '"%": cannot reset from % (already left the kitchen)',
      it.item_name_snapshot, it.dispatch_status;
  end if;

  if it.dispatch_status in ('ready','short') then
    -- release a use-stock reservation, if any
    delete from ordering.stock_reservations where order_item_id = it.id;

    -- undo production stock still linked to this line
    for b in select * from ordering.stock_batches
              where source_order_item_id = it.id for update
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
    -- pull the still-pending buy-list entry back so it doesn't go orphan
    delete from ordering.procurement_tasks
     where source_order_item_id = it.id and status = 'pending';
  end if;

  update ordering.order_items
     set dispatch_status = 'pending', status = 'pending',
         fulfilled_qty = null, unavail_reason = null
   where id = it.id;

  -- 016: a print-ticket that booked this line is no longer valid -> drop it (print log only; the
  -- accounting above already reversed the stock). The task reappears as "to make".
  delete from ordering.kitchen_tickets where p_item = any (order_item_ids);

  return jsonb_build_object('reset', true);
end $$;

-- ------------------------------------------------------------------------------------------------
-- 6. Grants (RLS / in-body role checks still enforce who may do what)
-- ------------------------------------------------------------------------------------------------
grant execute on function
  ordering.kitchen_catalog(),
  ordering.kitchen_stock(),
  ordering.kitchen_production_queue(),
  ordering.kitchen_open_stocktake(),
  ordering.kitchen_stocktake_lines(uuid),
  ordering.kitchen_produce_ticket(text, uuid, numeric, jsonb),
  ordering.kitchen_ticket_record_print(uuid, text)
to authenticated;
revoke all on function ordering._kitchen_can_use() from public, anon;
grant execute on function ordering._kitchen_can_use() to authenticated;

-- realtime: the workspace listens for new / updated tickets (fail-banner, reprint list)
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin
      execute 'alter publication supabase_realtime add table ordering.kitchen_tickets';
    exception when duplicate_object then null;
    end;
  end if;
end $$;
