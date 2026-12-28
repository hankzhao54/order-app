-- 015: recipe-images Storage RLS policies
-- ================================================================================================
-- WHY: the `recipe-images` bucket has row-level security ENABLED on storage.objects but NO policy,
-- so every authenticated upload/read/update/delete against storage.objects is denied (HTTP 403) —
-- nobody can add or change a recipe photo. (Public *read* of the images keeps working because the
-- bucket is public and the public object route bypasses RLS; only the authenticated storage API is
-- blocked.) This migration adds the minimal policy set so ONLY recipe editors can manage objects in
-- this ONE bucket, and leaves every other bucket / role / anonymous caller denied.
--
-- WHO: exactly {admin, kitchen_manager, chef} — the same set the app already lets edit recipes and
-- that already sees the upload UI (capability `recipes.edit`). We reuse the single source of truth
-- `ordering.can_edit_recipes()` (SECURITY DEFINER; returns false for every other role, for accounts
-- with no profile, and — since it reads auth.uid() — for anonymous callers). `authenticated` already
-- has EXECUTE on it and USAGE on schema `ordering`, so the policy resolves at query time.
--
-- SCOPE / least privilege:
--   * only storage.objects rows WHERE bucket_id = 'recipe-images'
--   * only the `authenticated` Postgres role (anon is never granted anything here)
--   * SELECT + INSERT + UPDATE + DELETE — the full manage lifecycle (upload, replace, remove) for
--     the three editor roles; the live app only INSERTs (upsert:false, fresh random path), but the
--     bucket is a recipe-editor workspace so the other three verbs are granted to the same set.
--
-- NOTES:
--   * Idempotent / re-runnable: each policy is DROPped IF EXISTS before CREATE.
--   * storage.objects is owned by supabase_storage_admin; this file is applied by the superuser
--     `supabase_admin` (how every migration here runs), which may create policies on it.
--   * Touches NO business data, NO existing objects, NO ordering.* function. Does not change the
--     bucket row (public flag / size / mime limits are left exactly as found).
--   * Rollback: see the commented block at the bottom of this file.
-- ================================================================================================

begin;

set local lock_timeout = '5s';

-- storage.objects already has RLS enabled in production; assert-safe no-op if re-run on a fresh DB.
alter table storage.objects enable row level security;

drop policy if exists "recipe_images_editor_select" on storage.objects;
drop policy if exists "recipe_images_editor_insert" on storage.objects;
drop policy if exists "recipe_images_editor_update" on storage.objects;
drop policy if exists "recipe_images_editor_delete" on storage.objects;

-- SELECT: editors may list/read objects through the authenticated Storage API (public viewing of
-- the images themselves is unaffected — that goes through the public object route, not this policy).
create policy "recipe_images_editor_select" on storage.objects
  for select to authenticated
  using (bucket_id = 'recipe-images' and ordering.can_edit_recipes());

-- INSERT: the actual upload. This is the one the live app uses.
create policy "recipe_images_editor_insert" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'recipe-images' and ordering.can_edit_recipes());

-- UPDATE: replace/overwrite (upsert) an existing object.
create policy "recipe_images_editor_update" on storage.objects
  for update to authenticated
  using (bucket_id = 'recipe-images' and ordering.can_edit_recipes())
  with check (bucket_id = 'recipe-images' and ordering.can_edit_recipes());

-- DELETE: remove an object.
create policy "recipe_images_editor_delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'recipe-images' and ordering.can_edit_recipes());

commit;

-- ================================================================================================
-- ROLLBACK (run as supabase_admin to fully revert this migration):
--
-- begin;
-- set local lock_timeout = '5s';
-- drop policy if exists "recipe_images_editor_select" on storage.objects;
-- drop policy if exists "recipe_images_editor_insert" on storage.objects;
-- drop policy if exists "recipe_images_editor_update" on storage.objects;
-- drop policy if exists "recipe_images_editor_delete" on storage.objects;
-- commit;
--
-- (Dropping all four policies returns storage.objects to "RLS on, no policy" = uploads denied
-- again, i.e. the exact pre-015 state. RLS itself is left enabled, as it was before this migration.)
-- ================================================================================================
