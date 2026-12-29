-- ================================================================================================
-- Tests for migration 027_hu_zh_translations.sql
--
-- Runs inside BEGIN ... ROLLBACK — nothing persists.
-- Verifies:
--   T1: Schema, normalization rule, empty / overlong / invalid entity_type rejection.
--   T2: Every non-admin role (all 8), inactive admin, profile-less user, and anon are REJECTED
--       on direct table INSERT/UPDATE/DELETE and on upsert/delete RPCs (SQLSTATE 42501);
--       anon is also denied SELECT; authenticated roles can SELECT; import RPC locked down.
--   T3: Active admin upsert & delete succeed, lock is_manual = true, record audit_log, and
--       backend trigger prevents spoofing is_manual / updated_by / updated_at on direct DML.
--   T4: Idempotent re-import adds new rows, updates is_manual = false rows, and NEVER overwrites
--       is_manual = true rows.
-- ================================================================================================

begin;
set local client_min_messages = notice;

create temp table _t027_res(case_name text, outcome text, detail text) on commit drop;
grant insert, select on _t027_res to public;

create function pg_temp.expect_denied(p_name text, p_sql text) returns void language plpgsql as $$
declare
  v_st  text;
  v_msg text;
begin
  begin
    execute p_sql;
    insert into _t027_res values (p_name, 'BREACH', 'succeeded unexpectedly');
  exception when others then
    v_st := SQLSTATE;
    v_msg := SQLERRM;
    if v_st = '42501' then
      insert into _t027_res values (p_name, 'ok', v_st || ': ' || left(v_msg, 80));
    else
      insert into _t027_res values (p_name, 'WRONG_ERR', v_st || ': ' || left(v_msg, 80));
    end if;
  end;
end $$;

create function pg_temp.expect_err(p_name text, p_sql text, p_codes text[]) returns void language plpgsql as $$
declare
  v_st  text;
  v_msg text;
begin
  begin
    execute p_sql;
    insert into _t027_res values (p_name, 'BREACH', 'succeeded unexpectedly');
  exception when others then
    v_st := SQLSTATE;
    v_msg := SQLERRM;
    if v_st = any(p_codes) then
      insert into _t027_res values (p_name, 'ok', v_st || ': ' || left(v_msg, 80));
    else
      insert into _t027_res values (p_name, 'WRONG_ERR', v_st || ': ' || left(v_msg, 80));
    end if;
  end;
end $$;

create function pg_temp.as_auth(p_uid uuid) returns void language sql as $$
  select set_config('request.jwt.claim.sub', coalesce(p_uid::text, ''), true),
         set_config('request.jwt.claim.role', 'authenticated', true),
         set_config('request.jwt.claims', jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
$$;

create function pg_temp.as_anon() returns void language sql as $$
  select set_config('request.jwt.claim.sub', '', true),
         set_config('request.jwt.claim.role', 'anon', true),
         set_config('request.jwt.claims', jsonb_build_object('role', 'anon')::text, true);
$$;

do $body$
declare
  u_admin          uuid := gen_random_uuid();
  u_inactive_admin uuid := gen_random_uuid();
  u_ghost          uuid := gen_random_uuid();
  u_role           uuid;
  v_loc            uuid;
  v_r              text;
  v_non_admins     text[] := array[
    'restaurant_orderer', 'store_manager', 'bar_staff', 'kitchen_manager',
    'chef', 'kitchen_staff', 'driver', 'finance_audit'
  ];
  v_row            ordering.hu_zh_translations;
  v_cnt            int;
  v_ins            int;
  v_upd            int;
  v_skp            int;
  v_deleted        boolean;
  v_audit_cnt      int;
  v_breach         record;
begin
  -- Verify function privileges before user tests
  assert not has_function_privilege('anon', 'ordering.upsert_hu_zh_translation(text,text,text)', 'execute'), 'anon must not execute upsert';
  assert not has_function_privilege('anon', 'ordering.delete_hu_zh_translation(text,text)', 'execute'), 'anon must not execute delete';
  assert not has_function_privilege('anon', 'ordering.import_hu_zh_translations(jsonb)', 'execute'), 'anon must not execute import';
  assert not has_function_privilege('authenticated', 'ordering.import_hu_zh_translations(jsonb)', 'execute'), 'authenticated must not execute import';
  assert not has_table_privilege('anon', 'ordering.hu_zh_translations', 'select'), 'anon must not select table';
  assert not has_table_privilege('anon', 'ordering.hu_zh_translations', 'insert'), 'anon must not insert table';
  assert not has_table_privilege('anon', 'ordering.hu_zh_translations', 'update'), 'anon must not update table';
  assert not has_table_privilege('anon', 'ordering.hu_zh_translations', 'delete'), 'anon must not delete table';

  -- Normalize helper check
  assert ordering.normalize_hu_key('  Garnéla   pucolt' || E'\t' || '26/30  ') = 'Garnéla pucolt 26/30',
    'normalize_hu_key must trim and collapse whitespace';

  -- Seed a test location and test users
  select id into v_loc from ordering.locations where is_active order by created_at limit 1;
  if v_loc is null then
    insert into ordering.locations (code, name_en, is_central) values ('T027', 'Test Store', false) returning id into v_loc;
  end if;

  insert into auth.users (id, email) values
    (u_admin, 't027-admin@test.local'),
    (u_inactive_admin, 't027-inactive-admin@test.local'),
    (u_ghost, 't027-ghost@test.local');

  insert into ordering.profiles (user_id, role, location_id, full_name, is_active) values
    (u_admin, 'admin', null, 'T027 Active Admin', true),
    (u_inactive_admin, 'admin', null, 'T027 Inactive Admin', false);

  -- Insert a baseline auto-translated test row as DB owner (backend)
  insert into ordering.hu_zh_translations (entity_type, source_text_hu, name_zh, is_manual)
  values ('ingredient', '__T027_BASE__', '初始自动译名', false);

  -- ==============================================================================================
  -- T2a: anon denied on SELECT, INSERT, UPDATE, DELETE, upsert RPC, delete RPC
  -- ==============================================================================================
  perform pg_temp.as_anon();
  execute 'set local role anon';
  perform pg_temp.expect_denied('anon:select', 'select count(*) from ordering.hu_zh_translations');
  perform pg_temp.expect_denied('anon:insert', $$insert into ordering.hu_zh_translations(entity_type,source_text_hu,name_zh) values('ingredient','__T027_ANON__','匿名')$$);
  perform pg_temp.expect_denied('anon:update', $$update ordering.hu_zh_translations set name_zh='改' where source_text_hu='__T027_BASE__'$$);
  perform pg_temp.expect_denied('anon:delete', $$delete from ordering.hu_zh_translations where source_text_hu='__T027_BASE__'$$);
  perform pg_temp.expect_denied('anon:rpc_upsert', $$select ordering.upsert_hu_zh_translation('ingredient','__T027_ANON__','匿名')$$);
  perform pg_temp.expect_denied('anon:rpc_delete', $$select ordering.delete_hu_zh_translation('ingredient','__T027_BASE__')$$);
  execute 'reset role';

  -- ==============================================================================================
  -- T2b: All 8 non-admin roles CAN read, but are REJECTED on direct DML & RPC writes/deletes
  -- ==============================================================================================
  foreach v_r in array v_non_admins loop
    u_role := gen_random_uuid();
    insert into auth.users (id, email) values (u_role, 't027-' || v_r || '@test.local');
    insert into ordering.profiles (user_id, role, location_id, full_name, is_active)
    values (u_role, v_r::ordering.user_role, v_loc, 'T027 ' || v_r, true);

    perform pg_temp.as_auth(u_role);
    execute 'set local role authenticated';

    -- Read must succeed
    select count(*) into v_cnt from ordering.hu_zh_translations where source_text_hu = '__T027_BASE__';
    assert v_cnt = 1, format('role %s must be able to read translations', v_r);

    -- Direct DML & RPC writes must all be denied with 42501
    perform pg_temp.expect_denied(v_r || ':insert', $$insert into ordering.hu_zh_translations(entity_type,source_text_hu,name_zh) values('ingredient','__T027_X__','非法')$$);
    perform pg_temp.expect_denied(v_r || ':update', $$update ordering.hu_zh_translations set name_zh='非法改' where source_text_hu='__T027_BASE__'$$);
    perform pg_temp.expect_denied(v_r || ':delete', $$delete from ordering.hu_zh_translations where source_text_hu='__T027_BASE__'$$);
    perform pg_temp.expect_denied(v_r || ':rpc_upsert', $$select ordering.upsert_hu_zh_translation('ingredient','__T027_BASE__','非法改')$$);
    perform pg_temp.expect_denied(v_r || ':rpc_delete', $$select ordering.delete_hu_zh_translation('ingredient','__T027_BASE__')$$);
    execute 'reset role';
  end loop;

  -- ==============================================================================================
  -- T2c: Inactive admin & profile-less authenticated user REJECTED
  -- ==============================================================================================
  perform pg_temp.as_auth(u_inactive_admin);
  execute 'set local role authenticated';
  perform pg_temp.expect_denied('inactive_admin:insert', $$insert into ordering.hu_zh_translations(entity_type,source_text_hu,name_zh) values('ingredient','__T027_IA__','禁用管理员')$$);
  perform pg_temp.expect_denied('inactive_admin:rpc_upsert', $$select ordering.upsert_hu_zh_translation('ingredient','__T027_BASE__','禁用管理员')$$);
  perform pg_temp.expect_denied('inactive_admin:rpc_delete', $$select ordering.delete_hu_zh_translation('ingredient','__T027_BASE__')$$);
  execute 'reset role';

  perform pg_temp.as_auth(u_ghost);
  execute 'set local role authenticated';
  perform pg_temp.expect_denied('ghost:insert', $$insert into ordering.hu_zh_translations(entity_type,source_text_hu,name_zh) values('ingredient','__T027_GH__','无档案')$$);
  perform pg_temp.expect_denied('ghost:rpc_upsert', $$select ordering.upsert_hu_zh_translation('ingredient','__T027_BASE__','无档案')$$);
  perform pg_temp.expect_denied('ghost:rpc_delete', $$select ordering.delete_hu_zh_translation('ingredient','__T027_BASE__')$$);
  execute 'reset role';

  -- Confirm baseline row was completely untouched by all attackers
  select * into v_row from ordering.hu_zh_translations where source_text_hu = '__T027_BASE__';
  assert v_row.name_zh = '初始自动译名' and v_row.is_manual = false, 'baseline row must remain untouched after denied writes';

  -- ==============================================================================================
  -- T1 & T3: Active admin validation, upsert, lock, anti-spoofing, and delete
  -- ==============================================================================================
  perform pg_temp.as_auth(u_admin);
  execute 'set local role authenticated';

  -- Validation rejections
  perform pg_temp.expect_err('admin:empty_zh', $$select ordering.upsert_hu_zh_translation('ingredient','__T027_BASE__','   ')$$, array['22023','23514']);
  perform pg_temp.expect_err('admin:long_zh',  $$select ordering.upsert_hu_zh_translation('ingredient','__T027_BASE__',repeat('中',121))$$, array['22023','23514']);
  perform pg_temp.expect_err('admin:bad_type', $$select ordering.upsert_hu_zh_translation('invalid_type','__T027_BASE__','有效')$$, array['22023','23514']);

  -- Valid upsert with extra spaces in source & target
  v_row := ordering.upsert_hu_zh_translation('ingredient', '  __T027_BASE__  ', '  人工修改译名  ');
  assert v_row.source_text_hu = '__T027_BASE__', 'source_text_hu must be normalized';
  assert v_row.name_zh = '人工修改译名', 'name_zh must be trimmed';
  assert v_row.is_manual = true, 'admin upsert must lock is_manual = true';
  assert v_row.updated_by = u_admin, 'admin upsert must record updated_by = auth.uid()';
  assert v_row.updated_at >= now() - interval '1 minute', 'admin upsert must refresh updated_at';

  -- Direct DML anti-spoofing: admin attempts to set is_manual=false, wrong updated_by, old updated_at
  update ordering.hu_zh_translations
     set name_zh    = '直接修改译名',
         is_manual  = false,
         updated_by = u_inactive_admin,
         updated_at = '2000-01-01T00:00:00Z'::timestamptz
   where entity_type = 'ingredient' and source_text_hu = '__T027_BASE__'
  returning * into v_row;

  assert v_row.name_zh = '直接修改译名', 'direct admin update must apply name_zh';
  assert v_row.is_manual = true, 'trigger must force is_manual = true on end-user DML';
  assert v_row.updated_by = u_admin, 'trigger must force updated_by = auth.uid() on end-user DML';
  assert v_row.updated_at >= now() - interval '1 minute', 'trigger must force updated_at = now()';

  -- Delete RPC & recoverability
  v_deleted := ordering.delete_hu_zh_translation('ingredient', '  __T027_BASE__ ');
  assert v_deleted = true, 'admin delete must return true for existing row';
  v_deleted := ordering.delete_hu_zh_translation('ingredient', '__T027_BASE__');
  assert v_deleted = false, 'second delete must return false';

  -- Re-create locked manual row for T4
  v_row := ordering.upsert_hu_zh_translation('ingredient', '__T027_MANUAL__', '老板锁定译名');
  assert v_row.is_manual = true, 'manual row created';

  execute 'reset role';

  -- Verify audit_log captured upsert & delete
  select count(*) into v_audit_cnt from ordering.audit_log
   where actor_id = u_admin and action in ('translation.upsert', 'translation.delete');
  assert v_audit_cnt >= 3, format('expected >= 3 audit_log entries, got %s', v_audit_cnt);

  -- ==============================================================================================
  -- T4: Idempotent re-import NEVER overwrites is_manual = true, DOES update is_manual = false
  -- ==============================================================================================
  -- Clear JWT context to simulate backend/migration import
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claims', '', true);

  insert into ordering.hu_zh_translations (entity_type, source_text_hu, name_zh, is_manual)
  values ('ingredient', '__T027_AUTO__', '旧自动译名', false);

  select inserted_count, updated_count, skipped_manual_count
    into v_ins, v_upd, v_skp
  from ordering.import_hu_zh_translations(jsonb_build_array(
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_NEW__',    'name_zh', '新增译名'),
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_AUTO__',   'name_zh', '更新自动译名'),
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_MANUAL__', 'name_zh', '试图覆盖老板译名')
  ));

  assert v_ins = 1 and v_upd = 1 and v_skp = 1,
    format('import counts expected (1,1,1), got (%s,%s,%s)', v_ins, v_upd, v_skp);

  select * into v_row from ordering.hu_zh_translations where source_text_hu = '__T027_NEW__';
  assert v_row.name_zh = '新增译名' and v_row.is_manual = false, 'new row must be inserted with is_manual=false';

  select * into v_row from ordering.hu_zh_translations where source_text_hu = '__T027_AUTO__';
  assert v_row.name_zh = '更新自动译名' and v_row.is_manual = false, 'auto row must be updated and stay is_manual=false';

  select * into v_row from ordering.hu_zh_translations where source_text_hu = '__T027_MANUAL__';
  assert v_row.name_zh = '老板锁定译名' and v_row.is_manual = true and v_row.updated_by = u_admin,
    'manual row MUST NOT be overwritten by re-import';

  -- Re-run identical import: must be a 0-change no-op
  select inserted_count, updated_count, skipped_manual_count
    into v_ins, v_upd, v_skp
  from ordering.import_hu_zh_translations(jsonb_build_array(
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_NEW__',    'name_zh', '新增译名'),
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_AUTO__',   'name_zh', '更新自动译名'),
    jsonb_build_object('entity_type', 'ingredient', 'source_text_hu', '__T027_MANUAL__', 'name_zh', '试图覆盖老板译名')
  ));
  assert v_ins = 0 and v_upd = 0 and v_skp = 1,
    format('idempotent re-import expected (0,0,1), got (%s,%s,%s)', v_ins, v_upd, v_skp);

  -- Check that zero expectation failures occurred
  for v_breach in select * from _t027_res where outcome <> 'ok' loop
    raise exception 'T027 FAIL [%]: % — %', v_breach.case_name, v_breach.outcome, v_breach.detail;
  end loop;

  select count(*) into v_cnt from _t027_res where outcome = 'ok';
  raise notice 'ALL 027 TESTS PASSED (% negative-assertion cases verified + positive & idempotency checks)', v_cnt;
end $body$;

rollback;
