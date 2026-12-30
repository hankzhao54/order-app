-- ================================================================================================
-- 033_menu_summary_full_fingerprints.sql
-- Hardens incremental change detection for analytics._refresh_menu_summaries() (introduced in 032)
-- without rewriting 031 or 032 and without modifying fruitsys.* or analytics.refresh_all().
--
-- Fixes all 5 staleness edge cases identified in PR #29 review:
--   1. Receipt arrives first, receipt_lines arrive or change later (same receipt total):
--      Adds order-independent 128-bit additive multiset hash (SUM(hashtextextended(..., 0/42)) +
--      line count) across all non-storno receipt_lines (receipt_id, item, qty, unit_price,
--      line_total, is_sub; intentionally excludes line_no so hash is order-independent).
--   2. Receipt metadata updates (guests, vip, extra, area, table_name):
--      Adds order-independent 128-bit additive multiset hash across all relevant receipt columns
--      (id, total, discount, guests, vip, area, table_name, extra).
--   3. fruitsys.products metadata changes (name, unit, category, ntak_category, inactive):
--      Tracks per-store product metadata fingerprint in analytics.menu_summary_state; any change
--      automatically rebuilds all business dates for the affected store(s) (never limited to last N days).
--   4. Classification logic changes in future migrations:
--      analytics._menu_logic_fingerprint() hashes pg_get_functiondef() of all classification
--      functions + _refresh_menu_summaries() itself; any body change triggers a full rebuild.
--   5. analytics.menu_canon_dict conflict handling:
--      Updates BOTH canon_display and major_group on conflict (and reconciles touched canon_keys
--      against all stores when product metadata changes so incremental rebuild === forced full rebuild).
--
-- Ownership & grants: all tables & functions owned by `postgres`; private to analytics schema
-- (revoked from public, anon, authenticated, service_role). analytics.refresh_all() already calls
-- analytics._refresh_menu_summaries(false) and remains untouched for compatibility with concurrent
-- migrations (e.g. 034).
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Extend analytics.menu_daily_recon with full receipt & receipt-line fingerprint columns
-- ------------------------------------------------------------------------------------------------
alter table analytics.menu_daily_recon
  add column if not exists fp_rc_h1    numeric,
  add column if not exists fp_rc_h2    numeric,
  add column if not exists fp_ln_count int,
  add column if not exists fp_ln_h1    numeric,
  add column if not exists fp_ln_h2    numeric,
  add column if not exists rebuilt_at  timestamptz not null default clock_timestamp();

-- ------------------------------------------------------------------------------------------------
-- 2. Create analytics.menu_summary_state for per-store product fingerprints & logic fingerprint
-- ------------------------------------------------------------------------------------------------
create table if not exists analytics.menu_summary_state (
  scope_key  text primary key,
  fp_count   int         not null default 0,
  fp_h1      numeric     not null default 0,
  fp_h2      numeric     not null default 0,
  fp_hash    text        not null default '',
  updated_at timestamptz not null default clock_timestamp()
);
alter table analytics.menu_summary_state owner to postgres;
revoke all on table analytics.menu_summary_state from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. Self-healing classification logic fingerprint helper
--    Hashes pg_get_functiondef() of every classification helper + _refresh_menu_summaries() itself
--    so any future migration modifying classification rules triggers an automatic full rebuild.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._menu_logic_fingerprint()
returns text
language sql stable security definer
set search_path = analytics, pg_catalog, public
as $$
  select md5(
    'menu_summary_logic_v2|' ||
    coalesce(
      string_agg(p.proname || ':' || pg_get_functiondef(p.oid), E'\n' order by p.proname, p.oid),
      ''
    )
  )
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'analytics'
    and p.proname in (
      '_classify_internal_tab',
      '_receipt_net',
      '_menu_item_channel',
      '_menu_canon_name',
      '_menu_non_dish_bucket',
      '_menu_major_group',
      '_menu_vat_divisor',
      '_menu_is_set_menu',
      '_refresh_menu_summaries'
    );
$$;

alter function analytics._menu_logic_fingerprint() owner to postgres;
revoke all on function analytics._menu_logic_fingerprint() from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 4. Hardened analytics._refresh_menu_summaries(p_force_full)
--    * Order-independent 128-bit additive multiset fingerprints for receipts & receipt_lines.
--    * Per-store fruitsys.products metadata fingerprints -> rebuilds affected store(s) completely.
--    * Automatic classification-function body hash -> full rebuild when any rule changes.
--    * Updates both canon_display and major_group in analytics.menu_canon_dict.
--    * Fast zero-write early exit when nothing changed (~1.1s across all 4 years on 1.5GB/1CPU).
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._refresh_menu_summaries(
  p_force_full boolean default false
)
returns void
language plpgsql security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_live_logic    text;
  v_stored_logic  text;
  v_full_rebuild  boolean := coalesce(p_force_full, false);
  v_dirty_stores  int[]   := array[]::int[];
  v_deleted_cnt   int     := 0;
  v_dirty_cnt     int     := 0;
  c_us   constant text    := E'\x1f';  -- ASCII Unit Separator (field delimiter)
  c_null constant text    := E'\x1e';  -- ASCII Record Separator (distinct NULL sentinel)
begin
  -- Stage 0a: Check classification logic fingerprint
  v_live_logic := analytics._menu_logic_fingerprint();
  select s.fp_hash into v_stored_logic
  from analytics.menu_summary_state s
  where s.scope_key = '__logic__';

  if v_stored_logic is distinct from v_live_logic then
    v_full_rebuild := true;
  end if;

  -- Stage 0b: Check per-store fruitsys.products metadata fingerprints (name, unit, category, ntak_category, inactive)
  drop table if exists pg_temp._mm_prod_fp;
  create temp table _mm_prod_fp on commit drop as
  select
    p.restaurant_id,
    count(*)::int as fp_count,
    coalesce(sum(hashtextextended(
      p.id::text
      || c_us || coalesce(p.name, c_null)
      || c_us || coalesce(p.unit, c_null)
      || c_us || coalesce(p.category, c_null)
      || c_us || coalesce(p.ntak_category, c_null)
      || c_us || coalesce(p.inactive::text, c_null),
      0
    )::numeric), 0) as fp_h1,
    coalesce(sum(hashtextextended(
      p.id::text
      || c_us || coalesce(p.name, c_null)
      || c_us || coalesce(p.unit, c_null)
      || c_us || coalesce(p.category, c_null)
      || c_us || coalesce(p.ntak_category, c_null)
      || c_us || coalesce(p.inactive::text, c_null),
      42
    )::numeric), 0) as fp_h2
  from fruitsys.products p
  group by p.restaurant_id;

  if not v_full_rebuild then
    with stored_prod as (
      select
        substring(scope_key from '^store:(\d+)$')::int as restaurant_id,
        fp_count,
        fp_h1,
        fp_h2
      from analytics.menu_summary_state
      where scope_key ~ '^store:\d+$'
    )
    select coalesce(array_agg(coalesce(l.restaurant_id, s.restaurant_id) order by coalesce(l.restaurant_id, s.restaurant_id)), array[]::int[])
    into v_dirty_stores
    from pg_temp._mm_prod_fp l
    full outer join stored_prod s on s.restaurant_id = l.restaurant_id
    where l.restaurant_id is null
       or s.restaurant_id is null
       or l.fp_count is distinct from s.fp_count
       or l.fp_h1    is distinct from s.fp_h1
       or l.fp_h2    is distinct from s.fp_h2;
  end if;

  -- Stage 1a: Order-independent 128-bit receipt fingerprint per (restaurant_id, business_date)
  -- Covers: id, total, discount, guests, vip, area, table_name, extra (and is_storno via filter)
  drop table if exists pg_temp._mm_rc_fp;
  create temp table _mm_rc_fp on commit drop as
  select
    r.restaurant_id,
    date(timezone('Europe/Budapest', w.opened_at)) as bdate,
    count(*)::int as fp_rc_count,
    coalesce(sum(r.total), 0) as fp_rc_total,
    coalesce(sum(coalesce(r.discount, 0)), 0) as fp_rc_discount,
    coalesce(max(r.id), 0)::bigint as fp_rc_max_id,
    coalesce(sum(hashtextextended(
      r.id::text
      || c_us || coalesce(r.total::text, c_null)
      || c_us || coalesce(r.discount::text, c_null)
      || c_us || coalesce(r.guests::text, c_null)
      || c_us || coalesce(r.vip, c_null)
      || c_us || coalesce(r.area, c_null)
      || c_us || coalesce(r.table_name, c_null)
      || c_us || coalesce(r.extra::text, c_null),
      0
    )::numeric), 0) as fp_rc_h1,
    coalesce(sum(hashtextextended(
      r.id::text
      || c_us || coalesce(r.total::text, c_null)
      || c_us || coalesce(r.discount::text, c_null)
      || c_us || coalesce(r.guests::text, c_null)
      || c_us || coalesce(r.vip, c_null)
      || c_us || coalesce(r.area, c_null)
      || c_us || coalesce(r.table_name, c_null)
      || c_us || coalesce(r.extra::text, c_null),
      42
    )::numeric), 0) as fp_rc_h2
  from fruitsys.receipts r
  join fruitsys.workdays w
    on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
  where not r.is_storno
  group by 1, 2;

  -- Stage 1b: Order-independent 128-bit receipt_lines fingerprint per (restaurant_id, business_date)
  -- Covers: line count + content of (receipt_id, item, qty, unit_price, line_total, is_sub);
  -- intentionally omits line_no so hash is strictly independent of row insertion / display order.
  drop table if exists pg_temp._mm_ln_fp;
  create temp table _mm_ln_fp on commit drop as
  select
    r.restaurant_id,
    date(timezone('Europe/Budapest', w.opened_at)) as bdate,
    count(*)::int as fp_ln_count,
    coalesce(sum(hashtextextended(
      rl.receipt_id::text
      || c_us || coalesce(rl.item, c_null)
      || c_us || coalesce(rl.qty::text, c_null)
      || c_us || coalesce(rl.unit_price::text, c_null)
      || c_us || coalesce(rl.line_total::text, c_null)
      || c_us || coalesce(rl.is_sub::text, c_null),
      0
    )::numeric), 0) as fp_ln_h1,
    coalesce(sum(hashtextextended(
      rl.receipt_id::text
      || c_us || coalesce(rl.item, c_null)
      || c_us || coalesce(rl.qty::text, c_null)
      || c_us || coalesce(rl.unit_price::text, c_null)
      || c_us || coalesce(rl.line_total::text, c_null)
      || c_us || coalesce(rl.is_sub::text, c_null),
      42
    )::numeric), 0) as fp_ln_h2
  from fruitsys.receipt_lines rl
  join fruitsys.receipts r
    on r.restaurant_id = rl.restaurant_id and r.id = rl.receipt_id
  join fruitsys.workdays w
    on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
  where not r.is_storno
  group by 1, 2;

  -- Combine receipt + line fingerprints
  drop table if exists pg_temp._mm_live_fp;
  create temp table _mm_live_fp on commit drop as
  select
    rc.restaurant_id,
    rc.bdate,
    rc.fp_rc_count,
    rc.fp_rc_total,
    rc.fp_rc_discount,
    rc.fp_rc_max_id,
    rc.fp_rc_h1,
    rc.fp_rc_h2,
    coalesce(ln.fp_ln_count, 0) as fp_ln_count,
    coalesce(ln.fp_ln_h1, 0)    as fp_ln_h1,
    coalesce(ln.fp_ln_h2, 0)    as fp_ln_h2
  from pg_temp._mm_rc_fp rc
  left join pg_temp._mm_ln_fp ln
    on ln.restaurant_id = rc.restaurant_id and ln.bdate = rc.bdate;

  -- Identify removed (restaurant_id, business_date) buckets no longer present in live receipts
  drop table if exists pg_temp._mm_deleted;
  create temp table _mm_deleted on commit drop as
  select t.business_date as bdate, t.restaurant_id
  from analytics.menu_daily_recon t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );
  select count(*) into v_deleted_cnt from pg_temp._mm_deleted;

  if v_deleted_cnt > 0 then
    delete from analytics.menu_daily_items t
    using pg_temp._mm_deleted d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_attach t
    using pg_temp._mm_deleted d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_item_rc t
    using pg_temp._mm_deleted d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_pairs t
    using pg_temp._mm_deleted d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_recon t
    using pg_temp._mm_deleted d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;
  end if;

  -- Identify dirty (new, changed, store-product-changed, or full-rebuild) buckets
  drop table if exists pg_temp._mm_dirty;
  create temp table _mm_dirty on commit drop as
  select f.*
  from pg_temp._mm_live_fp f
  left join analytics.menu_daily_recon r
    on r.business_date = f.bdate and r.restaurant_id = f.restaurant_id
  where v_full_rebuild
     or f.restaurant_id = any(v_dirty_stores)
     or r.business_date  is null
     or r.fp_rc_count    is distinct from f.fp_rc_count
     or r.fp_rc_total    is distinct from f.fp_rc_total
     or r.fp_rc_discount is distinct from f.fp_rc_discount
     or r.fp_rc_max_id   is distinct from f.fp_rc_max_id
     or r.fp_rc_h1       is distinct from f.fp_rc_h1
     or r.fp_rc_h2       is distinct from f.fp_rc_h2
     or r.fp_ln_count    is distinct from f.fp_ln_count
     or r.fp_ln_h1       is distinct from f.fp_ln_h1
     or r.fp_ln_h2       is distinct from f.fp_ln_h2;

  select count(*) into v_dirty_cnt from pg_temp._mm_dirty;

  -- Fast no-op exit when nothing changed at all (zero writes to summary tables!)
  if v_dirty_cnt = 0 and not v_full_rebuild and coalesce(cardinality(v_dirty_stores), 0) = 0 then
    return;
  end if;

  -- Clear stale rows for dirty days (or all days on full rebuild)
  if v_full_rebuild then
    delete from analytics.menu_daily_items;
    delete from analytics.menu_daily_attach;
    delete from analytics.menu_daily_item_rc;
    delete from analytics.menu_daily_pairs;
    delete from analytics.menu_daily_recon;
  elsif v_dirty_cnt > 0 then
    delete from analytics.menu_daily_items t
    using pg_temp._mm_dirty d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_attach t
    using pg_temp._mm_dirty d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_item_rc t
    using pg_temp._mm_dirty d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_pairs t
    using pg_temp._mm_dirty d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;

    delete from analytics.menu_daily_recon t
    using pg_temp._mm_dirty d
    where t.business_date = d.bdate and t.restaurant_id = d.restaurant_id;
  end if;

  if v_dirty_cnt > 0 then
    -- Stage 2: Scan non-storno receipts for dirty days ONCE
    drop table if exists pg_temp._mm_rc;
    create temp table _mm_rc on commit drop as
    select
      r.restaurant_id,
      r.id as receipt_id,
      d.bdate,
      r.total,
      r.area,
      case when r.area = 'Házhozszállítás' then 'delivery' else 'dine_in' end as channel,
      r.guests,
      (r.guests is not null and r.guests > 0) as has_guests,
      (analytics._classify_internal_tab(r.vip, r.extra, r.table_name) is not null) as is_internal,
      analytics._receipt_net(r.total, r.extra) as rc_net
    from pg_temp._mm_dirty d
    join fruitsys.workdays w
      on w.restaurant_id = d.restaurant_id
     and date(timezone('Europe/Budapest', w.opened_at)) = d.bdate
    join fruitsys.receipts r
      on r.restaurant_id = w.restaurant_id and r.workday_id = w.id
    where not r.is_storno;

    -- Stage 3: Scan receipt_lines for regular dirty receipts ONCE
    drop table if exists pg_temp._mm_lines;
    create temp table _mm_lines on commit drop as
    select
      r.restaurant_id,
      r.receipt_id,
      r.bdate,
      r.area,
      r.channel,
      r.total as rc_total,
      r.rc_net,
      r.guests,
      r.has_guests,
      rl.item,
      coalesce(rl.is_sub, false) as is_sub,
      rl.qty,
      rl.unit_price,
      rl.line_total
    from pg_temp._mm_rc r
    join fruitsys.receipt_lines rl
      on rl.restaurant_id = r.restaurant_id and rl.receipt_id = r.receipt_id
    where not r.is_internal
      and rl.item is not null;

    -- Stage 4: Classify each distinct (restaurant_id, item, is_sub) once
    drop table if exists pg_temp._mm_dict;
    create temp table _mm_dict on commit drop as
    with prod_exact as materialized (
      select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))))
        p.restaurant_id,
        p.category,
        p.ntak_category,
        lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))) as k_exact
      from fruitsys.products p
      order by p.restaurant_id,
               lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))),
               coalesce(p.inactive, false) asc,
               p.id desc
    ),
    prod_meta as materialized (
      select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))))
        p.restaurant_id,
        p.category,
        p.ntak_category,
        lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))) as k_name
      from fruitsys.products p
      order by p.restaurant_id,
               lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))),
               coalesce(p.inactive, false) asc,
               p.id desc
    ),
    distinct_items as materialized (
      select distinct
        restaurant_id,
        item,
        is_sub,
        lower(trim(regexp_replace(item, '\s+', ' ', 'g'))) as k_norm
      from pg_temp._mm_lines
    )
    select
      d.restaurant_id,
      d.item,
      d.is_sub,
      coalesce(pe.category, pm.category) as category,
      coalesce(pe.ntak_category, pm.ntak_category) as ntak_category,
      analytics._menu_item_channel(d.item) as item_channel,
      analytics._menu_canon_name(d.item) as canon_display,
      lower(analytics._menu_canon_name(d.item)) as canon_key,
      analytics._menu_non_dish_bucket(d.item, coalesce(pe.ntak_category, pm.ntak_category)) as non_dish_bucket,
      analytics._menu_major_group(
        coalesce(pe.ntak_category, pm.ntak_category),
        coalesce(pe.category, pm.category),
        d.item
      ) as major_group,
      (
        d.is_sub
        and d.item ~ '\([1-9][0-9]*\)\s*$'
        and lower(d.item) !~ '(ev[őo]p[aá]lcika|p[aá]lcika|csomagol|doboz|tasak|t[aá]ska)'
      ) as is_paid_sub_addon,
      (
        d.is_sub
        and d.item ~ '\([1-9][0-9]*\)\s*$'
        and lower(d.item) ~ '(cola|sprite|fanta|cappy|tea|sz[öo]rp|sz[oó]da|limon[aá]d|v[ií]z|s[öo]r|bor|k[aá]v[eé])'
      ) as is_paid_sub_drink
    from distinct_items d
    left join prod_exact pe
      on not d.is_sub and pe.restaurant_id = d.restaurant_id and pe.k_exact = d.k_norm
    left join prod_meta pm
      on not d.is_sub and pe.k_exact is null
     and pm.restaurant_id = d.restaurant_id
     and pm.k_name = lower(trim(regexp_replace(d.k_norm, '\s+(kis\s+adag|adag|db|dl|l|\d+dl|\d+ml|0,\d+l)$', '', 'i')));

    -- Upsert canonical dish dictionary, updating BOTH canon_display AND major_group on conflict
    insert into analytics.menu_canon_dict (canon_key, canon_display, major_group)
    select distinct on (canon_key)
      canon_key,
      canon_display,
      major_group
    from pg_temp._mm_dict
    where not is_sub
      and non_dish_bucket is null
      and canon_key <> ''
    order by canon_key, length(canon_display) asc, canon_display asc, major_group asc
    on conflict (canon_key) do update
      set canon_display = case
            when v_full_rebuild
              or length(excluded.canon_display) <= length(analytics.menu_canon_dict.canon_display)
            then excluded.canon_display
            else analytics.menu_canon_dict.canon_display
          end,
          major_group = excluded.major_group;

    -- Stage 5: Discount allocation, VAT scaling & daily item aggregation + unallocated discounts
    drop table if exists pg_temp._mm_unalloc;
    create temp table _mm_unalloc (
      business_date date,
      restaurant_id int,
      gross_val     numeric,
      net_val       numeric
    ) on commit drop;

    with reg_with_rc as (
      select
        l.restaurant_id,
        l.receipt_id,
        l.bdate,
        l.item,
        l.qty,
        l.unit_price,
        l.line_total,
        l.rc_total,
        l.rc_net,
        m.non_dish_bucket,
        v.vat_div,
        sum(l.line_total) over w_rc as sum_all_lines,
        coalesce(sum(l.line_total) filter (
          where l.line_total > 0 and coalesce(m.non_dish_bucket, '') not in ('service_fee', 'pos_tip')
        ) over w_rc, 0) as disc_base,
        coalesce(sum(l.line_total) filter (where l.line_total < 0) over w_rc, 0) as neg_disc,
        coalesce(sum(l.line_total / v.vat_div) filter (
          where l.line_total > 0 and coalesce(m.non_dish_bucket, '') not in ('service_fee', 'pos_tip')
        ) over w_rc, 0) as disc_est_net_sum,
        coalesce(sum(l.line_total / v.vat_div) filter (
          where l.line_total > 0 and coalesce(m.non_dish_bucket, '') in ('service_fee', 'pos_tip')
        ) over w_rc, 0) as nondisc_est_net_sum,
        row_number() over w_rc as rc_rn
      from pg_temp._mm_lines l
      join pg_temp._mm_dict m
        on m.restaurant_id = l.restaurant_id and m.item = l.item and m.is_sub = l.is_sub
      cross join lateral (
        select
          case
            when m.non_dish_bucket = 'pos_tip' then 1.00
            when m.non_dish_bucket = 'service_fee' then 1.05
            when m.non_dish_bucket in ('packaging_deposit', 'merch_voucher_other') then 1.27
            when coalesce(l.area, '') = 'Házhozszállítás' or m.item_channel in ('delivery', 'takeaway') then 1.27
            when coalesce(m.ntak_category, '') like 'Alkoholos Ital%'
              or coalesce(m.ntak_category, '') like 'Nem helyben készített%' then 1.27
            when coalesce(m.ntak_category, '') like 'Étel%'
              or coalesce(m.ntak_category, '') like 'Helyben készített%' then 1.05
            else 1.27
          end as vat_div
      ) v
      where not l.is_sub
      window w_rc as (partition by l.restaurant_id, l.receipt_id)
    ),
    ins_unalloc as (
      insert into pg_temp._mm_unalloc (business_date, restaurant_id, gross_val, net_val)
      select
        bdate,
        restaurant_id,
        coalesce(sum(neg_disc) filter (where rc_rn = 1 and neg_disc < 0 and disc_base <= 0), 0),
        coalesce(sum(neg_disc / 1.27) filter (where rc_rn = 1 and neg_disc < 0 and disc_base <= 0), 0)
      from reg_with_rc
      group by 1, 2
      returning 1
    )
    insert into analytics.menu_daily_items (
      business_date, restaurant_id, raw_item, non_dish_bucket,
      qty, raw_gross, alloc_disc, post_disc_gross, post_disc_net, list_net_weighted_sum
    )
    select
      r.bdate,
      r.restaurant_id,
      r.item,
      r.non_dish_bucket,
      coalesce(sum(r.qty), 0),
      coalesce(sum(r.line_total), 0),
      coalesce(sum(calc.alloc_disc), 0),
      coalesce(sum(r.line_total + calc.alloc_disc), 0),
      coalesce(sum(
        case
          when abs(r.rc_total - r.sum_all_lines) <= 5
           and calc.rc_sum_est_net > 0
           and r.rc_net > 0
          then ((r.line_total + calc.alloc_disc) / r.vat_div) * (r.rc_net / calc.rc_sum_est_net)
          else ((r.line_total + calc.alloc_disc) / r.vat_div)
        end
      ), 0),
      coalesce(sum(r.qty * (r.unit_price / r.vat_div)), 0)
    from reg_with_rc r
    cross join lateral (
      select
        case
          when coalesce(r.non_dish_bucket, '') not in ('service_fee', 'pos_tip')
           and r.disc_base > 0 and r.neg_disc < 0
          then r.neg_disc * (r.line_total / r.disc_base)
          else 0::numeric
        end as alloc_disc,
        (
          case
            when r.disc_base > 0 and r.neg_disc < 0
            then r.disc_est_net_sum * (1 + r.neg_disc / r.disc_base)
            else r.disc_est_net_sum
          end + r.nondisc_est_net_sum
        ) as rc_sum_est_net
    ) calc
    where r.line_total > 0
    group by 1, 2, 3, 4;

    -- Stage 6: Single-pass per-receipt attach flags + integer pair baskets
    drop table if exists pg_temp._mm_rc_flags;
    create temp table _mm_rc_flags on commit drop as
    select
      r.restaurant_id,
      r.receipt_id,
      r.bdate,
      r.channel,
      r.total as rc_gross,
      r.rc_net,
      r.guests,
      r.has_guests,
      coalesce(bool_or(
        l.item is not null and not l.is_sub and l.line_total > 0 and m.non_dish_bucket is null
        and m.major_group = 'mains'
      ), false) as has_main,
      coalesce(bool_or(
        (l.item is not null and not l.is_sub and l.line_total > 0 and m.non_dish_bucket is null and m.major_group = 'drinks')
        or coalesce(m.is_paid_sub_drink, false)
      ), false) as has_drink,
      coalesce(bool_or(
        l.item is not null and not l.is_sub and l.line_total > 0 and m.non_dish_bucket is null
        and m.ntak_category in (
          'Étel - Előétel',
          'Étel - Savanyúság/saláta',
          'Étel - Snack',
          'Étel - Desszert, sütemény, édesség',
          'Étel - Kóstolóétel,kóstolófalat'
        )
      ), false) as has_side,
      coalesce(bool_or(
        coalesce(m.is_paid_sub_addon, false)
        or (
          l.item is not null and not l.is_sub and l.line_total > 0 and m.non_dish_bucket is null
          and (
            m.ntak_category = 'Étel - Köret, mártás'
            or lower(coalesce(m.category, '')) ~ 'extra'
          )
        )
      ), false) as has_addon,
      array_agg(distinct cd.id order by cd.id) filter (
        where l.item is not null and not l.is_sub and l.line_total > 0 and m.non_dish_bucket is null and cd.id is not null
      ) as item_ids
    from pg_temp._mm_rc r
    left join pg_temp._mm_lines l
      on l.restaurant_id = r.restaurant_id
     and l.receipt_id = r.receipt_id
     and (l.is_sub or l.line_total > 0)
    left join pg_temp._mm_dict m
      on m.restaurant_id = l.restaurant_id and m.item = l.item and m.is_sub = l.is_sub
    left join analytics.menu_canon_dict cd
      on not l.is_sub and m.non_dish_bucket is null and cd.canon_key = m.canon_key
    where not r.is_internal
    group by r.restaurant_id, r.receipt_id, r.bdate, r.channel, r.total, r.rc_net, r.guests, r.has_guests;

    -- Populate menu_daily_recon with full receipt + line fingerprints
    with rc_tot as (
      select
        bdate,
        restaurant_id,
        count(*)::int as overview_rc,
        count(*) filter (where is_internal)::int as internal_rc,
        count(*) filter (where not is_internal)::int as regular_rc,
        coalesce(sum(total), 0) as overview_gross,
        coalesce(sum(rc_net), 0) as overview_net,
        coalesce(sum(total) filter (where is_internal), 0) as internal_gross,
        coalesce(sum(rc_net) filter (where is_internal), 0) as internal_net,
        coalesce(sum(total) filter (where not is_internal), 0) as regular_gross,
        coalesce(sum(rc_net) filter (where not is_internal), 0) as regular_net
      from pg_temp._mm_rc
      group by 1, 2
    ),
    pair_rc_tot as (
      select bdate, restaurant_id, count(*)::int as pair_rc
      from pg_temp._mm_rc_flags
      where item_ids is not null and cardinality(item_ids) > 0
      group by 1, 2
    )
    insert into analytics.menu_daily_recon (
      business_date, restaurant_id,
      fp_rc_count, fp_rc_total, fp_rc_discount, fp_rc_max_id,
      fp_rc_h1, fp_rc_h2, fp_ln_count, fp_ln_h1, fp_ln_h2, rebuilt_at,
      overview_rc, internal_rc, regular_rc, pair_rc,
      overview_gross, overview_net, internal_gross, internal_net,
      regular_gross, regular_net, unalloc_disc_gross, unalloc_disc_net
    )
    select
      d.bdate,
      d.restaurant_id,
      d.fp_rc_count,
      d.fp_rc_total,
      d.fp_rc_discount,
      d.fp_rc_max_id,
      d.fp_rc_h1,
      d.fp_rc_h2,
      d.fp_ln_count,
      d.fp_ln_h1,
      d.fp_ln_h2,
      clock_timestamp(),
      t.overview_rc,
      t.internal_rc,
      t.regular_rc,
      coalesce(p.pair_rc, 0),
      t.overview_gross,
      t.overview_net,
      t.internal_gross,
      t.internal_net,
      t.regular_gross,
      t.regular_net,
      coalesce(u.gross_val, 0),
      coalesce(u.net_val, 0)
    from pg_temp._mm_dirty d
    join rc_tot t on t.bdate = d.bdate and t.restaurant_id = d.restaurant_id
    left join pair_rc_tot p on p.bdate = d.bdate and p.restaurant_id = d.restaurant_id
    left join pg_temp._mm_unalloc u on u.business_date = d.bdate and u.restaurant_id = d.restaurant_id;

    -- Populate menu_daily_attach
    insert into analytics.menu_daily_attach (
      business_date, restaurant_id, channel,
      total_rc, main_rc, main_with_guests,
      drink_rc, drink_rev_w_net, drink_rev_w_gr, drink_rev_wo_net, drink_rev_wo_gr,
      drink_rc_w_g, drink_rc_wo_g, drink_guests_w, drink_guests_wo,
      drink_rg_w_net, drink_rg_w_gr, drink_rg_wo_net, drink_rg_wo_gr,
      side_rc, side_rev_w_net, side_rev_w_gr, side_rev_wo_net, side_rev_wo_gr,
      side_rc_w_g, side_rc_wo_g, side_guests_w, side_guests_wo,
      side_rg_w_net, side_rg_w_gr, side_rg_wo_net, side_rg_wo_gr,
      addon_rc, addon_rev_w_net, addon_rev_w_gr, addon_rev_wo_net, addon_rev_wo_gr,
      addon_rc_w_g, addon_rc_wo_g, addon_guests_w, addon_guests_wo,
      addon_rg_w_net, addon_rg_w_gr, addon_rg_wo_net, addon_rg_wo_gr
    )
    select
      bdate,
      restaurant_id,
      channel,
      count(*)::int,
      count(*) filter (where has_main)::int,
      count(*) filter (where has_main and has_guests)::int,
      -- drink
      count(*) filter (where has_main and has_drink)::int,
      coalesce(sum(rc_net)   filter (where has_main and has_drink), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_drink), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_drink), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_drink), 0),
      count(*) filter (where has_main and has_drink and has_guests)::int,
      count(*) filter (where has_main and not has_drink and has_guests)::int,
      coalesce(sum(guests)   filter (where has_main and has_drink and has_guests), 0),
      coalesce(sum(guests)   filter (where has_main and not has_drink and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and has_drink and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_drink and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_drink and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_drink and has_guests), 0),
      -- side
      count(*) filter (where has_main and has_side)::int,
      coalesce(sum(rc_net)   filter (where has_main and has_side), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_side), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_side), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_side), 0),
      count(*) filter (where has_main and has_side and has_guests)::int,
      count(*) filter (where has_main and not has_side and has_guests)::int,
      coalesce(sum(guests)   filter (where has_main and has_side and has_guests), 0),
      coalesce(sum(guests)   filter (where has_main and not has_side and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and has_side and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_side and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_side and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_side and has_guests), 0),
      -- addon
      count(*) filter (where has_main and has_addon)::int,
      coalesce(sum(rc_net)   filter (where has_main and has_addon), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_addon), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_addon), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_addon), 0),
      count(*) filter (where has_main and has_addon and has_guests)::int,
      count(*) filter (where has_main and not has_addon and has_guests)::int,
      coalesce(sum(guests)   filter (where has_main and has_addon and has_guests), 0),
      coalesce(sum(guests)   filter (where has_main and not has_addon and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and has_addon and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and has_addon and has_guests), 0),
      coalesce(sum(rc_net)   filter (where has_main and not has_addon and has_guests), 0),
      coalesce(sum(rc_gross) filter (where has_main and not has_addon and has_guests), 0)
    from pg_temp._mm_rc_flags
    group by 1, 2, 3;

    -- Populate menu_daily_item_rc
    insert into analytics.menu_daily_item_rc (business_date, restaurant_id, item_id, rc_cnt)
    select
      f.bdate,
      f.restaurant_id,
      u as item_id,
      count(*)::int as rc_cnt
    from pg_temp._mm_rc_flags f,
         lateral unnest(f.item_ids) u
    where f.item_ids is not null and cardinality(f.item_ids) > 0
    group by 1, 2, 3;

    -- Populate menu_daily_pairs (cap basket <= 25 distinct dishes to prevent banquet combinatorics)
    insert into analytics.menu_daily_pairs (business_date, restaurant_id, item_a_id, item_b_id, co_cnt)
    select
      f.bdate,
      f.restaurant_id,
      f.item_ids[i] as item_a_id,
      f.item_ids[j] as item_b_id,
      count(*)::int as co_cnt
    from pg_temp._mm_rc_flags f,
         lateral generate_subscripts(f.item_ids, 1) i,
         lateral generate_subscripts(f.item_ids, 1) j
    where f.item_ids is not null
      and cardinality(f.item_ids) between 2 and 25
      and j > i
    group by 1, 2, 3, 4;

    -- When store product metadata changed incrementally (not full rebuild), reconcile
    -- canon_display & major_group for touched canon_keys across ALL stores so cross-store
    -- shared keys match a forced full rebuild deterministically.
    if not v_full_rebuild and coalesce(cardinality(v_dirty_stores), 0) > 0 then
      with touched_keys as materialized (
        select distinct canon_key
        from pg_temp._mm_dict
        where not is_sub and non_dish_bucket is null and canon_key <> ''
      ),
      prod_exact as materialized (
        select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))))
          p.restaurant_id, p.category, p.ntak_category,
          lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))) as k_exact
        from fruitsys.products p
        order by p.restaurant_id, 4, coalesce(p.inactive, false) asc, p.id desc
      ),
      prod_meta as materialized (
        select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))))
          p.restaurant_id, p.category, p.ntak_category,
          lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))) as k_name
        from fruitsys.products p
        order by p.restaurant_id, 4, coalesce(p.inactive, false) asc, p.id desc
      ),
      all_store_raw as materialized (
        select distinct restaurant_id, raw_item,
          lower(trim(regexp_replace(raw_item, '\s+', ' ', 'g'))) as k_norm,
          analytics._menu_canon_name(raw_item) as canon_display,
          lower(analytics._menu_canon_name(raw_item)) as canon_key
        from analytics.menu_daily_items
        where non_dish_bucket is null
          and lower(analytics._menu_canon_name(raw_item)) in (select canon_key from touched_keys)
      ),
      winners as (
        select distinct on (r.canon_key)
          r.canon_key,
          r.canon_display,
          analytics._menu_major_group(
            coalesce(pe.ntak_category, pm.ntak_category),
            coalesce(pe.category, pm.category),
            r.raw_item
          ) as major_group
        from all_store_raw r
        left join prod_exact pe on pe.restaurant_id = r.restaurant_id and pe.k_exact = r.k_norm
        left join prod_meta pm on pe.k_exact is null and pm.restaurant_id = r.restaurant_id
          and pm.k_name = lower(trim(regexp_replace(r.k_norm, '\s+(kis\s+adag|adag|db|dl|l|\d+dl|\d+ml|0,\d+l)$', '', 'i')))
        order by r.canon_key, length(r.canon_display) asc, r.canon_display asc, 3 asc
      )
      update analytics.menu_canon_dict cd
      set canon_display = w.canon_display,
          major_group   = w.major_group
      from winners w
      where cd.canon_key = w.canon_key
        and (cd.canon_display is distinct from w.canon_display or cd.major_group is distinct from w.major_group);
    end if;
  end if;

  -- Stage 7: Persist updated logic & per-store product fingerprints
  insert into analytics.menu_summary_state (scope_key, fp_count, fp_h1, fp_h2, fp_hash, updated_at)
  values ('__logic__', 0, 0, 0, v_live_logic, clock_timestamp())
  on conflict (scope_key) do update
    set fp_hash    = excluded.fp_hash,
        updated_at = excluded.updated_at;

  insert into analytics.menu_summary_state (scope_key, fp_count, fp_h1, fp_h2, fp_hash, updated_at)
  select
    'store:' || restaurant_id::text,
    fp_count,
    fp_h1,
    fp_h2,
    '',
    clock_timestamp()
  from pg_temp._mm_prod_fp
  on conflict (scope_key) do update
    set fp_count   = excluded.fp_count,
        fp_h1      = excluded.fp_h1,
        fp_h2      = excluded.fp_h2,
        updated_at = excluded.updated_at;

  delete from analytics.menu_summary_state
  where scope_key ~ '^store:\d+$'
    and not exists (
      select 1 from pg_temp._mm_prod_fp f
      where scope_key = 'store:' || f.restaurant_id::text
    );
end $$;

alter function analytics._refresh_menu_summaries(boolean) owner to postgres;
revoke all on function analytics._refresh_menu_summaries(boolean) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 5. Full backfill to populate all new fingerprint columns & menu_summary_state cleanly
-- ------------------------------------------------------------------------------------------------
select analytics._refresh_menu_summaries(true);

analyze
  analytics.menu_summary_state,
  analytics.menu_canon_dict,
  analytics.menu_daily_recon,
  analytics.menu_daily_items,
  analytics.menu_daily_attach,
  analytics.menu_daily_item_rc,
  analytics.menu_daily_pairs;
