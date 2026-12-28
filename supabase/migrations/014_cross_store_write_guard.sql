-- 014: cross-store write guard — stop a store account from writing another store's data
-- ================================================================================================
-- Non-destructive, additive, re-runnable. Touches NO business data and NO employee's role/password.
--
-- The vulnerability (reachable by any logged-in account, bypassing the UI, straight to PostgREST):
--   1. CROSS-STORE: several SECURITY DEFINER stock RPCs take a location (or operate by record id)
--      and never check it against the caller, so a store user can pass ANOTHER store's id and
--      write that store's stock. RLS protects direct table DML, but SECURITY DEFINER RPCs bypass RLS.
--   2. NO-PROFILE: 14 auth.users have no ordering.profiles row, so my_role() is NULL. The existing
--      `if not (my_role() in (...)) ...` guards use three-valued logic — `not NULL` is NULL, not TRUE —
--      so those checks silently pass for a profile-less caller, letting them drive write RPCs.
--
-- The fix, in three layers, all keyed on the roles' existing helpers so there is ONE policy:
--   A. ordering.guard_app_member() — a BEFORE-ROW trigger (sibling of 013's zz_guard_readonly) on
--      every business-write table. It rejects a *logged-in* caller (auth.uid() present) whose
--      my_role() is NULL. Backend callers (ETL, service_role, edge functions, the DB owner) carry
--      NO end-user JWT, so auth.uid() is NULL and the trigger is a no-op for them. This closes the
--      no-profile hole everywhere at once, including the three-valued-logic gaps above.
--   B. ordering._assert_can_stock(loc) — raises 42501 unless ordering._can_stock(loc) is TRUE
--      (admin/kitchen_manager: any location; store roles: only their own; NULL role: denied). It is
--      added at the entry of the location-taking / record-id RPCs that were missing the check:
--      add_batch, add_loc_item, set_total_fifo, send_back, scrap_batch, receive_return. The already
--      correct ones (post_goods_receipt, stocktake_*, edit_batch, submit_order, receive_items, …)
--      are left untouched. The check sits at the RPC entry, never on shared low-level helpers
--      (consume_fifo / sync_loc_qty), so legitimate cross-location side-effects of central-kitchen,
--      driver and return flows are not disturbed.
--   C. Revoke EXECUTE (authenticated/anon/public) from the write RPCs the app never calls directly
--      and that exist only as internal building blocks or legacy group-stock helpers:
--      consume_fifo, sync_loc_qty, adjust_loc_stock, set_loc_stock, adjust_stock, set_stock.
--      Nested `perform ordering.<fn>(...)` from the SECURITY DEFINER callers runs as the function
--      owner, so revoking the app roles' direct-call right does not break those internal calls.
--
-- Signatures, return types and existing error text are preserved; new rejections use SQLSTATE 42501.
-- A manual ROLLBACK script is at the bottom of this file.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- Helpers
-- ------------------------------------------------------------------------------------------------

-- Assert the caller may write stock at p_loc. Reuses ordering._can_stock() (the policy already used
-- by post_goods_receipt / stocktake_* / edit_batch), so admin + kitchen_manager keep full cross-store
-- reach, store roles are pinned to their own location, and a NULL/unknown role is denied.
create or replace function ordering._assert_can_stock(p_loc uuid)
returns void language plpgsql stable security definer
set search_path to 'ordering', 'public' as $function$
begin
  if p_loc is null then
    raise exception 'location is required' using errcode = '42501';
  end if;
  if not coalesce(ordering._can_stock(p_loc), false) then
    raise exception 'cross-store write denied: your account may not modify this location'
      using errcode = '42501';
  end if;
end $function$;

-- Layer A: reject a logged-in caller that has no ordering profile. my_role() reads the live JWT, so
-- it resolves the real caller even inside a SECURITY DEFINER RPC. Backend callers have no auth.uid().
create or replace function ordering.guard_app_member()
returns trigger language plpgsql security definer
set search_path to 'ordering', 'public' as $function$
begin
  if auth.uid() is not null and ordering.my_role() is null then
    raise exception 'your account has no store profile and may not % ordering.%', tg_op, tg_table_name
      using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $function$;

do $$
declare t text;
  tbls text[] := array[
    'orders','order_items','order_templates','order_template_items','procurement_tasks',
    'location_stock','stock_batches','stock_moves','stock_returns','stock_reservations',
    'stocktakes','stocktake_lines','goods_receipts','goods_receipt_lines',
    'catalog_items','categories','suppliers','item_prices','item_units','locations',
    'recipes','recipe_versions','recipe_categories','app_settings',
    'user_favorites','recipe_favorites','location_favorites','profiles'
  ];
begin
  foreach t in array tbls loop
    if to_regclass('ordering.'||t) is not null then
      execute format('drop trigger if exists zz_guard_member on ordering.%I', t);
      execute format(
        'create trigger zz_guard_member before insert or update or delete on ordering.%I '
        'for each row execute function ordering.guard_app_member()', t);
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------------------------------------------
-- Layer B: add the missing location check at the RPC entry. Bodies below are the live definitions
--          with a single guard call added — nothing else changes.
-- ------------------------------------------------------------------------------------------------

create or replace function ordering.add_batch(p_loc uuid, p_item uuid, p_qty numeric, p_produced date default current_date, p_expires date default null::date, p_note text default null::text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
declare bid uuid; life int; exp date;
begin
  perform ordering._assert_can_stock(p_loc);
  select shelf_life_days into life from ordering.catalog_items where id = p_item;
  exp := coalesce(p_expires, case when life is not null then p_produced + life else null end);
  insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
  values (p_loc, p_item, greatest(0,p_qty), p_produced, exp, p_note)
  returning id into bid;

  insert into ordering.stock_moves (catalog_item_id, delta, reason, note, created_by, location_id)
  values (p_item, p_qty, 'produced', p_note, auth.uid(), p_loc);

  perform ordering.sync_loc_qty(p_loc, p_item);
  return bid;
end $function$;

create or replace function ordering.add_loc_item(p_loc uuid, p_item uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
begin
  perform ordering._assert_can_stock(p_loc);
  insert into ordering.location_stock (location_id, catalog_item_id, qty)
  values (p_loc, p_item, 0)
  on conflict (location_id, catalog_item_id) do nothing;
end $function$;

create or replace function ordering.set_total_fifo(p_loc uuid, p_item uuid, p_target numeric, p_note text default 'stocktake'::text)
 returns numeric
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
declare cur numeric; diff numeric; life int;
begin
  perform ordering._assert_can_stock(p_loc);
  select coalesce(sum(qty),0) into cur from ordering.stock_batches
   where location_id = p_loc and catalog_item_id = p_item and qty > 0;
  diff := p_target - cur;

  if diff = 0 then
    return cur;
  elsif diff < 0 then
    perform ordering.consume_fifo(p_loc, p_item, -diff, 'stocktake', null);
  else
    select shelf_life_days into life from ordering.catalog_items where id = p_item;
    insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
    values (p_loc, p_item, diff, current_date,
            case when life is not null then current_date + life else null end, p_note);
    insert into ordering.stock_moves (catalog_item_id, delta, reason, note, created_by, location_id)
    values (p_item, diff, 'stocktake', p_note, auth.uid(), p_loc);
    perform ordering.sync_loc_qty(p_loc, p_item);
  end if;

  return p_target;
end $function$;

create or replace function ordering.send_back(p_from uuid, p_item uuid, p_qty numeric, p_note text default null::text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
declare central uuid; took numeric; earliest date; rid uuid;
begin
  perform ordering._assert_can_stock(p_from);
  select id into central from ordering.locations where is_central = true and is_active = true order by created_at limit 1;
  if central is null then raise exception 'No central kitchen'; end if;

  select min(expires_on) into earliest from (
    select expires_on from ordering.stock_batches
     where location_id = p_from and catalog_item_id = p_item and qty > 0
     order by expires_on nulls last, produced_on limit 1
  ) t;

  took := ordering.consume_fifo(p_from, p_item, p_qty, 'return_out', null);
  if took <= 0 then raise exception 'No stock to send back'; end if;

  insert into ordering.stock_returns (from_location, to_location, catalog_item_id, qty, expires_on, note, created_by)
  values (p_from, central, p_item, took, earliest, p_note, auth.uid())
  returning id into rid;
  return rid;
end $function$;

create or replace function ordering.scrap_batch(p_batch uuid, p_note text default 'expired'::text)
 returns void
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
declare b record;
begin
  select * into b from ordering.stock_batches where id = p_batch;
  if not found then return; end if;
  if not coalesce(ordering._can_stock(b.location_id), false) then
    raise exception 'cross-store write denied: you can only scrap batches at your own location'
      using errcode = '42501';
  end if;

  insert into ordering.stock_moves (catalog_item_id, delta, reason, note, created_by, location_id)
  values (b.catalog_item_id, -b.qty, 'scrap', p_note, auth.uid(), b.location_id);

  delete from ordering.stock_batches where id = p_batch;
  perform ordering.sync_loc_qty(b.location_id, b.catalog_item_id);
end $function$;

create or replace function ordering.receive_return(p_return uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'ordering', 'public'
as $function$
declare r record;
begin
  select * into r from ordering.stock_returns where id = p_return and status = 'pending';
  if not found then return; end if;
  if not coalesce(ordering._can_stock(r.to_location), false) then
    raise exception 'cross-store write denied: you may not receive returns at this location'
      using errcode = '42501';
  end if;

  insert into ordering.stock_batches (location_id, catalog_item_id, qty, produced_on, expires_on, note)
  values (r.to_location, r.catalog_item_id, r.qty, current_date, r.expires_on, 'returned from store');
  insert into ordering.stock_moves (catalog_item_id, delta, reason, note, created_by, location_id)
  values (r.catalog_item_id, r.qty, 'return_in', 'store return', auth.uid(), r.to_location);
  perform ordering.sync_loc_qty(r.to_location, r.catalog_item_id);

  update ordering.stock_returns set status = 'received', received_by = auth.uid(), received_at = now()
   where id = p_return;
end $function$;

-- ------------------------------------------------------------------------------------------------
-- Layer C: revoke the direct-call right on internal-only / legacy write RPCs the app never calls.
--          Internal `perform ordering.<fn>(...)` from the definer callers is unaffected (runs as
--          the function owner). Idempotent.
-- ------------------------------------------------------------------------------------------------
do $$ begin
  revoke execute on function ordering.consume_fifo(uuid,uuid,numeric,text,uuid)        from authenticated, anon, public;
  revoke execute on function ordering.sync_loc_qty(uuid,uuid)                          from authenticated, anon, public;
  revoke execute on function ordering.adjust_loc_stock(uuid,uuid,numeric,text,text,uuid) from authenticated, anon, public;
  revoke execute on function ordering.set_loc_stock(uuid,uuid,numeric,text)            from authenticated, anon, public;
  revoke execute on function ordering.adjust_stock(uuid,numeric,text,text,uuid)        from authenticated, anon, public;
  revoke execute on function ordering.set_stock(uuid,numeric,text)                     from authenticated, anon, public;
exception when undefined_function or undefined_object then
  null; -- never fail the migration if a legacy signature differs across environments
end $$;

-- ================================================================================================
-- ROLLBACK (manual — run as the DB owner to fully undo 014). Non-destructive.
-- ------------------------------------------------------------------------------------------------
-- do $$
-- declare t text; tbls text[] := array[
--     'orders','order_items','order_templates','order_template_items','procurement_tasks',
--     'location_stock','stock_batches','stock_moves','stock_returns','stock_reservations',
--     'stocktakes','stocktake_lines','goods_receipts','goods_receipt_lines',
--     'catalog_items','categories','suppliers','item_prices','item_units','locations',
--     'recipes','recipe_versions','recipe_categories','app_settings',
--     'user_favorites','recipe_favorites','location_favorites','profiles'];
-- begin
--   foreach t in array tbls loop
--     if to_regclass('ordering.'||t) is not null then
--       execute format('drop trigger if exists zz_guard_member on ordering.%I', t);
--     end if;
--   end loop;
-- end $$;
-- drop function if exists ordering.guard_app_member();
-- -- re-grant the direct-call right that layer C revoked:
-- grant execute on function ordering.consume_fifo(uuid,uuid,numeric,text,uuid),
--   ordering.sync_loc_qty(uuid,uuid), ordering.adjust_loc_stock(uuid,uuid,numeric,text,text,uuid),
--   ordering.set_loc_stock(uuid,uuid,numeric,text), ordering.adjust_stock(uuid,numeric,text,text,uuid),
--   ordering.set_stock(uuid,numeric,text) to authenticated, anon;
-- -- recreate the six guarded RPCs WITHOUT the new guard line (their pre-014 bodies) — see
-- -- supabase/migrations 005/011 and the live definitions captured at deploy time, then:
-- drop function if exists ordering._assert_can_stock(uuid);
-- (The six functions' pre-014 bodies are preserved in the deploy backup created in step 4.)
-- ================================================================================================
