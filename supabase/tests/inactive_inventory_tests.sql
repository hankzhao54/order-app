-- Integration tests for migration 018 (inactive-inventory classification). Rolled back at the end.
-- Covers: 89/90-day boundary on the Budapest calendar; every kind of change restores "active"
-- (incl. a same-quantity stocktake that writes no stock_move); a pure updated_at/sync bump does NOT
-- restore; threshold change takes effect and non-admin writes are rejected (RLS) + value validated;
-- per-role visibility is unchanged (store user pinned to own site, kitchen_staff sees no valuation);
-- stocktake "zero uncounted" protects hidden-inactive lines server-side (regular + kitchen_staff);
-- fruitsys totals reconcile (only asserted when snapshot data is present).
begin;

do $body$
declare
  u_admin uuid := gen_random_uuid();
  u_a     uuid := gen_random_uuid();
  u_b     uuid := gen_random_uuid();
  u_ks    uuid := gen_random_uuid();
  loc_c uuid; loc_a uuid; loc_b uuid;
  it_old uuid; it_new uuid; it_b89 uuid; it_b90 uuid; it_norec uuid; it_same uuid; it_ks uuid;
  ip_old uuid; ip_norec uuid; ip_active uuid;
  kp_old uuid; kp_active uuid;
  v_td date := (now() at time zone 'Europe/Budapest')::date;
  st uuid; j jsonb; ok boolean; r record;
begin
  -- ---------- base data (no JWT set => 013/014 write guards are a no-op for this backend session)
  insert into auth.users (id, email) values
    (u_admin,'ia-admin@x'), (u_a,'ia-a@x'), (u_b,'ia-b@x'), (u_ks,'ia-ks@x');
  insert into ordering.locations (code, name_en, is_central, is_active) values
    ('IC','IA Central', true,  true) returning id into loc_c;
  insert into ordering.locations (code, name_en, is_central, is_active) values
    ('IA','IA Store A', false, true) returning id into loc_a;
  insert into ordering.locations (code, name_en, is_central, is_active) values
    ('IB','IA Store B', false, true) returning id into loc_b;
  insert into ordering.profiles (user_id, role, location_id, full_name) values
    (u_admin,'admin',         null,  'IA Boss'),
    (u_a,    'store_manager', loc_a, 'IA Anna'),
    (u_b,    'store_manager', loc_b, 'IA Bela'),
    (u_ks,   'kitchen_staff', loc_c, 'IA Kati');

  -- kitchen_stock / kitchen_stocktake_lines pick "the" central (oldest active is_central location).
  -- In a restored DB a real central already exists, so (within this rolled-back txn only) make our
  -- synthetic loc_c the single active central, giving the kitchen RPCs a clean, known universe.
  update ordering.locations set is_active = false where is_central and id <> loc_c;

  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA Old','ingredient','g')      returning id into it_old;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA New','ingredient','g')      returning id into it_new;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA B89','ingredient','g')      returning id into it_b89;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA B90','ingredient','g')      returning id into it_b90;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA NoRec','ingredient','g')    returning id into it_norec;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA Same','ingredient','g')     returning id into it_same;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA KS','ingredient','g')       returning id into it_ks;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA P Old','ingredient','g')    returning id into ip_old;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA P NoRec','ingredient','g')  returning id into ip_norec;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA P Active','ingredient','g') returning id into ip_active;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA KP Old','ingredient','g')   returning id into kp_old;
  insert into ordering.catalog_items (name_en, kind, stock_unit) values
    ('IA KP Active','ingredient','g')returning id into kp_active;

  -- location_stock rows (the universe stock_activity / kitchen_stock scan)
  insert into ordering.location_stock (location_id, catalog_item_id, qty) values
    (loc_a, it_old, 10), (loc_a, it_new, 10), (loc_a, it_b89, 10), (loc_a, it_b90, 10),
    (loc_a, it_norec, 10), (loc_a, it_same, 10),
    (loc_c, it_ks, 10),
    (loc_b, ip_old, 5), (loc_b, ip_norec, 7), (loc_b, ip_active, 3),
    (loc_c, kp_old, 5), (loc_c, kp_active, 3);

  -- ordering stock is batch-based: set_total_fifo derives the current qty from stock_batches (not
  -- location_stock), so the stocktake-protection items need matching batches to be zeroable. Batches
  -- carry NO activity signal (_last_stock_change reads stock_moves + stocktake counts only), so
  -- ip_norec stays undeterminable despite having a batch.
  insert into ordering.stock_batches (location_id, catalog_item_id, qty) values
    (loc_b, ip_old, 5), (loc_b, ip_norec, 7), (loc_b, ip_active, 3),
    (loc_c, kp_old, 5), (loc_c, kp_active, 3);

  -- backdated movements. Noon Budapest N days ago => (v_td - N) is the Budapest calendar day exactly.
  insert into ordering.stock_moves (catalog_item_id, delta, reason, location_id, created_at) values
    (it_old,  10,'opening', loc_a, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (it_new,  10,'opening', loc_a, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (it_same, 10,'opening', loc_a, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (it_b89,  10,'opening', loc_a, ((v_td-89)::timestamp  + time '12:00') at time zone 'Europe/Budapest'),
    (it_b90,  10,'opening', loc_a, ((v_td-90)::timestamp  + time '12:00') at time zone 'Europe/Budapest'),
    (it_ks,   10,'opening', loc_c, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (ip_old,   5,'opening', loc_b, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (ip_active,3,'opening', loc_b, now()),
    (kp_old,   5,'opening', loc_c, ((v_td-120)::timestamp + time '12:00') at time zone 'Europe/Budapest'),
    (kp_active,3,'opening', loc_c, now());
  -- it_norec / ip_norec: deliberately NO movement (undeterminable).

  ------------------------------------------------------------------------------------------------
  -- IA1  89/90-day boundary (default threshold 90, Budapest calendar), as admin.
  ------------------------------------------------------------------------------------------------
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_b90;
  assert r.is_inactive and r.days_inactive = 90, 'IA1 90d must be inactive, got '||coalesce(r.days_inactive::text,'null');
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_b89;
  assert (not r.is_inactive) and r.days_inactive = 89, 'IA1 89d must be active, got '||coalesce(r.days_inactive::text,'null');

  ------------------------------------------------------------------------------------------------
  -- IA2  no movement record => undeterminable (visible, not treated as "old").
  ------------------------------------------------------------------------------------------------
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_norec;
  assert (not r.determinable) and (not r.is_inactive) and r.days_inactive is null, 'IA2 norec undeterminable';

  ------------------------------------------------------------------------------------------------
  -- IA3  every kind of change restores active.
  --   (a) a fresh stock_move; (b) a same-quantity stocktake count (writes NO stock_move).
  ------------------------------------------------------------------------------------------------
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_new;
  assert r.is_inactive, 'IA3 precondition: it_new starts inactive';
  insert into ordering.stock_moves (catalog_item_id, delta, reason, location_id)
    values (it_new, 1, 'purchase', loc_a);
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_new;
  assert (not r.is_inactive) and r.days_inactive = 0, 'IA3a new move restores active';

  -- same-qty stocktake on it_same: count equal to book => set_total_fifo writes no move, but the
  -- count timestamp still counts as activity.
  perform set_config('request.jwt.claim.sub', u_a::text, true);
  st := ordering.stocktake_start(loc_a, 'IA same-qty');
  perform ordering.stocktake_count(st, it_same, 10);   -- 10 == current book qty
  assert not exists (select 1 from ordering.stock_moves where catalog_item_id = it_same
                     and created_at > (v_td-1)::date), 'IA3b same-qty count must not write a stock_move yet';
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_same;
  assert not r.is_inactive, 'IA3b same-qty stocktake count restores active';
  perform ordering.stocktake_cancel(st);  -- tidy: do not affect later assertions

  ------------------------------------------------------------------------------------------------
  -- IA4  a pure updated_at / sync bump does NOT restore activity.
  ------------------------------------------------------------------------------------------------
  update ordering.location_stock set updated_at = now()
    where location_id = loc_a and catalog_item_id = it_old;
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_old;
  assert r.is_inactive and r.days_inactive = 120, 'IA4 updated_at bump must not restore (still 120d inactive)';

  ------------------------------------------------------------------------------------------------
  -- IA5  threshold change takes effect; value validated 1..3650.
  ------------------------------------------------------------------------------------------------
  insert into ordering.app_settings (key, value) values ('inventory_activity', jsonb_build_object('threshold_days', 130))
    on conflict (key) do update set value = excluded.value;
  assert ordering.inactive_threshold_days() = 130, 'IA5 threshold now 130';
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_old;   -- 120d
  assert not r.is_inactive, 'IA5 at threshold 130, a 120d item is active';
  update ordering.app_settings set value = jsonb_build_object('threshold_days', 30) where key='inventory_activity';
  select * into r from ordering.stock_activity(loc_a) where catalog_item_id = it_b89;   -- 89d
  assert r.is_inactive, 'IA5 at threshold 30, an 89d item is inactive';

  -- validation: non-positive, too large, and non-numeric are all rejected by the guard trigger.
  begin
    update ordering.app_settings set value = jsonb_build_object('threshold_days', 0) where key='inventory_activity';
    ok := false; exception when others then ok := true; end;
  assert ok, 'IA5 threshold 0 must be rejected';
  begin
    update ordering.app_settings set value = jsonb_build_object('threshold_days', 5000) where key='inventory_activity';
    ok := false; exception when others then ok := true; end;
  assert ok, 'IA5 threshold 5000 must be rejected';
  begin
    update ordering.app_settings set value = jsonb_build_object('threshold_days', 'lots') where key='inventory_activity';
    ok := false; exception when others then ok := true; end;
  assert ok, 'IA5 non-numeric threshold must be rejected';
  -- restore the default (90) for the rest of the suite
  delete from ordering.app_settings where key = 'inventory_activity';
  assert ordering.inactive_threshold_days() = 90, 'IA5 back to default 90';

  ------------------------------------------------------------------------------------------------
  -- IA6  per-role visibility unchanged.
  ------------------------------------------------------------------------------------------------
  -- store_manager @ A sees only their own location; cannot see B's rows.
  perform set_config('request.jwt.claim.sub', u_a::text, true);
  assert not exists (select 1 from ordering.stock_activity(null) where location_id = loc_b),
    'IA6 store A must not see store B activity (p_loc null)';
  assert (select count(*) from ordering.stock_activity(loc_b)) = 0,
    'IA6 store A explicitly querying store B sees nothing';
  assert exists (select 1 from ordering.stock_activity(loc_a)), 'IA6 store A sees own location';

  -- kitchen_staff: kitchen_stock returns activity but exposes NO price/value column, central-only.
  perform set_config('request.jwt.claim.sub', u_ks::text, true);
  select * into r from ordering.kitchen_stock() where catalog_item_id = it_ks;
  assert r.is_inactive and r.days_inactive = 120, 'IA6 kitchen_stock shows inactivity';
  assert not exists (
    select 1 from pg_proc p join pg_namespace ns on ns.oid=p.pronamespace,
         lateral unnest(coalesce(p.proargnames, array[]::text[])) an
    where ns.nspname='ordering' and p.proname='kitchen_stock' and lower(an) ~ 'price|value|valuation|cost'),
    'IA6 kitchen_stock must expose no price/value column';
  -- kitchen_staff cannot reach the valuation dashboard.
  begin perform analytics.inventory_overview(false); ok := false; exception when others then ok := true; end;
  assert ok, 'IA6 kitchen_staff must be denied analytics.inventory_overview';

  ------------------------------------------------------------------------------------------------
  -- IA7  stocktake "zero uncounted" protects hidden-inactive lines (server-decided), regular role.
  ------------------------------------------------------------------------------------------------
  perform set_config('request.jwt.claim.sub', u_b::text, true);
  st := ordering.stocktake_start(loc_b, 'IA protect');
  -- leave everything uncounted
  j := ordering.stocktake_uncounted_preview(st);
  assert (j->>'uncounted')::int = 3, 'IA7 preview uncounted=3, got '||j::text;
  assert (j->>'inactive_protected')::int = 1, 'IA7 preview protected=1 (ip_old), got '||j::text;
  assert (j->>'would_zero')::int = 2, 'IA7 preview would_zero=2, got '||j::text;

  j := ordering.stocktake_close(st, true);
  assert (j->>'protected_inactive')::int = 1, 'IA7 close protected 1 inactive, got '||j::text;
  assert (j->>'applied')::int = 2, 'IA7 close applied 2, got '||j::text;
  assert (select qty from ordering.location_stock where location_id=loc_b and catalog_item_id=ip_old) = 5,
    'IA7 inactive ip_old NOT zeroed (stays 5)';
  assert (select counted_qty is null from ordering.stocktake_lines where stocktake_id=st and catalog_item_id=ip_old),
    'IA7 protected line stays uncounted (counted_qty null)';
  assert (select qty from ordering.location_stock where location_id=loc_b and catalog_item_id=ip_norec) = 0,
    'IA7 undeterminable ip_norec IS zeroed (keeps original behaviour)';
  assert (select qty from ordering.location_stock where location_id=loc_b and catalog_item_id=ip_active) = 0,
    'IA7 active ip_active IS zeroed';
  -- protection must not falsely mark the skipped line active
  perform set_config('request.jwt.claim.sub', u_admin::text, true);
  select * into r from ordering.stock_activity(loc_b) where catalog_item_id = ip_old;
  assert r.is_inactive, 'IA7 protected ip_old is still inactive after close';

  ------------------------------------------------------------------------------------------------
  -- IA8  same protection on the kitchen_staff stocktake path (central).
  ------------------------------------------------------------------------------------------------
  perform set_config('request.jwt.claim.sub', u_ks::text, true);
  st := ordering.stocktake_start(loc_c, 'IA kitchen protect');
  j := ordering.stocktake_close(st, true);
  assert (j->>'protected_inactive')::int >= 1, 'IA8 kitchen close protects the inactive kp_old, got '||j::text;
  assert (select qty from ordering.location_stock where location_id=loc_c and catalog_item_id=kp_old) = 5,
    'IA8 kitchen inactive kp_old NOT zeroed';
  assert (select qty from ordering.location_stock where location_id=loc_c and catalog_item_id=kp_active) = 0,
    'IA8 kitchen active kp_active IS zeroed';

  raise notice 'inactive-inventory ordering tests: all passed';
end $body$;

------------------------------------------------------------------------------------------------
-- IA9  non-admin cannot change the threshold (RLS as_write), admin can. Exercised under the real
--      `authenticated` role so RLS is enforced (SECURITY DEFINER helpers still run as owner).
--      User ids come from local GUCs set below via the profiles created above.
------------------------------------------------------------------------------------------------
-- The isolated restore is loaded with `pg_restore --no-privileges`, which strips the GRANTs the live
-- DB gives `authenticated` (schema USAGE + table DML on app_settings). Restore just those here so the
-- RLS layer below is actually exercised; the admin-only `as_write` policy is what we are testing.
grant usage on schema ordering to authenticated;
grant select, insert, update on ordering.app_settings to authenticated;

select set_config('ia.u_a',     (select user_id::text from ordering.profiles where full_name='IA Anna'), true);
select set_config('ia.u_admin', (select user_id::text from ordering.profiles where full_name='IA Boss'), true);

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('ia.u_a'), true);
do $t$ declare ok boolean; begin
  begin
    insert into ordering.app_settings (key, value) values ('inventory_activity', jsonb_build_object('threshold_days', 45))
      on conflict (key) do update set value = excluded.value;
    ok := false;  -- RLS should have blocked this
  exception when others then ok := true; end;
  assert ok, 'IA9 store_manager must not write app_settings';
  assert not exists (select 1 from ordering.app_settings where key='inventory_activity'),
    'IA9 store_manager write left no row';
end $t$;

select set_config('request.jwt.claim.sub', current_setting('ia.u_admin'), true);
do $t$ begin
  insert into ordering.app_settings (key, value) values ('inventory_activity', jsonb_build_object('threshold_days', 60))
    on conflict (key) do update set value = excluded.value;
  assert (select (value->>'threshold_days')::int from ordering.app_settings where key='inventory_activity') = 60,
    'IA9 admin write succeeds';
  raise notice 'inactive-inventory threshold RLS tests: all passed';
end $t$;
reset role;

------------------------------------------------------------------------------------------------
-- IA10 fruitsys valuation totals reconcile (only when snapshot data exists in this DB).
--      total_value == sum(by_warehouse.value) within rounding; inactive_value <= total_value.
------------------------------------------------------------------------------------------------
select set_config('request.jwt.claim.sub', (select user_id::text from ordering.profiles where full_name='IA Boss'), true);
do $f$
declare ov jsonb; v_total numeric; v_sum numeric; v_n int; v_inact numeric;
begin
  if not exists (select 1 from fruitsys.daily_stock_snapshots) then
    raise notice 'IA10 skipped: no fruitsys snapshots in this DB';
    return;
  end if;
  ov := analytics.inventory_overview(false);
  v_total := (ov->>'total_value')::numeric;
  select coalesce(sum((e->>'value')::numeric),0), count(*) into v_sum, v_n
    from jsonb_array_elements(ov->'by_warehouse') e;
  assert abs(v_total - v_sum) <= greatest(v_n,1),
    'IA10 by_warehouse must reconcile to total (diff '||(v_total-v_sum)||')';
  v_inact := (ov->'inactive'->>'inactive_value')::numeric;
  assert v_inact <= v_total, 'IA10 inactive_value must not exceed total_value';
  assert (ov->>'threshold_days')::int = ordering.inactive_threshold_days(),
    'IA10 overview surfaces the configured threshold';
  raise notice 'inactive-inventory fruitsys reconcile: passed';
end $f$;

rollback;
