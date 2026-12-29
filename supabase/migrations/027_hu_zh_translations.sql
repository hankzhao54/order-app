-- ================================================================================================
-- 027_hu_zh_translations.sql
-- Chinese (zh) display translations for Hungarian (hu) domain names across FruitSys & Order App.
--
-- Matching & normalization rule (must stay identical in backend & frontend):
--   ordering.normalize_hu_key(s) := regexp_replace(btrim(s), '\s+', ' ', 'g')
--   - Trims leading/trailing whitespace and collapses internal runs of whitespace to one ASCII space.
--   - Preserves original letter case in storage; unique key is (entity_type, source_text_hu).
--   - Frontend normalizes lookup keys with s.trim().replace(/\s+/g, ' '), checking exact match
--     within entity_type first, then case-insensitive fallback within entity_type.
--
-- Security & ownership posture (matches ordering.* conventions):
--   - Applied as supabase_admin (owner of all ordering.* tables on VPS) in a single transaction.
--   - Authenticated users may SELECT; anon has zero access (neither table nor RPC).
--   - Only ACTIVE admins (ordering.profiles.role = 'admin' AND is_active = true) may write or
--     delete, enforced at BOTH RLS and trigger/RPC layers so direct PostgREST table DML and RPC
--     calls by anon, non-admin roles, profile-less users, or deactivated admins are all rejected
--     with SQLSTATE 42501.
--   - On every end-user write, backend unconditionally overwrites updated_by = auth.uid(),
--     updated_at = now(), and is_manual = true; client-supplied audit/lock fields are ignored.
--   - Empty / whitespace-only or >120-char name_zh values are rejected (SQLSTATE 22023 / CHECK).
--   - Clearing a translation is handled explicitly by ordering.delete_hu_zh_translation() (active
--     admin only, logged with previous name_zh to ordering.audit_log), which removes the override
--     so the UI falls back to the Hungarian name and stays fully recoverable by re-editing or
--     re-running the idempotent seed import.
--   - Batch seed imports use ordering.import_hu_zh_translations() or ON CONFLICT ... WHERE
--     is_manual = false so manual admin edits are NEVER overwritten.
--   - Does NOT touch fruitsys.* tables/data or analytics.refresh_all().
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Shared normalization & active-admin helpers
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.normalize_hu_key(p_text text)
returns text
language sql immutable strict
set search_path = pg_catalog
as $$
  select regexp_replace(btrim(p_text), '\s+', ' ', 'g');
$$;

create or replace function ordering.is_active_admin()
returns boolean
language sql stable security definer
set search_path = ordering, public
as $$
  select exists (
    select 1
    from ordering.profiles p
    where p.user_id = auth.uid()
      and p.role = 'admin'::ordering.user_role
      and p.is_active = true
  );
$$;

revoke all on function ordering.normalize_hu_key(text) from public;
grant execute on function ordering.normalize_hu_key(text) to authenticated, service_role;

revoke all on function ordering.is_active_admin() from public;
grant execute on function ordering.is_active_admin() to authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Table: ordering.hu_zh_translations
-- ------------------------------------------------------------------------------------------------
create table if not exists ordering.hu_zh_translations (
  id              bigint generated always as identity primary key,
  entity_type     text not null,
  source_text_hu  text not null,
  name_zh         text not null,
  is_manual       boolean not null default false,
  updated_by      uuid references auth.users(id) on delete set null,
  updated_at      timestamptz not null default now(),
  constraint hu_zh_translations_entity_type_chk
    check (entity_type in ('ingredient', 'product', 'ingredient_group', 'product_category', 'catalog_item')),
  constraint hu_zh_translations_source_len_chk
    check (char_length(source_text_hu) between 1 and 200),
  constraint hu_zh_translations_source_norm_chk
    check (source_text_hu = ordering.normalize_hu_key(source_text_hu)),
  constraint hu_zh_translations_name_zh_len_chk
    check (char_length(btrim(name_zh)) between 1 and 120),
  constraint hu_zh_translations_name_zh_trimmed_chk
    check (name_zh = btrim(name_zh)),
  constraint hu_zh_translations_unique_key
    unique (entity_type, source_text_hu)
);

-- ------------------------------------------------------------------------------------------------
-- 3. Enforcement triggers (normalization, length, active-admin guard, audit/lock coercion)
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.enforce_hu_zh_translation_write()
returns trigger
language plpgsql
set search_path = ordering, public
as $$
declare
  v_caller_uid uuid := auth.uid();
  v_is_end_user boolean := (v_caller_uid is not null) or (current_user in ('authenticated', 'anon'));
begin
  if v_is_end_user then
    if not ordering.is_active_admin() then
      raise exception 'only active admins may modify translations'
        using errcode = '42501';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  if new.source_text_hu is null then
    raise exception 'source_text_hu must not be empty' using errcode = '22023';
  end if;
  new.source_text_hu := ordering.normalize_hu_key(new.source_text_hu);
  if char_length(new.source_text_hu) < 1 or char_length(new.source_text_hu) > 200 then
    raise exception 'source_text_hu length must be between 1 and 200 characters' using errcode = '22023';
  end if;

  if new.name_zh is null then
    raise exception 'name_zh must not be empty' using errcode = '22023';
  end if;
  new.name_zh := btrim(new.name_zh);
  if char_length(new.name_zh) < 1 then
    raise exception 'name_zh must not be empty' using errcode = '22023';
  end if;
  if char_length(new.name_zh) > 120 then
    raise exception 'name_zh must be at most 120 characters' using errcode = '22023';
  end if;

  new.updated_at := now();

  -- End-user writes always lock the row as manual and record the real caller from JWT.
  if v_is_end_user then
    new.is_manual := true;
    new.updated_by := v_caller_uid;
  end if;

  return new;
end $$;

revoke all on function ordering.enforce_hu_zh_translation_write() from public, anon, authenticated;

create or replace function ordering.guard_hu_zh_translation_stmt()
returns trigger
language plpgsql
set search_path = ordering, public
as $$
declare
  v_is_end_user boolean := (auth.uid() is not null) or (current_user in ('authenticated', 'anon'));
begin
  if v_is_end_user and not ordering.is_active_admin() then
    raise exception 'only active admins may modify translations'
      using errcode = '42501';
  end if;
  return null;
end $$;

revoke all on function ordering.guard_hu_zh_translation_stmt() from public, anon, authenticated;

drop trigger if exists aa_guard_hu_zh_stmt on ordering.hu_zh_translations;
create trigger aa_guard_hu_zh_stmt
  before insert or update or delete on ordering.hu_zh_translations
  for each statement execute function ordering.guard_hu_zh_translation_stmt();

drop trigger if exists aa_enforce_hu_zh_write on ordering.hu_zh_translations;
create trigger aa_enforce_hu_zh_write
  before insert or update or delete on ordering.hu_zh_translations
  for each row execute function ordering.enforce_hu_zh_translation_write();

-- Attach existing ordering write-guard triggers (013 finance_audit read-only + 014 no-profile guard)
do $$
begin
  if to_regprocedure('ordering.guard_readonly_role()') is not null then
    drop trigger if exists zz_guard_readonly on ordering.hu_zh_translations;
    create trigger zz_guard_readonly
      before insert or update or delete on ordering.hu_zh_translations
      for each row execute function ordering.guard_readonly_role();
  end if;
  if to_regprocedure('ordering.guard_app_member()') is not null then
    drop trigger if exists zz_guard_member on ordering.hu_zh_translations;
    create trigger zz_guard_member
      before insert or update or delete on ordering.hu_zh_translations
      for each row execute function ordering.guard_app_member();
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 4. RLS & Grants
-- ------------------------------------------------------------------------------------------------
alter table ordering.hu_zh_translations enable row level security;

drop policy if exists hu_zh_read on ordering.hu_zh_translations;
create policy hu_zh_read on ordering.hu_zh_translations
  for select
  to authenticated
  using (auth.role() = 'authenticated');

drop policy if exists hu_zh_admin_insert on ordering.hu_zh_translations;
create policy hu_zh_admin_insert on ordering.hu_zh_translations
  for insert
  to authenticated
  with check (ordering.is_active_admin());

drop policy if exists hu_zh_admin_update on ordering.hu_zh_translations;
create policy hu_zh_admin_update on ordering.hu_zh_translations
  for update
  to authenticated
  using (ordering.is_active_admin())
  with check (ordering.is_active_admin());

drop policy if exists hu_zh_admin_delete on ordering.hu_zh_translations;
create policy hu_zh_admin_delete on ordering.hu_zh_translations
  for delete
  to authenticated
  using (ordering.is_active_admin());

revoke all on ordering.hu_zh_translations from public, anon;
grant select, insert, update, delete on ordering.hu_zh_translations to authenticated;
grant all on ordering.hu_zh_translations to service_role;
grant usage, select on sequence ordering.hu_zh_translations_id_seq to authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 5. Backend RPCs for admin upsert / delete and idempotent backend batch import
-- ------------------------------------------------------------------------------------------------
create or replace function ordering.upsert_hu_zh_translation(
  p_entity_type    text,
  p_source_text_hu text,
  p_name_zh        text
)
returns ordering.hu_zh_translations
language plpgsql security definer
set search_path = ordering, public
as $$
declare
  v_uid   uuid := auth.uid();
  v_src   text;
  v_zh    text;
  v_old   text;
  v_actor text;
  v_row   ordering.hu_zh_translations;
begin
  if not ordering.is_active_admin() then
    raise exception 'only active admins may edit translations'
      using errcode = '42501';
  end if;

  if p_entity_type is null
     or p_entity_type not in ('ingredient', 'product', 'ingredient_group', 'product_category', 'catalog_item') then
    raise exception 'invalid entity_type: %', coalesce(p_entity_type, '(null)')
      using errcode = '22023';
  end if;

  v_src := ordering.normalize_hu_key(coalesce(p_source_text_hu, ''));
  if char_length(v_src) < 1 or char_length(v_src) > 200 then
    raise exception 'source_text_hu length must be between 1 and 200 characters'
      using errcode = '22023';
  end if;

  v_zh := btrim(coalesce(p_name_zh, ''));
  if char_length(v_zh) < 1 then
    raise exception 'name_zh must not be empty'
      using errcode = '22023';
  end if;
  if char_length(v_zh) > 120 then
    raise exception 'name_zh must be at most 120 characters'
      using errcode = '22023';
  end if;

  select name_zh into v_old
  from ordering.hu_zh_translations
  where entity_type = p_entity_type
    and source_text_hu = v_src;

  insert into ordering.hu_zh_translations (
    entity_type, source_text_hu, name_zh, is_manual, updated_by, updated_at
  )
  values (
    p_entity_type, v_src, v_zh, true, v_uid, now()
  )
  on conflict (entity_type, source_text_hu) do update
    set name_zh    = excluded.name_zh,
        is_manual  = true,
        updated_by = v_uid,
        updated_at = now()
  returning * into v_row;

  select full_name into v_actor from ordering.profiles where user_id = v_uid;
  insert into ordering.audit_log (actor_id, actor_name, action, target, detail)
  values (
    v_uid,
    v_actor,
    'translation.upsert',
    p_entity_type || ':' || v_src,
    jsonb_build_object('entity_type', p_entity_type, 'source_text_hu', v_src, 'old_name_zh', v_old, 'name_zh', v_zh)
  );

  return v_row;
end $$;

create or replace function ordering.delete_hu_zh_translation(
  p_entity_type    text,
  p_source_text_hu text
)
returns boolean
language plpgsql security definer
set search_path = ordering, public
as $$
declare
  v_uid   uuid := auth.uid();
  v_src   text;
  v_old   text;
  v_actor text;
begin
  if not ordering.is_active_admin() then
    raise exception 'only active admins may delete translations'
      using errcode = '42501';
  end if;

  if p_entity_type is null
     or p_entity_type not in ('ingredient', 'product', 'ingredient_group', 'product_category', 'catalog_item') then
    raise exception 'invalid entity_type: %', coalesce(p_entity_type, '(null)')
      using errcode = '22023';
  end if;

  v_src := ordering.normalize_hu_key(coalesce(p_source_text_hu, ''));
  if char_length(v_src) < 1 then
    return false;
  end if;

  delete from ordering.hu_zh_translations
  where entity_type = p_entity_type
    and source_text_hu = v_src
  returning name_zh into v_old;

  if v_old is null then
    return false;
  end if;

  select full_name into v_actor from ordering.profiles where user_id = v_uid;
  insert into ordering.audit_log (actor_id, actor_name, action, target, detail)
  values (
    v_uid,
    v_actor,
    'translation.delete',
    p_entity_type || ':' || v_src,
    jsonb_build_object('entity_type', p_entity_type, 'source_text_hu', v_src, 'old_name_zh', v_old)
  );

  return true;
end $$;

-- Idempotent batch import helper (DB owner / service_role only; NEVER overwrites is_manual = true)
create or replace function ordering.import_hu_zh_translations(p_rows jsonb)
returns table (inserted_count int, updated_count int, skipped_manual_count int)
language plpgsql
set search_path = ordering, public
as $$
declare
  v_ins int := 0;
  v_upd int := 0;
  v_skp int := 0;
begin
  with incoming as (
    select distinct on (r.entity_type, ordering.normalize_hu_key(r.source_text_hu))
      r.entity_type,
      ordering.normalize_hu_key(r.source_text_hu) as source_text_hu,
      btrim(r.name_zh) as name_zh
    from jsonb_to_recordset(p_rows) as r(entity_type text, source_text_hu text, name_zh text)
    where r.entity_type in ('ingredient', 'product', 'ingredient_group', 'product_category', 'catalog_item')
      and nullif(ordering.normalize_hu_key(coalesce(r.source_text_hu, '')), '') is not null
      and nullif(btrim(coalesce(r.name_zh, '')), '') is not null
  ),
  skipped as (
    select count(*)::int as cnt
    from incoming inc
    join ordering.hu_zh_translations cur
      on cur.entity_type = inc.entity_type
     and cur.source_text_hu = inc.source_text_hu
    where cur.is_manual = true
  ),
  upserted as (
    insert into ordering.hu_zh_translations (
      entity_type, source_text_hu, name_zh, is_manual, updated_by, updated_at
    )
    select entity_type, source_text_hu, name_zh, false, null, now()
    from incoming
    on conflict (entity_type, source_text_hu) do update
      set name_zh    = excluded.name_zh,
          updated_at = now()
      where ordering.hu_zh_translations.is_manual = false
        and ordering.hu_zh_translations.name_zh is distinct from excluded.name_zh
    returning (xmax = 0) as was_insert
  )
  select
    count(*) filter (where was_insert)::int,
    count(*) filter (where not was_insert)::int,
    (select cnt from skipped)
  into v_ins, v_upd, v_skp
  from upserted;

  return query select coalesce(v_ins, 0), coalesce(v_upd, 0), coalesce(v_skp, 0);
end $$;

revoke all on function ordering.upsert_hu_zh_translation(text, text, text) from public, anon;
grant execute on function ordering.upsert_hu_zh_translation(text, text, text) to authenticated, service_role;

revoke all on function ordering.delete_hu_zh_translation(text, text) from public, anon;
grant execute on function ordering.delete_hu_zh_translation(text, text) to authenticated, service_role;

revoke all on function ordering.import_hu_zh_translations(jsonb) from public, anon, authenticated;
grant execute on function ordering.import_hu_zh_translations(jsonb) to service_role;

-- Reload PostgREST schema cache so table and RPCs are immediately reachable.
notify pgrst, 'reload schema';
