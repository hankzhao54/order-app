-- 013: role workspaces + finance_audit read-only role + single-store isolation hardening
-- ================================================================================================
-- Non-destructive, additive, re-runnable. Touches NO business data and NO existing employee's
-- role/password. It:
--   1. Adds a new app role `finance_audit` (finance / audit, group-wide READ ONLY).
--   2. Gates every analytics.* dashboard RPC to {admin, finance_audit, store_manager} only, by
--      guarding the two scope helpers every RPC already calls — so restaurant_orderer,
--      kitchen_manager and all other roles are rejected at the data layer (not just the UI).
--   3. Makes admin + finance_audit see the whole group; store_manager stays locked to its one
--      mapped store (and gets EMPTY, never group, if it has no location mapping).
--   4. Rejects ALL ordering.* writes by finance_audit via one central guard trigger — covering
--      both direct PostgREST table DML and the SECURITY DEFINER write RPCs (which bypass RLS).
--   5. Revokes the stray fruitsys / fruitsys_raw SELECT+USAGE that was handed to `authenticated`
--      (defense-in-depth: app users must only ever reach sales via the scoped analytics RPCs;
--      fruitsys is not even in PGRST_DB_SCHEMAS, but the grant was a latent cross-store leak).
--
-- Enum note: Postgres forbids USING a freshly added enum value in the same transaction that adds
-- it. We add the value at the top and NEVER write it as an enum literal in DDL — every comparison
-- uses ordering.my_role()::text = 'finance_audit', so the file applies top-to-bottom in one txn.
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. New role value (idempotent; safe to re-run)
-- ------------------------------------------------------------------------------------------------
alter type ordering.user_role add value if not exists 'finance_audit';

-- ------------------------------------------------------------------------------------------------
-- 2. analytics scope helpers — now double as the role GATE for every dashboard RPC.
--    Every analytics.* dashboard RPC calls scope_restaurants() and/or scope_warehouses() up front,
--    so raising here rejects disallowed roles everywhere in one place. Allowed readers:
--      admin, finance_audit  -> whole group
--      store_manager         -> only its mapped store/warehouse (empty if unmapped -> never group)
--    Everyone else (restaurant_orderer, kitchen_manager, bar_staff, chef, kitchen_staff, driver,
--    and anon/no-role) -> 42501 insufficient_privilege.
-- ------------------------------------------------------------------------------------------------

create or replace function analytics.require_read_access()
returns void language plpgsql stable security definer set search_path = analytics, ordering, public as $$
declare r text := ordering.my_role()::text;
begin
  if r is null or r not in ('admin','finance_audit','store_manager') then
    raise exception 'analytics access denied for role %', coalesce(r,'(none)')
      using errcode = '42501';
  end if;
end $$;

-- group-wide readers see everything included; store_manager is pinned to its own location.
create or replace function analytics.scope_warehouses()
returns int[] language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
begin
  perform analytics.require_read_access();
  if ordering.my_role()::text in ('admin','finance_audit') then
    return array(select fruitsys_warehouse_id from sync_ops.map_locations where include_in_analytics);
  else
    return array(select ml.fruitsys_warehouse_id from sync_ops.map_locations ml
                 where ml.location_id = ordering.my_location() and ml.fruitsys_warehouse_id is not null);
  end if;
end $$;

create or replace function analytics.scope_restaurants()
returns int[] language plpgsql stable security definer set search_path = analytics, sync_ops, ordering, public as $$
begin
  perform analytics.require_read_access();
  if ordering.my_role()::text in ('admin','finance_audit') then
    return array(select fruitsys_restaurant_id from sync_ops.map_restaurants where include_in_analytics);
  else
    return array(select mr.fruitsys_restaurant_id from sync_ops.map_restaurants mr
                 where mr.location_id = ordering.my_location());
  end if;
end $$;

-- is_admin() stays admin-only (drives "expand to all 11 warehouses" etc). finance_audit already
-- gets the full group through the scope arrays above, so every "is_admin() OR x = any(scope)"
-- branch in the dashboard RPCs resolves correctly for it without widening is_admin().

-- ------------------------------------------------------------------------------------------------
-- 3. finance_audit is READ ONLY on ordering.* — one guard trigger on every business write table.
--    Covers direct REST DML (RLS would also deny) AND the SECURITY DEFINER write RPCs that bypass
--    RLS. my_role() reads the live JWT, so it still resolves the real caller inside a definer fn.
--    ETL (fruitsys_sync) and the service-role admin edge function have no profile -> my_role() is
--    null -> guard is a no-op for them. Admins and all current roles are unaffected.
-- ------------------------------------------------------------------------------------------------

create or replace function ordering.guard_readonly_role()
returns trigger language plpgsql security definer set search_path = ordering, public as $$
begin
  if ordering.my_role()::text = any (array['finance_audit']) then
    raise exception 'role % is read-only and may not % ordering.%',
      ordering.my_role()::text, tg_op, tg_table_name using errcode = '42501';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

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
      execute format('drop trigger if exists zz_guard_readonly on ordering.%I', t);
      execute format(
        'create trigger zz_guard_readonly before insert or update or delete on ordering.%I '
        'for each row execute function ordering.guard_readonly_role()', t);
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 4. Lock fruitsys / fruitsys_raw away from app users (defense-in-depth).
--    The scoped analytics RPCs are SECURITY DEFINER (owned by postgres) so they keep full access;
--    fruitsys_sync (ETL) keeps its own grants. Only `authenticated` and `anon` lose direct access.
-- ------------------------------------------------------------------------------------------------
do $$ begin
  revoke select on all tables in schema fruitsys     from authenticated, anon;
  revoke select on all tables in schema fruitsys_raw from authenticated, anon;
  revoke usage  on schema fruitsys, fruitsys_raw      from authenticated, anon;
  -- materialized views live in the REST-exposed analytics schema; keep them owner/ETL only.
  revoke select on all tables in schema analytics     from authenticated, anon;
exception when undefined_object or insufficient_privilege then
  -- some schemas/roles may differ across environments; never fail the migration on a revoke.
  null;
end $$;

-- 5. Make sure the dashboard RPCs stay callable by logged-in users (the in-body gate does the
--    real per-role enforcement). No-op if already granted.
grant execute on function
  analytics.overview(date,date,boolean), analytics.sales_trend(date,date,text,boolean),
  analytics.top_items(date,date,int), analytics.hourly(date,date),
  analytics.purchasing(date,date), analytics.inventory_overview(boolean),
  analytics.dq_list(text), analytics.audit(date), analytics.scope_info()
to authenticated;
