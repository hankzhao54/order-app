-- ================================================================================================
-- 032_menu_matrix_perf_and_store_medians.sql
-- Follow-up optimization & statistical refinement for PR #29 (031_menu_matrix_and_attach.sql):
--   1. Incremental daily summary tables (menu_canon_dict, menu_daily_recon, menu_daily_items,
--      menu_daily_attach, menu_daily_item_rc, menu_daily_pairs) refreshed incrementally inside
--      analytics.refresh_all() via per-(restaurant_id, business_date) receipt fingerprinting:
--        * 12-month & All-time RPCs drop from 5-25s (exceeding authenticated 8s timeout) to <0.5s.
--        * Incremental refresh adds <1s to analytics.refresh_all() (well under 5s budget).
--        * Live fruitsys.products & fruitsys.cost_calc are still joined at query time so recipe
--          cost edits appear immediately without stale cost snapshots.
--   2. Store-scoped medians for 4-quadrant classification:
--        * Every dish is ALWAYS compared against its own store's same-major-group median
--          (restaurant_id, major_group) using that store's own open-day thresholds, guaranteeing
--          identical quadrant classification in Group view and Single-Store view.
--        * Stores with <8 comparable verified dishes in a major group are flagged
--          (store_low_sample = true) and surfaced in both groups[].store_medians and matrix_items[].
--        * Relative coordinates (rel_qty, rel_unit_margin vs own store median) are returned so
--          Group scatter plots remain visually consistent with quadrant membership.
--   3. Historical POS service-fee cleanup:
--        * Recognizes legacy numeric 15% service fee lines ('15' and '15 15%', ~49.8M Ft across
--          2023-2025 in stores 1 & 2 where line_total == receipts.service_fee) as 'service_fee'
--          so 12m/All matrix & pair lists are never polluted by legacy service-fee rows.
--
-- Does NOT rewrite 031 and does NOT modify fruitsys.* schema or data.
-- Ownership & grants: all tables & functions owned by `postgres`; internal tables/helpers revoked
-- from public, anon, authenticated, service_role; refresh_all granted to fruitsys_sync; public
-- RPCs granted to authenticated only and guarded by analytics.scope_restaurants().
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Update _menu_non_dish_bucket to recognize legacy POS 15% service fee lines ('15', '15 15%')
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._menu_non_dish_bucket(
  p_item text,
  p_ntak text
)
returns text
language sql immutable
as $$
  select
    case
      when lower(trim(coalesce(p_item, ''))) ~ '^(szervizd[ií]j|service\s*fee)'
        or trim(coalesce(p_item, '')) ~ '^15(\s+15%)?$'
        then 'service_fee'
      when coalesce(p_ntak, '') = 'Egyéb - Borravaló'
        or lower(trim(coalesce(p_item, ''))) ~ '(^0tip|borraval[oó])' then 'pos_tip'
      when coalesce(p_ntak, '') = 'Egyéb - Környezetbarát csomagolás'
        or lower(trim(coalesce(p_item, ''))) ~ '(csomagol[aá]s|packaging|bet[eé]td[ií]j|visszav[aá]lthat[oó])' then 'packaging_deposit'
      when coalesce(p_ntak, '') in ('Egyéb - Nem vendéglátás', 'Egyéb - Nem NTAK köteles', 'Egyéb - Egyéb')
        or lower(trim(coalesce(p_item, ''))) ~ '(t-?shirt|tote\s*bag|aj[aá]nd[eé]kutalv|\bvoucher\b|p[oó]l[oó]|^\+[0-9]+\s*ft)' then 'merch_voucher_other'
      else null
    end;
$$;

alter function analytics._menu_non_dish_bucket(text, text) owner to postgres;
revoke all on function analytics._menu_non_dish_bucket(text, text) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Summary tables (owned by postgres, private to analytics SECURITY DEFINER functions)
-- ------------------------------------------------------------------------------------------------
create table if not exists analytics.menu_canon_dict (
  id            serial primary key,
  canon_key     text not null unique,
  canon_display text not null,
  major_group   text not null
);
alter table analytics.menu_canon_dict owner to postgres;
alter table analytics.menu_canon_dict_id_seq owner to postgres;
revoke all on table analytics.menu_canon_dict from public, anon, authenticated, service_role;
revoke all on sequence analytics.menu_canon_dict_id_seq from public, anon, authenticated, service_role;

create table if not exists analytics.menu_daily_recon (
  business_date      date    not null,
  restaurant_id      int     not null,
  fp_rc_count        int     not null,
  fp_rc_total        numeric not null,
  fp_rc_discount     numeric not null,
  fp_rc_max_id       bigint  not null,
  overview_rc        int     not null,
  internal_rc        int     not null,
  regular_rc         int     not null,
  pair_rc            int     not null,
  overview_gross     numeric not null,
  overview_net       numeric not null,
  internal_gross     numeric not null,
  internal_net       numeric not null,
  regular_gross      numeric not null,
  regular_net        numeric not null,
  unalloc_disc_gross numeric not null,
  unalloc_disc_net   numeric not null,
  primary key (business_date, restaurant_id)
);
create index if not exists idx_menu_daily_recon_rest_date
  on analytics.menu_daily_recon (restaurant_id, business_date);
alter table analytics.menu_daily_recon owner to postgres;
revoke all on table analytics.menu_daily_recon from public, anon, authenticated, service_role;

create table if not exists analytics.menu_daily_items (
  business_date         date    not null,
  restaurant_id         int     not null,
  raw_item              text    not null,
  non_dish_bucket       text,
  qty                   numeric not null,
  raw_gross             numeric not null,
  alloc_disc            numeric not null,
  post_disc_gross       numeric not null,
  post_disc_net         numeric not null,
  list_net_weighted_sum numeric not null
);
create index if not exists idx_menu_daily_items_date_rest
  on analytics.menu_daily_items (business_date, restaurant_id);
create index if not exists idx_menu_daily_items_rest_date
  on analytics.menu_daily_items (restaurant_id, business_date);
alter table analytics.menu_daily_items owner to postgres;
revoke all on table analytics.menu_daily_items from public, anon, authenticated, service_role;

create table if not exists analytics.menu_daily_attach (
  business_date    date    not null,
  restaurant_id    int     not null,
  channel          text    not null,
  total_rc         int     not null,
  main_rc          int     not null,
  main_with_guests int     not null,
  -- drink
  drink_rc         int     not null,
  drink_rev_w_net  numeric not null,
  drink_rev_w_gr   numeric not null,
  drink_rev_wo_net numeric not null,
  drink_rev_wo_gr  numeric not null,
  drink_rc_w_g     int     not null,
  drink_rc_wo_g    int     not null,
  drink_guests_w   numeric not null,
  drink_guests_wo  numeric not null,
  drink_rg_w_net   numeric not null,
  drink_rg_w_gr    numeric not null,
  drink_rg_wo_net  numeric not null,
  drink_rg_wo_gr   numeric not null,
  -- side
  side_rc          int     not null,
  side_rev_w_net   numeric not null,
  side_rev_w_gr    numeric not null,
  side_rev_wo_net  numeric not null,
  side_rev_wo_gr   numeric not null,
  side_rc_w_g      int     not null,
  side_rc_wo_g     int     not null,
  side_guests_w    numeric not null,
  side_guests_wo   numeric not null,
  side_rg_w_net    numeric not null,
  side_rg_w_gr     numeric not null,
  side_rg_wo_net   numeric not null,
  side_rg_wo_gr    numeric not null,
  -- addon
  addon_rc         int     not null,
  addon_rev_w_net  numeric not null,
  addon_rev_w_gr   numeric not null,
  addon_rev_wo_net numeric not null,
  addon_rev_wo_gr  numeric not null,
  addon_rc_w_g     int     not null,
  addon_rc_wo_g    int     not null,
  addon_guests_w   numeric not null,
  addon_guests_wo  numeric not null,
  addon_rg_w_net   numeric not null,
  addon_rg_w_gr    numeric not null,
  addon_rg_wo_net  numeric not null,
  addon_rg_wo_gr   numeric not null,
  primary key (business_date, restaurant_id, channel)
);
create index if not exists idx_menu_daily_attach_rest_date
  on analytics.menu_daily_attach (restaurant_id, business_date);
alter table analytics.menu_daily_attach owner to postgres;
revoke all on table analytics.menu_daily_attach from public, anon, authenticated, service_role;

create table if not exists analytics.menu_daily_item_rc (
  business_date date not null,
  restaurant_id int  not null,
  item_id       int  not null,
  rc_cnt        int  not null,
  primary key (business_date, restaurant_id, item_id)
);
create index if not exists idx_menu_daily_item_rc_rest_date
  on analytics.menu_daily_item_rc (restaurant_id, business_date);
alter table analytics.menu_daily_item_rc owner to postgres;
revoke all on table analytics.menu_daily_item_rc from public, anon, authenticated, service_role;

create table if not exists analytics.menu_daily_pairs (
  business_date date not null,
  restaurant_id int  not null,
  item_a_id     int  not null,
  item_b_id     int  not null,
  co_cnt        int  not null
);
create index if not exists idx_menu_daily_pairs_date
  on analytics.menu_daily_pairs (business_date);
create index if not exists idx_menu_daily_pairs_rest_date
  on analytics.menu_daily_pairs (restaurant_id, business_date);
alter table analytics.menu_daily_pairs owner to postgres;
revoke all on table analytics.menu_daily_pairs from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. Incremental refresh helper: analytics._refresh_menu_summaries(p_force_full)
--    Detects added / changed / removed (restaurant_id, business_date) buckets via receipt
--    fingerprint (count, total, discount, max receipt id). Rebuilds ONLY dirty days in one pass.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._refresh_menu_summaries(
  p_force_full boolean default false
)
returns void
language plpgsql security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_dirty_cnt int;
begin
  -- Stage 1: Fingerprint live non-storno receipts per (restaurant_id, business_date)
  drop table if exists pg_temp._mm_live_fp;
  create temp table _mm_live_fp on commit drop as
  select
    r.restaurant_id,
    date(timezone('Europe/Budapest', w.opened_at)) as bdate,
    count(*)::int as fp_rc_count,
    coalesce(sum(r.total), 0) as fp_rc_total,
    coalesce(sum(coalesce(r.discount, 0)), 0) as fp_rc_discount,
    coalesce(max(r.id), 0)::bigint as fp_rc_max_id
  from fruitsys.receipts r
  join fruitsys.workdays w
    on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
  where not r.is_storno
  group by 1, 2;

  -- Remove deleted (restaurant_id, business_date) buckets no longer present in live receipts
  delete from analytics.menu_daily_items t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );
  delete from analytics.menu_daily_attach t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );
  delete from analytics.menu_daily_item_rc t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );
  delete from analytics.menu_daily_pairs t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );
  delete from analytics.menu_daily_recon t
  where not exists (
    select 1 from pg_temp._mm_live_fp f
    where f.restaurant_id = t.restaurant_id and f.bdate = t.business_date
  );

  -- Identify dirty (new or changed) (restaurant_id, business_date) buckets
  drop table if exists pg_temp._mm_dirty;
  create temp table _mm_dirty on commit drop as
  select f.*
  from pg_temp._mm_live_fp f
  left join analytics.menu_daily_recon r
    on r.business_date = f.bdate and r.restaurant_id = f.restaurant_id
  where p_force_full
     or r.business_date is null
     or r.fp_rc_count    is distinct from f.fp_rc_count
     or r.fp_rc_total    is distinct from f.fp_rc_total
     or r.fp_rc_discount is distinct from f.fp_rc_discount
     or r.fp_rc_max_id   is distinct from f.fp_rc_max_id;

  select count(*) into v_dirty_cnt from pg_temp._mm_dirty;
  if v_dirty_cnt = 0 then
    return;
  end if;

  -- Clear stale rows for dirty days
  if p_force_full then
    delete from analytics.menu_daily_items;
    delete from analytics.menu_daily_attach;
    delete from analytics.menu_daily_item_rc;
    delete from analytics.menu_daily_pairs;
    delete from analytics.menu_daily_recon;
  else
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

  -- Upsert canonical dish dictionary (keeping shortest clean display name)
  insert into analytics.menu_canon_dict (canon_key, canon_display, major_group)
  select distinct on (canon_key)
    canon_key,
    canon_display,
    major_group
  from pg_temp._mm_dict
  where not is_sub
    and non_dish_bucket is null
    and canon_key <> ''
  order by canon_key, length(canon_display) asc, canon_display asc
  on conflict (canon_key) do update
    set canon_display = case
          when length(excluded.canon_display) < length(analytics.menu_canon_dict.canon_display)
          then excluded.canon_display
          else analytics.menu_canon_dict.canon_display
        end;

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

  -- Populate menu_daily_recon (combining fingerprint + receipt totals + unalloc_disc + pair_rc)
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
end $$;

alter function analytics._refresh_menu_summaries(boolean) owner to postgres;
revoke all on function analytics._refresh_menu_summaries(boolean) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 4. Update analytics.refresh_all() based strictly on live production definition
--    (adds incremental menu summary refresh; keeps all 9 MVs + rebuild_dq_flags intact)
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.refresh_all()
returns void
language plpgsql security definer
set search_path = analytics, sync_ops, public
as $$
begin
  refresh materialized view analytics.mv_sales_daily;
  refresh materialized view analytics.mv_sales_items;
  refresh materialized view analytics.mv_sales_hourly;
  refresh materialized view analytics.mv_sales_slot_daily;
  refresh materialized view analytics.mv_purchases;
  refresh materialized view analytics.mv_ingredient_prices;
  refresh materialized view analytics.mv_price_outliers;
  refresh materialized view analytics.mv_stock_valuation;
  refresh materialized view analytics.mv_stock_movements;
  perform analytics.rebuild_dq_flags();
  perform analytics._refresh_menu_summaries(false);
end $$;

alter function analytics.refresh_all() owner to postgres;
revoke all on function analytics.refresh_all() from public, anon, authenticated, service_role;
grant execute on function analytics.refresh_all() to fruitsys_sync;

-- ------------------------------------------------------------------------------------------------
-- 5. Optimized analytics.menu_matrix() with Store-Scoped Medians
--    * Reads daily summary tables + joins LIVE fruitsys.products & fruitsys.cost_calc.
--    * Classifies every dish strictly against its OWN store's same-major-group median
--      (restaurant_id, major_group) and its OWN store's open-day thresholds, guaranteeing
--      100% identical quadrant assignment between Group view and Single-Store view.
--    * Flags any (store, major_group) with < 8 comparable verified dishes as store_low_sample.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.menu_matrix(
  p_from           date    default null,
  p_to             date    default null,
  p_net            boolean default true,
  p_days           int     default null,
  p_restaurant_id  int     default null,
  p_merge_channels boolean default true
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_allowed      int[];
  v_rest         int[];
  v_rest_name    text;
  v_from         date;
  v_to           date;
  v_latest       date;
  v_cal_days     int;
  v_result       jsonb;
begin
  -- Role & store scope gate (42501 for disallowed roles / unauthenticated / cross-store)
  v_allowed := analytics.scope_restaurants();

  if p_restaurant_id is not null then
    if not (p_restaurant_id = any(v_allowed)) then
      raise exception 'restaurant % is outside caller scope', p_restaurant_id
        using errcode = '42501';
    end if;
    v_rest := array[p_restaurant_id];
  else
    v_rest := v_allowed;
  end if;

  if cardinality(v_rest) = 1 then
    select mr.restaurant_name into v_rest_name
    from sync_ops.map_restaurants mr
    where mr.fruitsys_restaurant_id = v_rest[1]
    limit 1;
  else
    v_rest_name := null;
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

  v_latest   := analytics.latest_complete_business_date(v_rest);
  v_cal_days := case when v_from is not null and v_to is not null then (v_to - v_from) + 1 else 0 end;

  if v_from is null or v_to is null or coalesce(cardinality(v_rest), 0) = 0 then
    return jsonb_build_object(
      'from', v_from, 'to', v_to, 'net', p_net,
      'latest_complete_date', v_latest,
      'restaurant_id', p_restaurant_id, 'restaurant_name', v_rest_name,
      'store_count', coalesce(cardinality(v_rest), 0),
      'merge_channels', p_merge_channels,
      'window_open_days', 0, 'calendar_days', coalesce(v_cal_days, 0),
      'thresholds', jsonb_build_object(
        'low_cost_pct', 5, 'high_cost_pct', 100,
        'min_sold_days', 7, 'min_qty', 10,
        'median_method', 'store_same_group_median',
        'min_store_comparable', 8,
        'unverified_warn_pct', 30
      ),
      'reconciliation', jsonb_build_object(
        'overview_total', 0, 'internal_tabs', 0, 'regular_total', 0,
        'verified_dishes', 0, 'unverified_dishes', 0,
        'service_fee', 0, 'pos_tips', 0, 'packaging_deposit', 0,
        'merch_voucher_other', 0, 'unallocated_discount', 0,
        'rounding_and_unparsed', 0,
        'raw_dish_gross_before_discount', 0, 'allocated_dish_discount', 0,
        'overview_receipts', 0, 'internal_receipts', 0, 'regular_receipts', 0
      ),
      'unverified_summary', jsonb_build_object(
        'total_dish_revenue', 0,
        'verified_revenue', 0, 'verified_share_pct', 0, 'verified_count', 0,
        'total_unverified_revenue', 0, 'total_unverified_share_pct', 0, 'total_unverified_count', 0,
        'set_menu_revenue', 0, 'set_menu_share_pct', 0, 'set_menu_count', 0,
        'other_unverified_revenue', 0, 'other_unverified_share_pct', 0, 'other_unverified_count', 0,
        'over_30_pct_warning', false,
        'by_reason', '[]'::jsonb
      ),
      'groups', '[]'::jsonb,
      'matrix_items', '[]'::jsonb,
      'unverified_items', '[]'::jsonb
    );
  end if;

  with
  store_names as materialized (
    select fruitsys_restaurant_id as restaurant_id, restaurant_name
    from sync_ops.map_restaurants
    where fruitsys_restaurant_id = any(v_rest)
  ),
  win_recon_rows as materialized (
    select *
    from analytics.menu_daily_recon
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
  ),
  win_stats as materialized (
    select
      count(distinct business_date)::int as open_days,
      coalesce(sum(overview_rc), 0)::bigint as overview_rc,
      coalesce(sum(internal_rc), 0)::bigint as internal_rc,
      coalesce(sum(regular_rc), 0)::bigint as regular_rc,
      coalesce(sum(overview_gross), 0) as overview_gross,
      coalesce(sum(overview_net), 0) as overview_net,
      coalesce(sum(internal_gross), 0) as internal_gross,
      coalesce(sum(internal_net), 0) as internal_net,
      coalesce(sum(regular_gross), 0) as regular_gross,
      coalesce(sum(regular_net), 0) as regular_net,
      coalesce(sum(unalloc_disc_gross), 0) as unalloc_gross,
      coalesce(sum(unalloc_disc_net), 0) as unalloc_net
    from win_recon_rows
  ),
  -- Per-store open-day thresholds (guarantees Group == Single-Store classification!)
  store_thresh as materialized (
    select
      restaurant_id,
      count(distinct business_date)::int as open_days,
      case
        when count(distinct business_date) >= 35 then 7
        when count(distinct business_date) >= 14 then greatest(3, ceil(count(distinct business_date) * 0.20)::int)
        when count(distinct business_date) >= 7  then 2
        else 1
      end as min_sold_days,
      case
        when count(distinct business_date) >= 30 then 10
        when count(distinct business_date) >= 14 then 5
        when count(distinct business_date) >= 7  then 3
        else 1
      end as min_qty
    from win_recon_rows
    group by restaurant_id
  ),
  win_thresh as materialized (
    select
      open_days,
      case
        when open_days >= 35 then 7
        when open_days >= 14 then greatest(3, ceil(open_days * 0.20)::int)
        when open_days >= 7  then 2
        else 1
      end as min_sold_days,
      case
        when open_days >= 30 then 10
        when open_days >= 14 then 5
        when open_days >= 7  then 3
        else 1
      end as min_qty
    from win_stats
  ),
  -- Live product + cost_calc lookup (reflects recipe edits immediately)
  prod_exact as materialized (
    select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))))
      p.restaurant_id,
      p.id as product_id,
      p.category,
      p.ntak_category,
      c.cost_net,
      lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))) as k_exact
    from fruitsys.products p
    left join fruitsys.cost_calc c
      on c.restaurant_id = p.restaurant_id and c.kind = 1 and c.product_id = p.id
    where p.restaurant_id = any(v_rest)
    order by p.restaurant_id,
             lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))),
             coalesce(p.inactive, false) asc,
             p.id desc
  ),
  prod_meta_only as materialized (
    select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))))
      p.restaurant_id,
      p.category,
      p.ntak_category,
      lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))) as k_name
    from fruitsys.products p
    where p.restaurant_id = any(v_rest)
    order by p.restaurant_id,
             lower(trim(regexp_replace(p.name, '\s+', ' ', 'g'))),
             coalesce(p.inactive, false) asc,
             p.id desc
  ),
  -- Scan pre-aggregated daily items for window
  win_items as materialized (
    select
      business_date,
      restaurant_id,
      raw_item,
      non_dish_bucket,
      qty,
      raw_gross,
      alloc_disc,
      post_disc_gross,
      post_disc_net,
      list_net_weighted_sum
    from analytics.menu_daily_items
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
  ),
  -- Non-dish reconciliation buckets
  non_dish_agg as materialized (
    select
      coalesce(sum(post_disc_gross) filter (where non_dish_bucket = 'service_fee'), 0) as sf_gross,
      coalesce(sum(post_disc_net)   filter (where non_dish_bucket = 'service_fee'), 0) as sf_net,
      coalesce(sum(post_disc_gross) filter (where non_dish_bucket = 'pos_tip'), 0) as tip_gross,
      coalesce(sum(post_disc_net)   filter (where non_dish_bucket = 'pos_tip'), 0) as tip_net,
      coalesce(sum(post_disc_gross) filter (where non_dish_bucket = 'packaging_deposit'), 0) as pkg_gross,
      coalesce(sum(post_disc_net)   filter (where non_dish_bucket = 'packaging_deposit'), 0) as pkg_net,
      coalesce(sum(post_disc_gross) filter (where non_dish_bucket = 'merch_voucher_other'), 0) as merch_gross,
      coalesce(sum(post_disc_net)   filter (where non_dish_bucket = 'merch_voucher_other'), 0) as merch_net,
      coalesce(sum(raw_gross)       filter (where non_dish_bucket is null), 0) as dish_raw_gross,
      coalesce(sum(alloc_disc)      filter (where non_dish_bucket is null), 0) as dish_alloc_disc
    from win_items
  ),
  -- Aggregate dish daily rows by (restaurant_id, raw_item) first (~500-2000 rows)
  raw_dish_agg as materialized (
    select
      restaurant_id,
      raw_item,
      sum(qty) as qty,
      min(business_date) as first_sold_date,
      max(business_date) as last_sold_date,
      sum(raw_gross) as raw_gross,
      sum(alloc_disc) as alloc_disc,
      sum(post_disc_gross) as gross,
      sum(post_disc_net) as net_rev,
      sum(list_net_weighted_sum) / nullif(sum(qty), 0) as list_net_price,
      lower(trim(regexp_replace(raw_item, '\s+', ' ', 'g'))) as k_norm
    from win_items
    where non_dish_bucket is null
    group by 1, 2
  ),
  -- Join LIVE products & cost_calc on the small distinct-item set
  dish_variants as materialized (
    select
      d.restaurant_id,
      coalesce(sn.restaurant_name, 'Store #' || d.restaurant_id::text) as store_name,
      d.raw_item,
      analytics._menu_canon_name(d.raw_item) as canon_display,
      lower(analytics._menu_canon_name(d.raw_item)) as canon_key,
      case when p_merge_channels then lower(analytics._menu_canon_name(d.raw_item)) else lower(d.raw_item) end as group_item_key,
      analytics._menu_item_channel(d.raw_item) as item_channel,
      pe.product_id,
      coalesce(pe.category, pm.category) as category,
      coalesce(pe.ntak_category, pm.ntak_category) as ntak_category,
      analytics._menu_major_group(
        coalesce(pe.ntak_category, pm.ntak_category),
        coalesce(pe.category, pm.category),
        d.raw_item
      ) as major_group,
      analytics._menu_is_set_menu(coalesce(pe.ntak_category, pm.ntak_category), d.raw_item) as is_set_menu,
      pe.cost_net,
      d.qty,
      d.first_sold_date,
      d.last_sold_date,
      d.raw_gross,
      d.alloc_disc,
      d.gross,
      d.net_rev,
      d.list_net_price
    from raw_dish_agg d
    left join store_names sn on sn.restaurant_id = d.restaurant_id
    left join prod_exact pe
      on pe.restaurant_id = d.restaurant_id and pe.k_exact = d.k_norm
    left join prod_meta_only pm
      on pe.product_id is null
     and pm.restaurant_id = d.restaurant_id
     and pm.k_name = lower(trim(regexp_replace(d.k_norm, '\s+(kis\s+adag|adag|db|dl|l|\d+dl|\d+ml|0,\d+l)$', '', 'i')))
  ),
  variant_cls as materialized (
    select
      v.*,
      case
        when v.is_set_menu then 'set_menu'
        when v.product_id is null or v.cost_net is null then 'missing_cost'
        when v.cost_net <= 0 then 'zero_cost'
        when v.list_net_price > 0 and v.cost_net >= v.list_net_price then 'cost_gte_price'
        when v.list_net_price > 0 and (v.cost_net / v.list_net_price) < 0.05 then 'cost_too_low'
        else 'ok'
      end as v_status
    from dish_variants v
  ),
  -- Exact distinct sold_days across merged channels (via raw_item -> group_item_key map)
  item_key_map as materialized (
    select restaurant_id, raw_item, group_item_key
    from dish_variants
  ),
  dish_days as materialized (
    select
      w.restaurant_id,
      m.group_item_key,
      count(distinct w.business_date)::int as sold_days
    from win_items w
    join item_key_map m on m.restaurant_id = w.restaurant_id and m.raw_item = w.raw_item
    where w.non_dish_bucket is null
    group by 1, 2
  ),
  dish_primary as materialized (
    select distinct on (restaurant_id, group_item_key)
      restaurant_id,
      group_item_key,
      case when p_merge_channels then canon_display else raw_item end as display_name,
      category,
      ntak_category,
      major_group
    from variant_cls
    order by restaurant_id, group_item_key,
             (item_channel = 'dine_in') desc,
             net_rev desc
  ),
  dish_agg as materialized (
    select
      v.restaurant_id,
      max(v.store_name) as store_name,
      v.group_item_key,
      dp.display_name,
      dp.category,
      dp.ntak_category,
      dp.major_group,
      count(*)::int as variant_count,
      sum(v.qty) as qty,
      min(v.first_sold_date) as first_sold_date,
      max(v.last_sold_date) as last_sold_date,
      sum(v.raw_gross) as raw_gross,
      sum(v.alloc_disc) as alloc_disc,
      sum(v.gross) as gross,
      sum(v.net_rev) as net_rev,
      sum(v.qty * v.list_net_price) / nullif(sum(v.qty), 0) as list_net_price,
      case
        when bool_or(v.v_status = 'set_menu') then 'set_menu'
        when count(*) > 1
         and bool_or(coalesce(v.cost_net, 0) > 0)
         and bool_or(v.v_status <> 'ok')
         and count(distinct case when coalesce(v.cost_net, 0) > 0 then round(v.cost_net, 2) else 0 end) > 1
          then 'channel_cost_mismatch'
        when bool_or(v.v_status = 'cost_gte_price') then 'cost_gte_price'
        when bool_or(v.v_status = 'cost_too_low') then 'cost_too_low'
        when bool_or(v.v_status = 'zero_cost') then 'zero_cost'
        when bool_or(v.v_status = 'missing_cost') then 'missing_cost'
        else 'ok'
      end as status,
      case
        when bool_and(v.v_status = 'ok')
        then sum(v.qty * v.cost_net) / nullif(sum(v.qty), 0)
        when count(distinct round(v.cost_net, 2)) = 1 and max(v.cost_net) is not null
        then max(v.cost_net)
        else null
      end as unit_cost_net,
      (
        bool_and(v.v_status = 'ok')
        and count(*) > 1
        and max(v.cost_net) > 0
        and ((max(v.cost_net) - min(v.cost_net)) / max(v.cost_net)) > 0.05
      ) as has_channel_cost_spread,
      jsonb_agg(jsonb_build_object(
        'channel', v.item_channel,
        'raw_item', v.raw_item,
        'qty', round(v.qty, 1),
        'revenue', round(case when p_net then v.net_rev else v.gross end),
        'revenue_net', round(v.net_rev),
        'revenue_gross', round(v.gross),
        'list_net_price', round(v.list_net_price),
        'unit_cost_net', case when v.cost_net is not null then round(v.cost_net, 1) else null end,
        'unit_margin_net', case
          when v.v_status = 'ok' and v.qty > 0 then round((v.net_rev / v.qty) - v.cost_net)
          else null
        end,
        'cost_ratio_list_pct', case
          when v.cost_net is not null and v.cost_net > 0 and v.list_net_price > 0
          then round(v.cost_net / v.list_net_price * 100, 1)
          else null
        end,
        'cost_status', v.v_status
      ) order by v.net_rev desc) as variants
    from variant_cls v
    join dish_primary dp
      on dp.restaurant_id = v.restaurant_id and dp.group_item_key = v.group_item_key
    group by v.restaurant_id, v.group_item_key, dp.display_name, dp.category, dp.ntak_category, dp.major_group
  ),
  dish_full as materialized (
    select
      a.*,
      coalesce(dd.sold_days, 0) as sold_days,
      case when a.qty > 0 then a.net_rev / a.qty else 0 end as avg_net_price,
      case when a.qty > 0 then a.gross / a.qty else 0 end as avg_gross_price,
      case
        when a.status = 'ok' and a.qty > 0 and a.unit_cost_net is not null
        then (a.net_rev / a.qty) - a.unit_cost_net
        else null
      end as unit_margin_net,
      case
        when a.status = 'ok' and a.net_rev > 0 and a.unit_cost_net is not null
        then ((a.net_rev - a.qty * a.unit_cost_net) / a.net_rev) * 100
        else null
      end as margin_pct,
      case
        when a.status = 'ok' and a.unit_cost_net is not null
        then a.net_rev - (a.qty * a.unit_cost_net)
        else null
      end as total_margin_net,
      case
        when a.unit_cost_net is not null and a.unit_cost_net > 0 and a.list_net_price > 0
        then (a.unit_cost_net / a.list_net_price) * 100
        else null
      end as cost_ratio_list_pct,
      -- Strictly per-store open_days threshold so Group == Single-Store
      (
        coalesce(st.open_days, 0) >= 7 and (
          coalesce(dd.sold_days, 0) < coalesce(st.min_sold_days, 1)
          or a.qty < coalesce(st.min_qty, 1)
          or (coalesce(st.open_days, 0) >= 21 and a.first_sold_date >= (v_to - 13) and coalesce(dd.sold_days, 0) < 10)
        )
      ) as is_insufficient
    from dish_agg a
    left join dish_days dd
      on dd.restaurant_id = a.restaurant_id and dd.group_item_key = a.group_item_key
    left join store_thresh st
      on st.restaurant_id = a.restaurant_id
  ),
  -- Store-scoped medians per (restaurant_id, major_group)
  store_group_medians as materialized (
    select
      d.restaurant_id,
      max(d.store_name) as store_name,
      d.major_group,
      count(*) filter (where d.status = 'ok')::int as verified_count,
      count(*) filter (where d.status = 'ok' and not d.is_insufficient)::int as comparable_count,
      (count(*) filter (where d.status = 'ok' and not d.is_insufficient) < 8) as store_low_sample,
      coalesce(
        percentile_cont(0.5) within group (order by d.qty) filter (where d.status = 'ok' and not d.is_insufficient),
        percentile_cont(0.5) within group (order by d.qty) filter (where d.status = 'ok')
      ) as median_qty,
      coalesce(
        percentile_cont(0.5) within group (order by d.unit_margin_net) filter (where d.status = 'ok' and not d.is_insufficient),
        percentile_cont(0.5) within group (order by d.unit_margin_net) filter (where d.status = 'ok')
      ) as median_unit_margin
    from dish_full d
    where d.status = 'ok'
    group by d.restaurant_id, d.major_group
  ),
  matrix_scored as materialized (
    select
      d.*,
      sgm.median_qty as store_median_qty,
      sgm.median_unit_margin as store_median_unit_margin,
      sgm.comparable_count as store_comparable_count,
      sgm.store_low_sample,
      case when sgm.median_qty > 0 then d.qty / sgm.median_qty else null end as rel_qty,
      case when sgm.median_unit_margin > 0 then d.unit_margin_net / sgm.median_unit_margin else null end as rel_unit_margin,
      case
        when d.is_insufficient then 'insufficient_data'
        when d.qty >= sgm.median_qty and d.unit_margin_net >= sgm.median_unit_margin then 'star'
        when d.qty >= sgm.median_qty and d.unit_margin_net <  sgm.median_unit_margin then 'plowhorse'
        when d.qty <  sgm.median_qty and d.unit_margin_net >= sgm.median_unit_margin then 'puzzle'
        else 'dog'
      end as quadrant
    from dish_full d
    join store_group_medians sgm
      on sgm.restaurant_id = d.restaurant_id and sgm.major_group = d.major_group
    where d.status = 'ok'
  ),
  dish_totals as materialized (
    select
      coalesce(sum(gross), 0) as total_dish_gross,
      coalesce(sum(net_rev), 0) as total_dish_net,
      coalesce(sum(gross) filter (where status = 'ok'), 0) as ver_gross,
      coalesce(sum(net_rev) filter (where status = 'ok'), 0) as ver_net,
      count(*) filter (where status = 'ok')::int as ver_cnt,
      coalesce(sum(gross) filter (where status <> 'ok'), 0) as unv_gross,
      coalesce(sum(net_rev) filter (where status <> 'ok'), 0) as unv_net,
      count(*) filter (where status <> 'ok')::int as unv_cnt,
      coalesce(sum(gross) filter (where status = 'set_menu'), 0) as set_gross,
      coalesce(sum(net_rev) filter (where status = 'set_menu'), 0) as set_net,
      count(*) filter (where status = 'set_menu')::int as set_cnt,
      coalesce(sum(gross) filter (where status <> 'ok' and status <> 'set_menu'), 0) as oth_unv_gross,
      coalesce(sum(net_rev) filter (where status <> 'ok' and status <> 'set_menu'), 0) as oth_unv_net,
      count(*) filter (where status <> 'ok' and status <> 'set_menu')::int as oth_unv_cnt
    from dish_full
  ),
  recon as materialized (
    select
      round(case when p_net then ws.overview_net else ws.overview_gross end) as overview_total,
      round(case when p_net then ws.internal_net else ws.internal_gross end) as internal_tabs,
      round(case when p_net then ws.overview_net else ws.overview_gross end)
        - round(case when p_net then ws.internal_net else ws.internal_gross end) as regular_total,
      round(case when p_net then dt.ver_net else dt.ver_gross end) as verified_dishes,
      round(case when p_net then dt.unv_net else dt.unv_gross end) as unverified_dishes,
      round(case when p_net then nd.sf_net else nd.sf_gross end) as service_fee,
      round(case when p_net then nd.tip_net else nd.tip_gross end) as pos_tips,
      round(case when p_net then nd.pkg_net else nd.pkg_gross end) as packaging_deposit,
      round(case when p_net then nd.merch_net else nd.merch_gross end) as merch_voucher_other,
      round(case when p_net then ws.unalloc_net else ws.unalloc_gross end) as unallocated_discount,
      round(nd.dish_raw_gross) as raw_dish_gross_before_discount,
      round(nd.dish_alloc_disc) as allocated_dish_discount,
      ws.overview_rc,
      ws.internal_rc,
      ws.regular_rc
    from win_stats ws
    cross join dish_totals dt
    cross join non_dish_agg nd
  ),
  reason_rows as (
    select
      r.ord,
      r.reason,
      count(d.group_item_key)::int as item_count,
      round(coalesce(sum(case when p_net then d.net_rev else d.gross end), 0)) as revenue,
      round(coalesce(sum(d.net_rev), 0)) as revenue_net,
      round(coalesce(sum(d.gross), 0)) as revenue_gross,
      case
        when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
        then round(
          coalesce(sum(case when p_net then d.net_rev else d.gross end), 0)
          / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 1
        )
        else 0
      end as share_pct
    from (values
      (1, 'zero_cost'),
      (2, 'set_menu'),
      (3, 'cost_too_low'),
      (4, 'cost_gte_price'),
      (5, 'channel_cost_mismatch'),
      (6, 'missing_cost')
    ) r(ord, reason)
    left join dish_full d on d.status = r.reason
    cross join dish_totals dt
    group by r.ord, r.reason, dt.total_dish_net, dt.total_dish_gross
  ),
  store_med_json as (
    select
      major_group,
      jsonb_agg(jsonb_build_object(
        'restaurant_id', restaurant_id,
        'store_name', store_name,
        'verified_count', verified_count,
        'comparable_count', comparable_count,
        'low_sample', store_low_sample,
        'median_qty', round(median_qty::numeric, 1),
        'median_unit_margin', round(median_unit_margin::numeric)
      ) order by restaurant_id) as store_medians,
      coalesce(bool_or(store_low_sample), false) as has_low_sample_store
    from store_group_medians
    group by major_group
  ),
  group_rows as (
    select
      g.ord,
      g.major_group,
      count(m.group_item_key)::int as verified_count,
      count(m.group_item_key) filter (where m.quadrant = 'star')::int as star_count,
      count(m.group_item_key) filter (where m.quadrant = 'plowhorse')::int as plowhorse_count,
      count(m.group_item_key) filter (where m.quadrant = 'puzzle')::int as puzzle_count,
      count(m.group_item_key) filter (where m.quadrant = 'dog')::int as dog_count,
      count(m.group_item_key) filter (where m.quadrant = 'insufficient_data')::int as insufficient_count,
      -- Single store: expose that store's exact median; multi-store group: null (use store_medians!)
      case when cardinality(v_rest) = 1 then round(max(m.store_median_qty)::numeric, 1) else null end as median_qty,
      case when cardinality(v_rest) = 1 then round(max(m.store_median_unit_margin)::numeric) else null end as median_unit_margin,
      coalesce(sm.store_medians, '[]'::jsonb) as store_medians,
      coalesce(sm.has_low_sample_store, false) as has_low_sample_store,
      round(coalesce(sum(case when p_net then m.net_rev else m.gross end), 0)) as revenue,
      round(coalesce(sum(m.net_rev), 0)) as revenue_net,
      round(coalesce(sum(m.total_margin_net), 0)) as total_margin_net
    from (values (1, 'mains'), (2, 'sides_desserts'), (3, 'drinks')) g(ord, major_group)
    left join matrix_scored m on m.major_group = g.major_group
    left join store_med_json sm on sm.major_group = g.major_group
    group by g.ord, g.major_group, sm.store_medians, sm.has_low_sample_store
  )
  select jsonb_build_object(
    'from', v_from,
    'to', v_to,
    'net', p_net,
    'latest_complete_date', v_latest,
    'restaurant_id', p_restaurant_id,
    'restaurant_name', v_rest_name,
    'store_count', cardinality(v_rest),
    'merge_channels', p_merge_channels,
    'window_open_days', (select open_days from win_thresh),
    'calendar_days', v_cal_days,
    'thresholds', (
      select jsonb_build_object(
        'low_cost_pct', 5,
        'high_cost_pct', 100,
        'min_sold_days', t.min_sold_days,
        'min_qty', t.min_qty,
        'median_method', 'store_same_group_median',
        'min_store_comparable', 8,
        'unverified_warn_pct', 30
      ) from win_thresh t
    ),
    'reconciliation', (
      select jsonb_build_object(
        'overview_total', r.overview_total,
        'internal_tabs', r.internal_tabs,
        'regular_total', r.regular_total,
        'verified_dishes', r.verified_dishes,
        'unverified_dishes', r.unverified_dishes,
        'service_fee', r.service_fee,
        'pos_tips', r.pos_tips,
        'packaging_deposit', r.packaging_deposit,
        'merch_voucher_other', r.merch_voucher_other,
        'unallocated_discount', r.unallocated_discount,
        'rounding_and_unparsed', r.regular_total - (
          r.verified_dishes + r.unverified_dishes + r.service_fee + r.pos_tips
          + r.packaging_deposit + r.merch_voucher_other + r.unallocated_discount
        ),
        'raw_dish_gross_before_discount', r.raw_dish_gross_before_discount,
        'allocated_dish_discount', r.allocated_dish_discount,
        'overview_receipts', r.overview_rc,
        'internal_receipts', r.internal_rc,
        'regular_receipts', r.regular_rc
      ) from recon r
    ),
    'unverified_summary', (
      select jsonb_build_object(
        'total_dish_revenue', round(case when p_net then dt.total_dish_net else dt.total_dish_gross end),
        'verified_revenue', round(case when p_net then dt.ver_net else dt.ver_gross end),
        'verified_share_pct', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then round((case when p_net then dt.ver_net else dt.ver_gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 1)
          else 0 end,
        'verified_count', dt.ver_cnt,
        'total_unverified_revenue', round(case when p_net then dt.unv_net else dt.unv_gross end),
        'total_unverified_share_pct', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then round((case when p_net then dt.unv_net else dt.unv_gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 1)
          else 0 end,
        'total_unverified_count', dt.unv_cnt,
        'set_menu_revenue', round(case when p_net then dt.set_net else dt.set_gross end),
        'set_menu_share_pct', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then round((case when p_net then dt.set_net else dt.set_gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 1)
          else 0 end,
        'set_menu_count', dt.set_cnt,
        'other_unverified_revenue', round(case when p_net then dt.oth_unv_net else dt.oth_unv_gross end),
        'other_unverified_share_pct', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then round((case when p_net then dt.oth_unv_net else dt.oth_unv_gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 1)
          else 0 end,
        'other_unverified_count', dt.oth_unv_cnt,
        'over_30_pct_warning', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then ((case when p_net then dt.unv_net else dt.unv_gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100) > 30
          else false end,
        'by_reason', coalesce((
          select jsonb_agg(jsonb_build_object(
            'reason', rr.reason,
            'item_count', rr.item_count,
            'revenue', rr.revenue,
            'revenue_net', rr.revenue_net,
            'revenue_gross', rr.revenue_gross,
            'share_pct', rr.share_pct
          ) order by rr.ord) from reason_rows rr
        ), '[]'::jsonb)
      ) from dish_totals dt
    ),
    'groups', coalesce((
      select jsonb_agg(jsonb_build_object(
        'major_group', gr.major_group,
        'verified_count', gr.verified_count,
        'star_count', gr.star_count,
        'plowhorse_count', gr.plowhorse_count,
        'puzzle_count', gr.puzzle_count,
        'dog_count', gr.dog_count,
        'insufficient_count', gr.insufficient_count,
        'median_qty', gr.median_qty,
        'median_unit_margin', gr.median_unit_margin,
        'store_medians', gr.store_medians,
        'has_low_sample_store', gr.has_low_sample_store,
        'revenue', gr.revenue,
        'revenue_net', gr.revenue_net,
        'total_margin_net', gr.total_margin_net
      ) order by gr.ord) from group_rows gr
    ), '[]'::jsonb),
    'matrix_items', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item_key', m.restaurant_id::text || ':' || m.group_item_key,
        'restaurant_id', m.restaurant_id,
        'store_name', m.store_name,
        'display_name', m.display_name,
        'major_group', m.major_group,
        'category', m.category,
        'ntak_category', m.ntak_category,
        'qty', round(m.qty, 1),
        'sold_days', m.sold_days,
        'first_sold_date', m.first_sold_date,
        'last_sold_date', m.last_sold_date,
        'is_insufficient', m.is_insufficient,
        'quadrant', m.quadrant,
        'store_median_qty', round(m.store_median_qty::numeric, 1),
        'store_median_unit_margin', round(m.store_median_unit_margin::numeric),
        'store_comparable_count', m.store_comparable_count,
        'store_low_sample', m.store_low_sample,
        'rel_qty', case when m.rel_qty is not null then round(m.rel_qty::numeric, 2) else null end,
        'rel_unit_margin', case when m.rel_unit_margin is not null then round(m.rel_unit_margin::numeric, 2) else null end,
        'revenue', round(case when p_net then m.net_rev else m.gross end),
        'revenue_net', round(m.net_rev),
        'revenue_gross', round(m.gross),
        'avg_net_price', round(m.avg_net_price),
        'avg_gross_price', round(m.avg_gross_price),
        'list_net_price', round(m.list_net_price),
        'unit_cost_net', round(m.unit_cost_net, 1),
        'unit_margin_net', round(m.unit_margin_net),
        'margin_pct', round(m.margin_pct, 1),
        'total_margin_net', round(m.total_margin_net),
        'cost_ratio_list_pct', round(m.cost_ratio_list_pct, 1),
        'variant_count', m.variant_count,
        'has_channel_cost_spread', m.has_channel_cost_spread,
        'variants', m.variants
      ) order by m.net_rev desc, m.qty desc) from matrix_scored m
    ), '[]'::jsonb),
    'unverified_items', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item_key', u.restaurant_id::text || ':' || u.group_item_key,
        'restaurant_id', u.restaurant_id,
        'store_name', u.store_name,
        'display_name', u.display_name,
        'major_group', u.major_group,
        'category', u.category,
        'ntak_category', u.ntak_category,
        'reason', u.status,
        'qty', round(u.qty, 1),
        'sold_days', u.sold_days,
        'revenue', round(case when p_net then u.net_rev else u.gross end),
        'revenue_net', round(u.net_rev),
        'revenue_gross', round(u.gross),
        'revenue_share_pct', case
          when (case when p_net then dt.total_dish_net else dt.total_dish_gross end) > 0
          then round((case when p_net then u.net_rev else u.gross end) / (case when p_net then dt.total_dish_net else dt.total_dish_gross end) * 100, 2)
          else 0 end,
        'list_net_price', round(u.list_net_price),
        'unit_cost_net', case when u.unit_cost_net is not null then round(u.unit_cost_net, 1) else null end,
        'cost_ratio_list_pct', case when u.cost_ratio_list_pct is not null then round(u.cost_ratio_list_pct, 1) else null end,
        'unit_margin_net', null,
        'margin_pct', null,
        'variant_count', u.variant_count,
        'variants', u.variants
      ) order by (case when p_net then u.net_rev else u.gross end) desc, u.qty desc)
      from dish_full u
      cross join dish_totals dt
      where u.status <> 'ok'
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end $$;

alter function analytics.menu_matrix(date, date, boolean, int, int, boolean) owner to postgres;
revoke all on function analytics.menu_matrix(date, date, boolean, int, int, boolean) from public, anon, authenticated, service_role;
grant execute on function analytics.menu_matrix(date, date, boolean, int, int, boolean) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 6. Optimized analytics.menu_attach_and_pairs() reading from daily summary tables
--    Runs in < 0.5s even on 12m and All-time windows under authenticated 8s statement_timeout.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.menu_attach_and_pairs(
  p_from          date    default null,
  p_to            date    default null,
  p_net           boolean default true,
  p_days          int     default null,
  p_restaurant_id int     default null,
  p_min_pair      int     default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_allowed      int[];
  v_rest         int[];
  v_rest_name    text;
  v_from         date;
  v_to           date;
  v_latest       date;
  v_result       jsonb;
begin
  -- Role & store scope gate (42501 for disallowed roles / unauthenticated / cross-store)
  v_allowed := analytics.scope_restaurants();

  if p_restaurant_id is not null then
    if not (p_restaurant_id = any(v_allowed)) then
      raise exception 'restaurant % is outside caller scope', p_restaurant_id
        using errcode = '42501';
    end if;
    v_rest := array[p_restaurant_id];
  else
    v_rest := v_allowed;
  end if;

  if cardinality(v_rest) = 1 then
    select mr.restaurant_name into v_rest_name
    from sync_ops.map_restaurants mr
    where mr.fruitsys_restaurant_id = v_rest[1]
    limit 1;
  else
    v_rest_name := null;
  end if;

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 90, v_rest) w;

  v_latest := analytics.latest_complete_business_date(v_rest);

  if v_from is null or v_to is null or coalesce(cardinality(v_rest), 0) = 0 then
    return jsonb_build_object(
      'from', v_from, 'to', v_to, 'net', p_net,
      'latest_complete_date', v_latest,
      'restaurant_id', p_restaurant_id, 'restaurant_name', v_rest_name,
      'store_count', coalesce(cardinality(v_rest), 0),
      'bucket_definitions', jsonb_build_object(
        'mains', jsonb_build_array('Étel - Főétel', 'Étel - Főétel körettel', 'Étel - Leves', 'Étel - Szendvics', 'Étel - Ételcsomag'),
        'drinks', jsonb_build_array('Alkoholos Ital - *', 'Helyben készített alkoholmentes ital - *', 'Nem helyben készített alkoholmentes ital - *'),
        'sides', jsonb_build_array('Étel - Előétel', 'Étel - Savanyúság/saláta', 'Étel - Snack', 'Étel - Desszert, sütemény, édesség', 'Étel - Kóstolóétel,kóstolófalat'),
        'addons', jsonb_build_array('Paid POS modifiers (is_sub with surcharge > 0, excl. chopsticks/packaging)', 'Étel - Köret, mártás', 'Category matching Extra')
      ),
      'attach_rows', '[]'::jsonb,
      'top_pairs', '[]'::jsonb,
      'pairs_meta', jsonb_build_object('min_co_receipts', coalesce(p_min_pair, 10), 'min_lift', 1.05, 'total_regular_receipts', 0, 'total_qualifying_pairs', 0)
    );
  end if;

  with
  store_names as materialized (
    select fruitsys_restaurant_id as restaurant_id, restaurant_name
    from sync_ops.map_restaurants
    where fruitsys_restaurant_id = any(v_rest)
  ),
  -- Attach rates aggregated directly from menu_daily_attach (< 5 ms for all time)
  attach_agg as (
    select
      restaurant_id,
      channel,
      sum(total_rc)::int as total_receipts,
      sum(main_rc)::int as main_receipts,
      sum(main_with_guests)::int as main_with_guests,
      -- drink
      sum(drink_rc)::int as drink_rc,
      sum(case when p_net then drink_rev_w_net else drink_rev_w_gr end)
        / nullif(sum(drink_rc), 0) as drink_chk_w,
      sum(case when p_net then drink_rev_wo_net else drink_rev_wo_gr end)
        / nullif(sum(main_rc - drink_rc), 0) as drink_chk_wo,
      sum(drink_guests_w) / nullif(sum(drink_rc_w_g), 0) as drink_g_w,
      sum(drink_guests_wo) / nullif(sum(drink_rc_wo_g), 0) as drink_g_wo,
      sum(case when p_net then drink_rg_w_net else drink_rg_w_gr end)
        / nullif(sum(drink_guests_w), 0) as drink_pg_w,
      sum(case when p_net then drink_rg_wo_net else drink_rg_wo_gr end)
        / nullif(sum(drink_guests_wo), 0) as drink_pg_wo,
      -- side
      sum(side_rc)::int as side_rc,
      sum(case when p_net then side_rev_w_net else side_rev_w_gr end)
        / nullif(sum(side_rc), 0) as side_chk_w,
      sum(case when p_net then side_rev_wo_net else side_rev_wo_gr end)
        / nullif(sum(main_rc - side_rc), 0) as side_chk_wo,
      sum(side_guests_w) / nullif(sum(side_rc_w_g), 0) as side_g_w,
      sum(side_guests_wo) / nullif(sum(side_rc_wo_g), 0) as side_g_wo,
      sum(case when p_net then side_rg_w_net else side_rg_w_gr end)
        / nullif(sum(side_guests_w), 0) as side_pg_w,
      sum(case when p_net then side_rg_wo_net else side_rg_wo_gr end)
        / nullif(sum(side_guests_wo), 0) as side_pg_wo,
      -- addon
      sum(addon_rc)::int as addon_rc,
      sum(case when p_net then addon_rev_w_net else addon_rev_w_gr end)
        / nullif(sum(addon_rc), 0) as addon_chk_w,
      sum(case when p_net then addon_rev_wo_net else addon_rev_wo_gr end)
        / nullif(sum(main_rc - addon_rc), 0) as addon_chk_wo,
      sum(addon_guests_w) / nullif(sum(addon_rc_w_g), 0) as addon_g_w,
      sum(addon_guests_wo) / nullif(sum(addon_rc_wo_g), 0) as addon_g_wo,
      sum(case when p_net then addon_rg_w_net else addon_rg_w_gr end)
        / nullif(sum(addon_guests_w), 0) as addon_pg_w,
      sum(case when p_net then addon_rg_wo_net else addon_rg_wo_gr end)
        / nullif(sum(addon_guests_wo), 0) as addon_pg_wo
    from analytics.menu_daily_attach
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
    group by grouping sets ((restaurant_id, channel), (channel))
    having restaurant_id is not null or cardinality(v_rest) > 1
  ),
  -- Store-level eligible receipt counts for stratified Lift
  store_rc_cnt as materialized (
    select restaurant_id, sum(pair_rc)::numeric as n_rc
    from analytics.menu_daily_recon
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
    group by restaurant_id
    having sum(pair_rc) > 0
  ),
  total_pair_rc as materialized (
    select
      coalesce(sum(n_rc), 0)::int as total_rc,
      coalesce(
        p_min_pair,
        greatest(5, least(20, floor(coalesce(sum(n_rc), 0) * 0.0015)::int))
      ) as min_co
    from store_rc_cnt
  ),
  -- Per-store item receipt frequencies
  store_item_freq as materialized (
    select restaurant_id, item_id, sum(rc_cnt)::numeric as cnt
    from analytics.menu_daily_item_rc
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
    group by 1, 2
  ),
  -- Per-store pair counts summed from compact integer daily table
  store_pairs as materialized (
    select restaurant_id, item_a_id, item_b_id, sum(co_cnt)::int as co_cnt
    from analytics.menu_daily_pairs
    where restaurant_id = any(v_rest)
      and business_date between v_from and v_to
    group by 1, 2, 3
  ),
  -- Filter to pairs meeting min_co BEFORE joining item frequencies & store names
  hot_pairs as materialized (
    select item_a_id, item_b_id, sum(co_cnt)::int as co_receipts
    from store_pairs
    group by 1, 2
    having sum(co_cnt) >= (select min_co from total_pair_rc)
  ),
  agg_pairs as materialized (
    select
      hp.item_a_id,
      hp.item_b_id,
      hp.co_receipts,
      sum(fa.cnt)::int as cnt_a,
      sum(fb.cnt)::int as cnt_b,
      sum(sr.n_rc)::int as eligible_receipts,
      sum((fa.cnt * fb.cnt) / nullif(sr.n_rc, 0)) as expected_co
    from hot_pairs hp
    join store_pairs sp on sp.item_a_id = hp.item_a_id and sp.item_b_id = hp.item_b_id
    join store_item_freq fa on fa.restaurant_id = sp.restaurant_id and fa.item_id = sp.item_a_id
    join store_item_freq fb on fb.restaurant_id = sp.restaurant_id and fb.item_id = sp.item_b_id
    join store_rc_cnt sr on sr.restaurant_id = sp.restaurant_id
    group by hp.item_a_id, hp.item_b_id, hp.co_receipts
  ),
  qualified_pairs as materialized (
    select
      ap.*,
      round((ap.co_receipts::numeric / nullif(ap.expected_co, 0)), 2) as lift,
      round(ap.co_receipts::numeric / nullif(ap.eligible_receipts, 0) * 100, 2) as support_pct,
      round(ap.co_receipts::numeric / nullif(ap.cnt_a, 0) * 100, 1) as conf_a_to_b_pct,
      round(ap.co_receipts::numeric / nullif(ap.cnt_b, 0) * 100, 1) as conf_b_to_a_pct
    from agg_pairs ap
    where ap.expected_co > 0
      and (ap.co_receipts::numeric / ap.expected_co) >= 1.05
  ),
  top_25 as (
    select
      qp.*,
      coalesce((
        select jsonb_agg(distinct coalesce(sn.restaurant_name, 'Store #' || sp.restaurant_id::text)
          order by coalesce(sn.restaurant_name, 'Store #' || sp.restaurant_id::text))
        from store_pairs sp
        left join store_names sn on sn.restaurant_id = sp.restaurant_id
        where sp.item_a_id = qp.item_a_id and sp.item_b_id = qp.item_b_id
      ), '[]'::jsonb) as stores_json
    from (
      select * from qualified_pairs
      order by co_receipts desc, lift desc
      limit 25
    ) qp
  )
  select jsonb_build_object(
    'from', v_from,
    'to', v_to,
    'net', p_net,
    'latest_complete_date', v_latest,
    'restaurant_id', p_restaurant_id,
    'restaurant_name', v_rest_name,
    'store_count', cardinality(v_rest),
    'bucket_definitions', jsonb_build_object(
      'mains', jsonb_build_array('Étel - Főétel', 'Étel - Főétel körettel', 'Étel - Leves', 'Étel - Szendvics', 'Étel - Ételcsomag'),
      'drinks', jsonb_build_array('Alkoholos Ital - *', 'Helyben készített alkoholmentes ital - *', 'Nem helyben készített alkoholmentes ital - *'),
      'sides', jsonb_build_array('Étel - Előétel', 'Étel - Savanyúság/saláta', 'Étel - Snack', 'Étel - Desszert, sütemény, édesség', 'Étel - Kóstolóétel,kóstolófalat'),
      'addons', jsonb_build_array('Paid POS modifiers (is_sub with surcharge > 0, excl. chopsticks/packaging)', 'Étel - Köret, mártás', 'Category matching Extra')
    ),
    'attach_rows', coalesce((
      select jsonb_agg(jsonb_build_object(
        'restaurant_id', a.restaurant_id,
        'store_name', case when a.restaurant_id is null then null else coalesce(sn.restaurant_name, 'Store #' || a.restaurant_id::text) end,
        'is_group', (a.restaurant_id is null),
        'channel', a.channel,
        'total_receipts', a.total_receipts,
        'main_receipts', a.main_receipts,
        'low_sample', (a.main_receipts < 30),
        'guest_coverage_pct', case when a.main_receipts > 0 then round(a.main_with_guests::numeric / a.main_receipts * 100, 1) else 0 end,
        'drink', jsonb_build_object(
          'attach_receipts', a.drink_rc,
          'attach_rate_pct', case when a.main_receipts > 0 then round(a.drink_rc::numeric / a.main_receipts * 100, 1) else null end,
          'avg_check_with', round(a.drink_chk_w),
          'avg_check_without', round(a.drink_chk_wo),
          'avg_check_diff', round(a.drink_chk_w) - round(a.drink_chk_wo),
          'avg_guests_with', round(a.drink_g_w, 2),
          'avg_guests_without', round(a.drink_g_wo, 2),
          'per_guest_with', round(a.drink_pg_w),
          'per_guest_without', round(a.drink_pg_wo),
          'per_guest_diff', round(a.drink_pg_w) - round(a.drink_pg_wo)
        ),
        'side', jsonb_build_object(
          'attach_receipts', a.side_rc,
          'attach_rate_pct', case when a.main_receipts > 0 then round(a.side_rc::numeric / a.main_receipts * 100, 1) else null end,
          'avg_check_with', round(a.side_chk_w),
          'avg_check_without', round(a.side_chk_wo),
          'avg_check_diff', round(a.side_chk_w) - round(a.side_chk_wo),
          'avg_guests_with', round(a.side_g_w, 2),
          'avg_guests_without', round(a.side_g_wo, 2),
          'per_guest_with', round(a.side_pg_w),
          'per_guest_without', round(a.side_pg_wo),
          'per_guest_diff', round(a.side_pg_w) - round(a.side_pg_wo)
        ),
        'addon', jsonb_build_object(
          'attach_receipts', a.addon_rc,
          'attach_rate_pct', case when a.main_receipts > 0 then round(a.addon_rc::numeric / a.main_receipts * 100, 1) else null end,
          'avg_check_with', round(a.addon_chk_w),
          'avg_check_without', round(a.addon_chk_wo),
          'avg_check_diff', round(a.addon_chk_w) - round(a.addon_chk_wo),
          'avg_guests_with', round(a.addon_g_w, 2),
          'avg_guests_without', round(a.addon_g_wo, 2),
          'per_guest_with', round(a.addon_pg_w),
          'per_guest_without', round(a.addon_pg_wo),
          'per_guest_diff', round(a.addon_pg_w) - round(a.addon_pg_wo)
        )
      ) order by (a.restaurant_id is null) desc, a.channel asc, a.restaurant_id asc)
      from attach_agg a
      left join store_names sn on sn.restaurant_id = a.restaurant_id
    ), '[]'::jsonb),
    'top_pairs', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item_a', coalesce(la.canon_display, qp.item_a_id::text),
        'item_b', coalesce(lb.canon_display, qp.item_b_id::text),
        'group_a', la.major_group,
        'group_b', lb.major_group,
        'co_receipts', qp.co_receipts,
        'cnt_a', qp.cnt_a,
        'cnt_b', qp.cnt_b,
        'eligible_receipts', qp.eligible_receipts,
        'support_pct', qp.support_pct,
        'conf_a_to_b_pct', qp.conf_a_to_b_pct,
        'conf_b_to_a_pct', qp.conf_b_to_a_pct,
        'lift', qp.lift,
        'stores', qp.stores_json
      ) order by qp.co_receipts desc, qp.lift desc)
      from top_25 qp
      left join analytics.menu_canon_dict la on la.id = qp.item_a_id
      left join analytics.menu_canon_dict lb on lb.id = qp.item_b_id
    ), '[]'::jsonb),
    'pairs_meta', (
      select jsonb_build_object(
        'min_co_receipts', tr.min_co,
        'min_lift', 1.05,
        'total_regular_receipts', tr.total_rc,
        'total_qualifying_pairs', (select count(*)::int from qualified_pairs)
      ) from total_pair_rc tr
    )
  ) into v_result;

  return v_result;
end $$;

alter function analytics.menu_attach_and_pairs(date, date, boolean, int, int, int) owner to postgres;
revoke all on function analytics.menu_attach_and_pairs(date, date, boolean, int, int, int) from public, anon, authenticated, service_role;
grant execute on function analytics.menu_attach_and_pairs(date, date, boolean, int, int, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 7. Initial one-time backfill + planner statistics
-- ------------------------------------------------------------------------------------------------
select analytics._refresh_menu_summaries(true);

analyze
  analytics.menu_canon_dict,
  analytics.menu_daily_recon,
  analytics.menu_daily_items,
  analytics.menu_daily_attach,
  analytics.menu_daily_item_rc,
  analytics.menu_daily_pairs;
