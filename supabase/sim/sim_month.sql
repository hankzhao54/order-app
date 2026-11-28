-- One month of SIMULATED operations for testing (not part of the app).
-- Everything it creates is listed in ordering._sim so it can be removed again with sim_cleanup.sql.

create table if not exists ordering._sim (kind text not null, ref text not null, week date, primary key (kind, ref));
alter table ordering._sim enable row level security;   -- no policies: invisible to the app / API
revoke all on ordering._sim from anon, authenticated;

create or replace function ordering._sim_as(p_user uuid) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
$$;

create or replace function ordering._sim_ts(d date, t time) returns timestamptz language sql immutable as $$
  select (d + t) at time zone 'Europe/Budapest';
$$;

-- p_week: Monday of the production week. p_deliver: run the whole week (production, buying,
-- packing, Thursday delivery, archive); false = orders placed and the kitchen half way through.
create or replace function ordering._sim_week(p_week date, p_deliver boolean, p_seed float8)
returns jsonb language plpgsql security definer set search_path to 'ordering','public' as $$
declare
  v_tx timestamptz := now();
  u_aida uuid; u_boen2 uuid; u_bistro uuid; u_kh uuid; u_ri uuid;
  s record; it record; v jsonb; v_order uuid; v_orders uuid[] := '{}'; v_lines jsonb; v_n int;
  v_ids uuid[]; v_signers text[] := array['Anna','Bence','Dóra','Gergő','Kata','Márk','Lili','Zsófi'];
  v_thu timestamptz := ordering._sim_ts(p_week + 3, '08:30');
begin
  perform setseed(p_seed);
  select p.user_id into u_aida   from ordering.profiles p where p.full_name = 'Aida' limit 1;
  select p.user_id into u_boen2  from ordering.profiles p where p.full_name = 'Boen2' limit 1;
  select p.user_id into u_bistro from ordering.profiles p where p.full_name = 'bistro' limit 1;
  select p.user_id into u_kh     from ordering.profiles p where p.full_name = 'kh' limit 1;
  select p.user_id into u_ri     from ordering.profiles p where p.full_name = 'ri' limit 1;

  -- ---- 1. weekly orders: each store orders from its own usual list ----
  for s in
    select l.id, l.code,
           case l.code when 'BISTRO101' then u_bistro when 'Tigris101' then u_kh when 'TOM' then u_ri else u_aida end as who,
           case l.code when 'BISTRO101' then 22 when 'NEO101' then 18 when 'TOM' then 14 when 'Tigris101' then 16
                       when 'CZAKO' then 10 else 6 end as n_items
      from ordering.locations l where not l.is_central and l.is_active order by l.code
  loop
    -- the store's "usual" items: a stable pick per store (hash of code + item), a few random extras each week
    select jsonb_agg(jsonb_build_object('id', c.id, 'qty',
             case when c.default_fulfillment = 'make' then 2 + floor(random() * 10) else 1 + floor(random() * 5) end))
      into v_lines
      from (select c.* from ordering.catalog_items c
             where c.is_active and c.default_fulfillment is not null
             order by (abs(hashtext(s.code || c.id::text)) % 1000) + random() * 250
             limit s.n_items) c;
    perform ordering._sim_as(s.who);
    v := ordering.submit_order(s.id, 'weekly', v_lines, '[]'::jsonb, null, p_week, null, null);
    v_order := (v->>'orderId')::uuid;
    v_orders := v_orders || v_order;
    if random() < 0.25 then update ordering.orders set note = (array['Kevesebb csili legyen', 'Hétvégére több kell', 'Új menü jövő héttől', 'A dobozokat kérjük vissza'])[1 + floor(random() * 4)::int] where id = v_order; end if;
  end loop;

  -- an urgent top-up most weeks, and one event in the third week
  if random() < 0.75 then
    select l.id, l.code into s from ordering.locations l where l.code = any(array['BISTRO101','NEO101','TOM']) order by random() limit 1;
    perform ordering._sim_as(u_aida);
    v := ordering.submit_order(s.id, 'urgent',
      (select jsonb_agg(jsonb_build_object('id', id, 'qty', 1 + floor(random() * 4))) from
        (select id from ordering.catalog_items where is_active and default_fulfillment = 'make' order by random() limit 3) x),
      '[]'::jsonb, null, null, null, null);
    v_orders := v_orders || (v->>'orderId')::uuid;
  end if;
  if p_week = date '2026-11-16' then
    perform ordering._sim_as(u_ri);
    v := ordering.submit_order((select id from ordering.locations where code = 'TOM'), 'event',
      (select jsonb_agg(jsonb_build_object('id', id, 'qty', 10 + floor(random() * 20))) from
        (select id from ordering.catalog_items where is_active and default_fulfillment = 'make' order by random() limit 5) x),
      '[]'::jsonb, null, null, 'Céges vacsora 80 fő', date '2026-11-19');
    v_orders := v_orders || (v->>'orderId')::uuid;
  end if;

  -- ---- 2. kitchen ----
  perform ordering._sim_as(u_aida);
  perform ordering.set_orders_status(v_orders, 'start');
  for it in select i.* from ordering.order_items i where i.order_id = any(v_orders) and i.fulfillment_type = 'make' order by i.id loop
    if not p_deliver and random() < 0.55 then continue; end if;          -- current week: kitchen half way
    if random() < 0.03 then
      perform ordering.mark_item_unavailable(it.id, (array['Nincs alapanyag','Gép hiba','Elfogyott'])[1 + floor(random() * 3)::int]);
    else
      perform ordering.kitchen_set_produced(jsonb_build_array(jsonb_build_object('id', it.id,
        'fulfilled', case when random() < 0.08 then greatest(1, floor(it.quantity * 0.6)) else it.quantity end)));
    end if;
  end loop;

  -- ---- 3. buying (Boen2 does the shopping) ----
  for it in select i.* from ordering.order_items i where i.order_id = any(v_orders) and i.fulfillment_type = 'purchase' order by i.id loop
    if not p_deliver and random() < 0.6 then continue; end if;
    perform ordering._sim_as(u_aida);
    if random() < 0.5 then perform ordering.send_item_to_buyer(it.id, null); end if;
    perform ordering._sim_as(u_boen2);
    if random() < 0.07 and exists (select 1 from ordering.order_items where id = it.id and dispatch_status = 'procuring') then
      -- the buyer marks the buy-list task unavailable (the line follows)
      perform ordering.set_procurement_task_status((select id from ordering.procurement_tasks where source_order_item_id = it.id limit 1),
        'unavailable', 'Nem kapható a Metróban');
    elsif random() < 0.07 and exists (select 1 from ordering.order_items where id = it.id and dispatch_status = 'pending') then
      perform ordering.mark_item_unavailable(it.id, (array['Nem kapható a Metróban','Kifogyott a beszállítónál'])[1 + floor(random() * 2)::int]);
    elsif p_deliver or random() < 0.5 then
      perform ordering.mark_item_bought(it.id);
    end if;
  end loop;

  -- ---- 4. Thursday: pack, deliver per store, archive ----
  if p_deliver then
    perform ordering._sim_as(u_boen2);
    for s in select distinct o.location_id from ordering.orders o where o.id = any(v_orders) loop
      select array_agg(o.id) into v_ids from ordering.orders o where o.id = any(v_orders) and o.location_id = s.location_id;
      perform ordering.set_orders_packed(v_ids, true);
      select array_agg(i.id) into v_ids from ordering.order_items i join ordering.orders o on o.id = i.order_id
       where o.id = any(v_orders) and o.location_id = s.location_id and i.dispatch_status in ('ready','short','dispatched');
      if v_ids is not null then
        perform ordering.deliver_items(v_ids, case when random() < 0.8 then v_signers[1 + floor(random() * 8)::int] end);
      end if;
    end loop;
    perform ordering._sim_as(u_aida);
    perform ordering.set_orders_status(v_orders, 'archive');
  end if;

  -- ---- 5. remember everything this week created ----
  insert into ordering._sim select 'order', id::text, p_week from unnest(v_orders) id on conflict do nothing;
  insert into ordering._sim select 'batch', id::text, p_week from ordering.stock_batches where created_at = v_tx on conflict do nothing;
  insert into ordering._sim select 'move', id::text, p_week from ordering.stock_moves where created_at = v_tx on conflict do nothing;
  insert into ordering._sim select 'task', id::text, p_week from ordering.procurement_tasks where created_at = v_tx on conflict do nothing;
  insert into ordering._sim select 'audit', id::text, p_week from ordering.audit_log where created_at = v_tx on conflict do nothing;

  -- ---- 6. move the timestamps to the week they belong to ----
  update ordering.orders o set
      created_at   = ordering._sim_ts(p_week - 1 - floor(random() * 3)::int, '09:00') + make_interval(hours => floor(random() * 11)::int, mins => floor(random() * 60)::int),
      updated_at   = case when p_deliver then v_thu + interval '1 day' else v_tx end
    where o.id = any(v_orders) and o.order_type <> 'urgent';
  update ordering.orders o set created_at = ordering._sim_ts(p_week + 1, '10:15')
    where o.id = any(v_orders) and o.order_type = 'urgent';
  update ordering.orders o set submitted_at = o.created_at + interval '3 minutes',
      packed_at    = case when o.packed_at is not null then v_thu - interval '90 minutes' end,
      delivered_at = case when o.delivered_at is not null then v_thu + make_interval(mins => floor(random() * 180)::int) end,
      completed_at = case when o.completed_at is not null then v_thu + interval '1 day' end
    where o.id = any(v_orders);
  update ordering.order_items i set
      created_at = o.created_at,
      completed_at = case when i.completed_at is not null then ordering._sim_ts(p_week + 1 + floor(random() * 2)::int, '14:00') end,
      dispatched_at = case when i.dispatched_at is not null then o.delivered_at end
    from ordering.orders o where o.id = i.order_id and o.id = any(v_orders);
  update ordering.stock_batches b set created_at = case when b.note = 'delivered' then v_thu else ordering._sim_ts(p_week + 1, '15:00') end,
      produced_on = case when b.note = 'delivered' then p_week + 3 else p_week + 1 end,
      expires_on = case when b.expires_on is not null then b.expires_on - (current_date - (case when b.note = 'delivered' then p_week + 3 else p_week + 1 end)) end
    where b.id::text in (select ref from ordering._sim where kind = 'batch' and week = p_week);
  update ordering.stock_moves m set created_at = case when m.reason = 'produced' then ordering._sim_ts(p_week + 1, '15:00') else v_thu end
    where m.id::text in (select ref from ordering._sim where kind = 'move' and week = p_week);
  update ordering.procurement_tasks t set created_at = ordering._sim_ts(p_week, '11:00'),
      bought_at = case when t.bought_at is not null then ordering._sim_ts(p_week + 2, '10:00') end
    where t.id::text in (select ref from ordering._sim where kind = 'task' and week = p_week);
  update ordering.audit_log a set created_at = v_thu where a.id::text in (select ref from ordering._sim where kind = 'audit' and week = p_week);

  get diagnostics v_n = row_count;
  return jsonb_build_object('week', p_week, 'orders', array_length(v_orders, 1),
    'lines', (select count(*) from ordering.order_items where order_id = any(v_orders)));
end $$;
