-- 011: supplier goods receipts + formal stocktakes (replaces Fruitsys bevételezés / leltár)
--
-- * catalog_items.kind: 'product' (made/ordered via the order app, as before) or 'ingredient'
--   (bought from suppliers by a site; never shown on the store order screen)
-- * item_units: pack sizes per item ("2,5kg zsák" = 2500 g) used when receiving and counting
-- * goods_receipts: a supplier delivery at one site (invoice no, lines, prices) -> stock + last price
-- * stocktakes: one open count per site; close applies the counted quantities and stores the value

-- ---- columns ---------------------------------------------------------------------------------
alter table ordering.catalog_items
  add column if not exists kind text not null default 'product',
  add column if not exists fruitsys_id int,
  add column if not exists last_price numeric,          -- net HUF per stock_unit
  add column if not exists last_price_at timestamptz,
  add column if not exists vat_rate numeric;
do $$ begin
  alter table ordering.catalog_items add constraint catalog_items_kind_chk check (kind in ('product','ingredient'));
exception when duplicate_object then null; end $$;
create unique index if not exists catalog_items_fruitsys_uidx on ordering.catalog_items (fruitsys_id) where fruitsys_id is not null;

alter table ordering.suppliers
  add column if not exists fruitsys_id int,
  add column if not exists tax_no text,
  add column if not exists email text,
  add column if not exists phone text,
  add column if not exists address text;
create unique index if not exists suppliers_fruitsys_uidx on ordering.suppliers (fruitsys_id) where fruitsys_id is not null;

-- every signed-in staff member may see the supplier list (sites book their own deliveries now)
drop policy if exists suppliers_all_read on ordering.suppliers;
create policy suppliers_all_read on ordering.suppliers for select to authenticated using (ordering.my_role() is not null);

alter table ordering.locations add column if not exists fruitsys_warehouse_id int;
create unique index if not exists locations_fruitsys_uidx on ordering.locations (fruitsys_warehouse_id) where fruitsys_warehouse_id is not null;

-- ---- pack sizes -------------------------------------------------------------------------------
create table if not exists ordering.item_units (
  id uuid primary key default gen_random_uuid(),
  catalog_item_id uuid not null references ordering.catalog_items(id) on delete cascade,
  name text not null,
  factor numeric not null check (factor > 0),           -- how many stock_unit in one of these
  sort int not null default 0,
  unique (catalog_item_id, name)
);
alter table ordering.item_units enable row level security;
drop policy if exists iu_read on ordering.item_units;
create policy iu_read on ordering.item_units for select to authenticated using (true);
drop policy if exists iu_write on ordering.item_units;
create policy iu_write on ordering.item_units for all to authenticated
  using (ordering.my_role() in ('admin','kitchen_manager')) with check (ordering.my_role() in ('admin','kitchen_manager'));
grant select, insert, update, delete on ordering.item_units to authenticated;

-- ---- goods receipts ---------------------------------------------------------------------------
create table if not exists ordering.goods_receipts (
  id uuid primary key default gen_random_uuid(),
  no bigint generated always as identity,
  location_id uuid not null references ordering.locations(id),
  supplier_id uuid references ordering.suppliers(id),
  supplier_name text,
  invoice_no text,
  received_on date not null default current_date,
  note text,
  total_net numeric not null default 0,
  total_gross numeric not null default 0,
  created_by uuid default auth.uid(),
  created_by_name text,
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_by uuid,
  void_reason text
);
create index if not exists goods_receipts_loc_idx on ordering.goods_receipts (location_id, received_on desc);
create index if not exists goods_receipts_sup_idx on ordering.goods_receipts (supplier_id, received_on desc);

create table if not exists ordering.goods_receipt_lines (
  id uuid primary key default gen_random_uuid(),
  receipt_id uuid not null references ordering.goods_receipts(id) on delete cascade,
  catalog_item_id uuid not null references ordering.catalog_items(id),
  unit_name text not null,
  unit_factor numeric not null check (unit_factor > 0),
  qty numeric not null check (qty > 0),                 -- in unit_name
  unit_price_net numeric not null default 0 check (unit_price_net >= 0),  -- per unit_name
  vat_rate numeric not null default 27,
  batch_id uuid
);
create index if not exists grl_receipt_idx on ordering.goods_receipt_lines (receipt_id);
create index if not exists grl_item_idx on ordering.goods_receipt_lines (catalog_item_id);

alter table ordering.goods_receipts enable row level security;
alter table ordering.goods_receipt_lines enable row level security;
drop policy if exists gr_read on ordering.goods_receipts;
create policy gr_read on ordering.goods_receipts for select to authenticated
  using (ordering.my_role() in ('admin','kitchen_manager') or location_id = ordering.my_location());
drop policy if exists grl_read on ordering.goods_receipt_lines;
create policy grl_read on ordering.goods_receipt_lines for select to authenticated
  using (exists (select 1 from ordering.goods_receipts r where r.id = receipt_id
                 and (ordering.my_role() in ('admin','kitchen_manager') or r.location_id = ordering.my_location())));
grant select on ordering.goods_receipts, ordering.goods_receipt_lines to authenticated;

-- ---- stocktakes -------------------------------------------------------------------------------
create table if not exists ordering.stocktakes (
  id uuid primary key default gen_random_uuid(),
  no bigint generated always as identity,
  location_id uuid not null references ordering.locations(id),
  status text not null default 'open' check (status in ('open','closed','cancelled')),
  note text,
  started_at timestamptz not null default now(),
  started_by uuid default auth.uid(),
  started_by_name text,
  closed_at timestamptz,
  closed_by uuid,
  closed_by_name text,
  value_expected numeric,
  value_counted numeric
);
create unique index if not exists stocktakes_one_open on ordering.stocktakes (location_id) where status = 'open';

create table if not exists ordering.stocktake_lines (
  stocktake_id uuid not null references ordering.stocktakes(id) on delete cascade,
  catalog_item_id uuid not null references ordering.catalog_items(id),
  expected_qty numeric not null default 0,              -- system stock when the count started
  counted_qty numeric,                                  -- null = not counted yet
  unit_price numeric,                                   -- net HUF per stock_unit at close
  counted_at timestamptz,
  counted_by_name text,
  primary key (stocktake_id, catalog_item_id)
);

alter table ordering.stocktakes enable row level security;
alter table ordering.stocktake_lines enable row level security;
drop policy if exists st_read on ordering.stocktakes;
create policy st_read on ordering.stocktakes for select to authenticated
  using (ordering.my_role() in ('admin','kitchen_manager') or location_id = ordering.my_location());
drop policy if exists stl_read on ordering.stocktake_lines;
create policy stl_read on ordering.stocktake_lines for select to authenticated
  using (exists (select 1 from ordering.stocktakes s where s.id = stocktake_id
                 and (ordering.my_role() in ('admin','kitchen_manager') or s.location_id = ordering.my_location())));
grant select on ordering.stocktakes, ordering.stocktake_lines to authenticated;

-- ---- helpers ----------------------------------------------------------------------------------
create or replace function ordering._can_stock(p_loc uuid) returns boolean
language sql stable security definer set search_path to 'ordering','public' as $$
  select ordering.my_role() in ('admin','kitchen_manager')
      or (ordering.my_role() in ('store_manager','restaurant_orderer','bar_staff','chef','kitchen_staff') and p_loc = ordering.my_location())
$$;

create or replace function ordering._my_name() returns text
language sql stable security definer set search_path to 'ordering','public' as $$
  select coalesce(nullif(full_name,''), (select email from auth.users where id = auth.uid())) from ordering.profiles where user_id = auth.uid()
$$;

-- ---- RPC: post a goods receipt ----------------------------------------------------------------
-- p: {location_id, supplier_id?, supplier_name?, invoice_no?, received_on?, note?,
--     lines:[{item_id, unit_name, unit_factor, qty, unit_price_net, vat_rate}]}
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
    if v_qty is null or v_qty <= 0 then raise exception 'Quantity must be > 0'; end if;
    if v_fac <= 0 then raise exception 'Pack size must be > 0'; end if;
    if v_price < 0 then raise exception 'Price cannot be negative'; end if;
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
    -- remember the pack size for next time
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

-- ---- RPC: void a goods receipt (takes the stock back out) ------------------------------------
create or replace function ordering.void_goods_receipt(p_id uuid, p_reason text) returns void
language plpgsql security definer set search_path to 'ordering','public' as $$
declare r record; l record;
begin
  select * into r from ordering.goods_receipts where id = p_id for update;
  if not found then raise exception 'Receipt not found'; end if;
  if r.voided_at is not null then raise exception 'Already voided'; end if;
  if not (ordering.my_role() in ('admin','kitchen_manager') or (ordering._can_stock(r.location_id) and r.created_at > now() - interval '48 hours')) then
    raise exception 'Only a manager can void older receipts';
  end if;
  for l in select * from ordering.goods_receipt_lines where receipt_id = p_id loop
    perform ordering.consume_fifo(r.location_id, l.catalog_item_id, l.qty * l.unit_factor, 'purchase_void', null);
  end loop;
  update ordering.goods_receipts set voided_at = now(), voided_by = auth.uid(), void_reason = nullif(trim(p_reason),'') where id = p_id;
  perform ordering.log_audit('receipt.voided', coalesce(r.supplier_name,'-'), jsonb_build_object('receipt', p_id, 'reason', p_reason));
end $$;

-- ---- RPC: stocktakes --------------------------------------------------------------------------
create or replace function ordering.stocktake_start(p_loc uuid, p_note text default null) returns uuid
language plpgsql security definer set search_path to 'ordering','public' as $$
declare v_id uuid;
begin
  if not ordering._can_stock(p_loc) then raise exception 'You can only count your own location'; end if;
  select id into v_id from ordering.stocktakes where location_id = p_loc and status = 'open';
  if found then return v_id; end if;
  insert into ordering.stocktakes (location_id, note, started_by_name) values (p_loc, nullif(trim(p_note),''), ordering._my_name())
  returning id into v_id;
  insert into ordering.stocktake_lines (stocktake_id, catalog_item_id, expected_qty)
  select v_id, ls.catalog_item_id, ls.qty from ordering.location_stock ls
  join ordering.catalog_items c on c.id = ls.catalog_item_id and c.is_active
  where ls.location_id = p_loc;
  perform ordering.log_audit('stocktake.started', null, jsonb_build_object('stocktake', v_id, 'location', p_loc));
  return v_id;
end $$;

-- counted qty in stock_unit; null clears the count
create or replace function ordering.stocktake_count(p_id uuid, p_item uuid, p_qty numeric) returns void
language plpgsql security definer set search_path to 'ordering','public' as $$
declare s record;
begin
  select * into s from ordering.stocktakes where id = p_id;
  if not found or s.status <> 'open' then raise exception 'This count is already closed'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location'; end if;
  if p_qty is not null and p_qty < 0 then raise exception 'Quantity cannot be negative'; end if;
  insert into ordering.stocktake_lines (stocktake_id, catalog_item_id, expected_qty, counted_qty, counted_at, counted_by_name)
  values (p_id, p_item,
          coalesce((select qty from ordering.location_stock where location_id = s.location_id and catalog_item_id = p_item), 0),
          p_qty, case when p_qty is not null then now() end, case when p_qty is not null then ordering._my_name() end)
  on conflict (stocktake_id, catalog_item_id) do update
    set counted_qty = excluded.counted_qty, counted_at = excluded.counted_at, counted_by_name = excluded.counted_by_name;
end $$;

-- p_zero_uncounted: items not counted are set to 0 (true) or left as they are (false)
create or replace function ordering.stocktake_close(p_id uuid, p_zero_uncounted boolean default false) returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare s record; l record; v_target numeric; n int := 0;
begin
  select * into s from ordering.stocktakes where id = p_id for update;
  if not found or s.status <> 'open' then raise exception 'This count is already closed'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location'; end if;

  update ordering.stocktake_lines sl set unit_price = c.last_price
  from ordering.catalog_items c where c.id = sl.catalog_item_id and sl.stocktake_id = p_id;

  for l in select * from ordering.stocktake_lines where stocktake_id = p_id loop
    v_target := case when l.counted_qty is not null then l.counted_qty when p_zero_uncounted then 0 end;
    if v_target is null then continue; end if;
    perform ordering.set_total_fifo(s.location_id, l.catalog_item_id, v_target, 'stocktake #' || s.no);
    if l.counted_qty is null then
      update ordering.stocktake_lines set counted_qty = 0, counted_at = now(), counted_by_name = '(not counted)'
      where stocktake_id = p_id and catalog_item_id = l.catalog_item_id;
    end if;
    n := n + 1;
  end loop;

  update ordering.stocktakes set status = 'closed', closed_at = now(), closed_by = auth.uid(), closed_by_name = ordering._my_name(),
    value_expected = (select sum(expected_qty * coalesce(unit_price,0)) from ordering.stocktake_lines where stocktake_id = p_id),
    value_counted = (select sum(coalesce(counted_qty, expected_qty) * coalesce(unit_price,0)) from ordering.stocktake_lines where stocktake_id = p_id)
  where id = p_id;
  perform ordering.log_audit('stocktake.closed', null, jsonb_build_object('stocktake', p_id, 'applied', n));
  return jsonb_build_object('applied', n);
end $$;

create or replace function ordering.stocktake_cancel(p_id uuid) returns void
language plpgsql security definer set search_path to 'ordering','public' as $$
declare s record;
begin
  select * into s from ordering.stocktakes where id = p_id for update;
  if not found or s.status <> 'open' then raise exception 'This count is already closed'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location'; end if;
  update ordering.stocktakes set status = 'cancelled', closed_at = now(), closed_by = auth.uid(), closed_by_name = ordering._my_name() where id = p_id;
end $$;

revoke all on function ordering.post_goods_receipt(jsonb), ordering.void_goods_receipt(uuid,text),
  ordering.stocktake_start(uuid,text), ordering.stocktake_count(uuid,uuid,numeric),
  ordering.stocktake_close(uuid,boolean), ordering.stocktake_cancel(uuid), ordering._can_stock(uuid), ordering._my_name() from public, anon;
grant execute on function ordering.post_goods_receipt(jsonb), ordering.void_goods_receipt(uuid,text),
  ordering.stocktake_start(uuid,text), ordering.stocktake_count(uuid,uuid,numeric),
  ordering.stocktake_close(uuid,boolean), ordering.stocktake_cancel(uuid), ordering._can_stock(uuid), ordering._my_name() to authenticated;

-- realtime for the new tables (the app listens for changes)
do $$ begin
  alter publication supabase_realtime add table ordering.goods_receipts, ordering.stocktake_lines, ordering.stocktakes;
exception when others then null; end $$;
