-- 018: inactive-inventory classification (hidden-by-default, one-click reveal)
-- ================================================================================================
-- Applies on top of 011 (stocktakes/goods receipts), 012 (analytics + fruitsys snapshots),
-- 013 (role workspaces / finance_audit read-only), 014 (cross-store write guard), 016/017
-- (kitchen_staff print-produce) which are all LIVE on the VPS. Non-destructive, additive,
-- re-runnable. MUST be applied as the superuser `supabase_admin` (the `ordering` + `analytics`
-- objects are owned by it; `postgres` is NOT a superuser on this VPS).
--
-- What "inactive" means (confirmed with the owner):
--   * Granularity is item + warehouse. An item+warehouse is INACTIVE when its last real stock
--     movement is at least `threshold_days` old, measured in whole days on the Europe/Budapest
--     calendar (last change exactly `threshold` days ago -> inactive; one day fresher -> active).
--   * There are TWO INDEPENDENT inventory systems; each page classifies from its OWN movement
--     history and shows its OWN counts (they are not the same universe and have no item<->ingredient
--     mapping, only a warehouse<->location bridge):
--       (A) ordering.* operational stock: ordering.location_stock keyed by (location_id,
--           catalog_item_id); the "last real change" is max(ordering.stock_moves.created_at) for
--           that pair. Every stock_moves row is a genuine movement (opening balance, purchase,
--           produced, dispatched, stocktake, scrap, return_*). location_stock.updated_at is NOT
--           used (it is bumped by every sync, not only by real changes).
--       (B) fruitsys snapshot valuation (the Business-Overview inventory tab): the "last real
--           change" per (warehouse_id, ingredient_name) is the LATER of the last document-flow date
--           (fruitsys.stock_doc_lines) and the last daily-snapshot day whose qty actually differs
--           from the previous covered day. A daily snapshot that merely re-writes the same qty is
--           NOT a change.
--   * Undeterminable: an item with no movement record at all (ordering) / no document and no
--     observed snapshot change (fruitsys) is NOT treated as "90 days old" -- it stays visible and is
--     counted separately.
--   * Threshold default 90 days, stored in ordering.app_settings['inventory_activity'], admin-only
--     (as_write RLS) with a server-side 1..3650 integer check. Status is always derived live, never
--     stored, so a new movement flips an item back to active immediately (ordering side) with no
--     batch job. No new materialized views and NO new step in analytics.refresh_all().
--
-- Adds NO new tables (threshold lives in the existing app_settings; activity is derived live), so
-- there is nothing new to carry the 013 zz_guard_readonly / 014 zz_guard_member triggers. New
-- functions are revoked from anon.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. Threshold: configurable, admin-only, validated (1..3650 whole days).
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.inactive_threshold_days()
returns int language sql stable security definer set search_path to 'ordering','public' as $$
  select greatest(1, least(3650, coalesce(
    (select (value->>'threshold_days')::int from ordering.app_settings where key = 'inventory_activity'),
    90)));
$$;
revoke all on function ordering.inactive_threshold_days() from public, anon;
grant execute on function ordering.inactive_threshold_days() to authenticated;

-- Validate the setting value on write. admin-only is already enforced by the app_settings
-- `as_write` RLS policy (and finance_audit by the 013 zz_guard_readonly trigger); this only keeps
-- the number sane. Scoped to the one key so no other setting is affected.
create or replace function ordering.guard_inventory_activity()
returns trigger language plpgsql set search_path to 'ordering','public' as $$
declare v int;
begin
  if new.key = 'inventory_activity' then
    if jsonb_typeof(new.value->'threshold_days') is distinct from 'number' then
      raise exception 'inventory_activity.threshold_days must be a whole number' using errcode = '22023';
    end if;
    begin
      v := (new.value->>'threshold_days')::int;
    exception when others then
      raise exception 'inventory_activity.threshold_days must be a whole number' using errcode = '22023';
    end;
    if v is null or v < 1 or v > 3650 then
      raise exception 'inventory_activity.threshold_days must be between 1 and 3650' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;
-- trigger firing does not consult EXECUTE privilege, so this only blocks direct calls by anon.
revoke all on function ordering.guard_inventory_activity() from public, anon;
drop trigger if exists zz_validate_inventory_activity on ordering.app_settings;
create trigger zz_validate_inventory_activity before insert or update on ordering.app_settings
  for each row execute function ordering.guard_inventory_activity();

-- The last real change for a (location,item): the later of the last stock movement and the last
-- stocktake count. Including stocktake counted_at means a count that confirms the SAME quantity --
-- which writes no stock_moves row (set_total_fifo early-returns on a zero diff) -- still counts as
-- activity, per the rule "a stocktake, even equal to book, restores active". (A line protected from
-- zeroing on close keeps counted_at NULL, so protection never falsely marks it active.)
create or replace function ordering._last_stock_change(p_loc uuid, p_item uuid)
returns timestamptz language sql stable security definer set search_path to 'ordering','public' as $$
  select greatest(
    (select max(m.created_at) from ordering.stock_moves m
       where m.location_id = p_loc and m.catalog_item_id = p_item),
    (select max(sl.counted_at) from ordering.stocktake_lines sl
       join ordering.stocktakes stk on stk.id = sl.stocktake_id
      where stk.location_id = p_loc and sl.catalog_item_id = p_item and sl.counted_at is not null)
  );
$$;
revoke all on function ordering._last_stock_change(uuid, uuid) from public, anon;
grant execute on function ordering._last_stock_change(uuid, uuid) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 2. ordering side: per (location,item) activity, visibility-gated exactly like location_stock.
--    Returns ONLY derived activity (no qty/price). p_loc null = every location the caller may see.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.stock_activity(p_loc uuid default null)
returns table(location_id uuid, catalog_item_id uuid, last_change timestamptz,
              determinable boolean, days_inactive int, is_inactive boolean)
language sql stable security definer set search_path to 'ordering','public' as $$
  with thr as (select ordering.inactive_threshold_days() d),
  today as (select (now() at time zone 'Europe/Budapest')::date td),
  scope as (
    select ls.location_id, ls.catalog_item_id
    from ordering.location_stock ls
    where (p_loc is null or ls.location_id = p_loc)
      and (ordering.my_role()::text in ('kitchen_manager','admin') or ls.location_id = ordering.my_location())
  ),
  lc as (
    select s.location_id, s.catalog_item_id,
      ordering._last_stock_change(s.location_id, s.catalog_item_id) as last_change
    from scope s
  )
  select lc.location_id, lc.catalog_item_id, lc.last_change,
    (lc.last_change is not null) as determinable,
    case when lc.last_change is not null
         then ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) end as days_inactive,
    (lc.last_change is not null
       and ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) >= (select d from thr)) as is_inactive
  from lc;
$$;
revoke all on function ordering.stock_activity(uuid) from public, anon;
grant execute on function ordering.stock_activity(uuid) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 3. Stocktake "zero uncounted" protection.
--    Re-creates the LIVE ordering.stocktake_close (captured from prod on 2026-12-29) UNCHANGED
--    except: when p_zero_uncounted is true, a line that was NOT counted and whose item is a
--    DETERMINABLE-INACTIVE line at this location is LEFT ALONE (its stock and book qty are not
--    zeroed). Inactivity is decided HERE on the server from stock_moves -- never from a
--    frontend-supplied list. Items with no movement record are NOT protected (they stay visible by
--    default, so they keep the original behaviour). Counted lines always post as before. Returns the
--    number of protected lines so the UI can explain it.
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.stocktake_close(p_id uuid, p_zero_uncounted boolean default false)
returns jsonb
language plpgsql security definer set search_path to 'ordering','public' as $$
declare s record; l record; v_target numeric; n int := 0; v_protected int := 0;
        v_thr int := ordering.inactive_threshold_days();
        v_today date := (now() at time zone 'Europe/Budapest')::date;
        v_last timestamptz;
begin
  select * into s from ordering.stocktakes where id = p_id for update;
  if not found or s.status <> 'open' then raise exception 'This count is already closed'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location'; end if;

  update ordering.stocktake_lines sl set unit_price = c.last_price
  from ordering.catalog_items c where c.id = sl.catalog_item_id and sl.stocktake_id = p_id;

  for l in select * from ordering.stocktake_lines where stocktake_id = p_id loop
    -- protect uncounted DETERMINABLE-inactive lines from being zeroed
    if l.counted_qty is null and p_zero_uncounted then
      v_last := ordering._last_stock_change(s.location_id, l.catalog_item_id);
      if v_last is not null and (v_today - (v_last at time zone 'Europe/Budapest')::date) >= v_thr then
        v_protected := v_protected + 1;
        continue;  -- leave stock + line untouched (stays uncounted, keeps its book qty)
      end if;
    end if;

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
  perform ordering.log_audit('stocktake.closed', null, jsonb_build_object('stocktake', p_id, 'applied', n, 'protected_inactive', v_protected));
  return jsonb_build_object('applied', n, 'protected_inactive', v_protected);
end $$;
revoke all on function ordering.stocktake_close(uuid, boolean) from public, anon;
grant execute on function ordering.stocktake_close(uuid, boolean) to authenticated;

-- How many uncounted lines a close with "zero uncounted" would zero, and how many inactive lines
-- would be protected -- so the confirm dialog shows accurate numbers (server-decided). Gated to the
-- same roles that may count the location.
create or replace function ordering.stocktake_uncounted_preview(p_id uuid)
returns jsonb
language plpgsql stable security definer set search_path to 'ordering','public' as $$
declare s record; v_thr int := ordering.inactive_threshold_days();
        v_today date := (now() at time zone 'Europe/Budapest')::date;
        v_uncounted int; v_protected int;
begin
  select * into s from ordering.stocktakes where id = p_id;
  if not found then raise exception 'Stocktake not found'; end if;
  if not ordering._can_stock(s.location_id) then raise exception 'Not your location' using errcode = '42501'; end if;

  with u as (
    select l.catalog_item_id,
      ordering._last_stock_change(s.location_id, l.catalog_item_id) as last_change
    from ordering.stocktake_lines l
    where l.stocktake_id = p_id and l.counted_qty is null
  )
  select count(*),
         count(*) filter (where last_change is not null
           and (v_today - (last_change at time zone 'Europe/Budapest')::date) >= v_thr)
    into v_uncounted, v_protected
  from u;

  return jsonb_build_object('uncounted', coalesce(v_uncounted,0),
                            'inactive_protected', coalesce(v_protected,0),
                            'would_zero', coalesce(v_uncounted,0) - coalesce(v_protected,0));
end $$;
revoke all on function ordering.stocktake_uncounted_preview(uuid) from public, anon;
grant execute on function ordering.stocktake_uncounted_preview(uuid) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 4. kitchen_staff workspace: add the same derived activity to the price-free central-kitchen RPCs
--    (quantity + last change + inactive flag; still NO value/price, still central-only). Drop-first
--    because CREATE OR REPLACE cannot change a function's return columns.
-- ------------------------------------------------------------------------------------------------
drop function if exists ordering.kitchen_stock();
create or replace function ordering.kitchen_stock()
returns table(catalog_item_id uuid, name_en text, name_hu text, stock_unit text,
              qty numeric, updated_at timestamptz, earliest_expiry date,
              last_change timestamptz, determinable boolean, days_inactive int, is_inactive boolean)
language sql stable security definer set search_path to 'ordering','public' as $$
  with central as (select id from ordering.locations where is_central and is_active order by created_at limit 1),
  thr as (select ordering.inactive_threshold_days() d),
  today as (select (now() at time zone 'Europe/Budapest')::date td)
  select ls.catalog_item_id, c.name_en, c.name_hu, c.stock_unit, ls.qty, ls.updated_at,
         (select min(b.expires_on) from ordering.stock_batches b
           where b.location_id = ls.location_id and b.catalog_item_id = ls.catalog_item_id and b.qty > 0),
         lc.last_change,
         (lc.last_change is not null) as determinable,
         case when lc.last_change is not null then ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) end as days_inactive,
         (lc.last_change is not null and ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) >= (select d from thr)) as is_inactive
  from ordering.location_stock ls
  join ordering.catalog_items c on c.id = ls.catalog_item_id
  cross join lateral (select ordering._last_stock_change(ls.location_id, ls.catalog_item_id) as last_change) lc
  where ordering._kitchen_can_use() and ls.location_id = (select id from central)
  order by c.name_en;
$$;

drop function if exists ordering.kitchen_stocktake_lines(uuid);
create or replace function ordering.kitchen_stocktake_lines(p_id uuid)
returns table(catalog_item_id uuid, name_en text, name_hu text, stock_unit text,
              expected_qty numeric, counted_qty numeric, counted_at timestamptz,
              last_change timestamptz, determinable boolean, days_inactive int, is_inactive boolean)
language sql stable security definer set search_path to 'ordering','public' as $$
  with central as (select id from ordering.locations where is_central and is_active order by created_at limit 1),
  thr as (select ordering.inactive_threshold_days() d),
  today as (select (now() at time zone 'Europe/Budapest')::date td)
  select sl.catalog_item_id, c.name_en, c.name_hu, c.stock_unit,
         sl.expected_qty, sl.counted_qty, sl.counted_at,
         lc.last_change,
         (lc.last_change is not null) as determinable,
         case when lc.last_change is not null then ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) end as days_inactive,
         (lc.last_change is not null and ((select td from today) - (lc.last_change at time zone 'Europe/Budapest')::date) >= (select d from thr)) as is_inactive
  from ordering.stocktake_lines sl
  join ordering.stocktakes s on s.id = sl.stocktake_id
  join ordering.catalog_items c on c.id = sl.catalog_item_id
  cross join lateral (select ordering._last_stock_change(s.location_id, sl.catalog_item_id) as last_change) lc
  where ordering._kitchen_can_use() and sl.stocktake_id = p_id
    and s.location_id = (select id from central)
  order by c.name_en;
$$;

revoke all on function ordering.kitchen_stock() from public, anon;
revoke all on function ordering.kitchen_stocktake_lines(uuid) from public, anon;
grant execute on function ordering.kitchen_stock(), ordering.kitchen_stocktake_lines(uuid) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 5. fruitsys side (Business-Overview inventory tab).
--    Internal classifier over the latest daily snapshot universe. Computed LIVE (no new matview, so
--    analytics.refresh_all / the 04:30 sync are untouched). SECURITY DEFINER owned by supabase_admin
--    so it can read fruitsys; revoked from everyone -- only the scoped RPCs below (same owner) call
--    it. "last change" = later of last document-flow date and last day-over-day snapshot qty change.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._stock_activity(p_wh int[])
returns table(warehouse_id int, ingredient_name text, group_name text, unit text,
              qty numeric, value numeric, last_change date,
              determinable boolean, days_inactive int, is_inactive boolean, negative boolean)
language sql stable security definer set search_path to 'analytics','fruitsys','sync_ops','ordering','public' as $$
  with thr as (select ordering.inactive_threshold_days() d),
  today as (select (now() at time zone 'Europe/Budapest')::date td),
  latest as (select max(snapshot_date) d from fruitsys.daily_stock_snapshots),
  universe as (
    select s.warehouse_id, s.ingredient_name, s.group_name, s.unit, s.qty, round(s.value) as value
    from fruitsys.daily_stock_snapshots s
    where s.snapshot_date = (select d from latest) and s.warehouse_id = any(p_wh)
  ),
  doc_last as (
    select sdl.warehouse_id, sdl.ingredient_name, max(date(timezone('Europe/Budapest', sd.at))) as last_doc
    from fruitsys.stock_doc_lines sdl
    join fruitsys.stock_docs sd on sd.id = sdl.doc_id
    where sdl.warehouse_id = any(p_wh)
    group by 1, 2
  ),
  snap_seq as (
    select warehouse_id, ingredient_name, snapshot_date, qty,
           lag(qty) over (partition by warehouse_id, ingredient_name order by snapshot_date) as prev
    from fruitsys.daily_stock_snapshots
    where warehouse_id = any(p_wh)
  ),
  snap_change as (
    select warehouse_id, ingredient_name, max(snapshot_date) as lsc
    from snap_seq where prev is not null and qty is distinct from prev
    group by 1, 2
  ),
  j as (
    select u.*, greatest(dl.last_doc, sc.lsc) as last_change
    from universe u
    left join doc_last dl   using (warehouse_id, ingredient_name)
    left join snap_change sc using (warehouse_id, ingredient_name)
  )
  select warehouse_id, ingredient_name, group_name, unit, qty, value, last_change,
    (last_change is not null) as determinable,
    case when last_change is not null then ((select td from today) - last_change) end as days_inactive,
    (last_change is not null and ((select td from today) - last_change) >= (select d from thr)) as is_inactive,
    (qty < 0) as negative
  from j;
$$;
revoke all on function analytics._stock_activity(int[]) from public, anon, authenticated;

-- Re-create analytics.inventory_overview (LIVE 012 body, scope + outputs UNCHANGED so the total and
-- the by-warehouse / by-group tables still reconcile) + ADD inactive accounting as extra fields.
create or replace function analytics.inventory_overview(p_all boolean default false)
returns jsonb language plpgsql stable security definer set search_path to 'analytics','sync_ops','ordering','public' as $$
declare v_wh int[]; v_by_wh jsonb; v_by_grp jsonb; v_moves jsonb; v_total numeric; v_date date;
        v_min date; v_act jsonb;
begin
  v_wh := case when p_all and analytics.is_admin()
            then array(select fruitsys_warehouse_id from sync_ops.map_locations)
            else analytics.scope_warehouses() end;   -- scope_warehouses() also gates role access
  select max(snapshot_date), min(snapshot_date) into v_date, v_min from fruitsys.daily_stock_snapshots;
  select coalesce(sum(value),0) into v_total from analytics.mv_stock_valuation where warehouse_id = any(v_wh);

  select coalesce(jsonb_agg(row_to_json(t) order by t.value desc), '[]'::jsonb) into v_by_wh from (
    select v.warehouse_id, ml.warehouse_name, round(sum(v.value)) as value,
           count(*) as lines, count(*) filter (where v.qty < 0) as negative_lines
    from analytics.mv_stock_valuation v
    left join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = v.warehouse_id
    where v.warehouse_id = any(v_wh)
    group by v.warehouse_id, ml.warehouse_name
  ) t;

  select coalesce(jsonb_agg(row_to_json(t) order by t.value desc), '[]'::jsonb) into v_by_grp from (
    select coalesce(group_name,'—') as group_name, round(sum(value)) as value, count(*) as lines
    from analytics.mv_stock_valuation where warehouse_id = any(v_wh)
    group by group_name order by sum(value) desc nulls last limit 20
  ) t;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_moves from (
    select type, round(sum(value_net)) as value_net, sum(docs) as docs
    from analytics.mv_stock_movements where warehouse_id = any(v_wh)
    group by type order by sum(abs(value_net)) desc
  ) t;

  -- NEW: inactive accounting over the same scope (kept separate so the total above is unchanged).
  select jsonb_build_object(
    'inactive_value',          coalesce(round(sum(value) filter (where is_inactive)), 0),
    'inactive_lines',          count(*) filter (where is_inactive),
    'inactive_negative_lines', count(*) filter (where is_inactive and negative),
    'active_lines',            count(*) filter (where determinable and not is_inactive),
    'unknown_lines',           count(*) filter (where not determinable),
    'negative_lines',          count(*) filter (where negative)
  ) into v_act from analytics._stock_activity(v_wh);

  return jsonb_build_object('snapshot_date', v_date, 'total_value', round(v_total),
    'by_warehouse', v_by_wh, 'by_group', v_by_grp, 'movements', v_moves,
    'threshold_days', ordering.inactive_threshold_days(),
    'snapshot_from', v_min, 'snapshot_days', (v_date - v_min + 1),
    'inactive', v_act);
end $$;
revoke all on function analytics.inventory_overview(boolean) from public, anon;
grant execute on function analytics.inventory_overview(boolean) to authenticated;
-- 012 created this function owned by the non-superuser `postgres`. It now calls the internal
-- analytics._stock_activity (owned by supabase_admin and revoked from everyone), which postgres may
-- not execute. Align the owner with supabase_admin (as inventory_inactive below and every other
-- ordering/analytics SECURITY DEFINER function already are) so the internal call resolves without
-- granting that helper to any extra role. The role gate is unchanged (inside scope_warehouses()).
alter function analytics.inventory_overview(boolean) owner to supabase_admin;

-- The inactive detail list behind the toggle: item, warehouse, qty, book value, days-since-change,
-- negative flag; biggest book value first; paginated. Same scope + role gate + core5/all11 as the
-- overview (scope_warehouses() rejects any role that may not see this page).
create or replace function analytics.inventory_inactive(p_all boolean default false, p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql stable security definer set search_path to 'analytics','sync_ops','ordering','public' as $$
declare v_wh int[]; v_rows jsonb; v_total int; v_val numeric; v_lim int; v_off int;
begin
  v_wh := case when p_all and analytics.is_admin()
            then array(select fruitsys_warehouse_id from sync_ops.map_locations)
            else analytics.scope_warehouses() end;
  v_lim := greatest(1, least(coalesce(p_limit,100), 500));
  v_off := greatest(0, coalesce(p_offset,0));

  select count(*), coalesce(round(sum(value)),0) into v_total, v_val
    from analytics._stock_activity(v_wh) a where a.is_inactive;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_rows from (
    select a.warehouse_id, ml.warehouse_name, a.ingredient_name, a.group_name, a.unit,
           a.qty, round(a.value) as value, a.days_inactive, a.negative
    from analytics._stock_activity(v_wh) a
    left join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = a.warehouse_id
    where a.is_inactive
    order by a.value desc nulls last, a.ingredient_name
    limit v_lim offset v_off
  ) t;

  return jsonb_build_object('total', v_total, 'total_value', v_val,
    'limit', v_lim, 'offset', v_off, 'rows', v_rows);
end $$;
revoke all on function analytics.inventory_inactive(boolean, int, int) from public, anon;
grant execute on function analytics.inventory_inactive(boolean, int, int) to authenticated;

-- Reload PostgREST so the new/changed RPCs are exposed immediately.
notify pgrst, 'reload schema';
