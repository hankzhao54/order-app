-- ================================================================================================
-- 031_menu_matrix_and_attach.sql
-- Menu Engineering 4-Quadrant Matrix, Cost-to-Verify Audit List, Attach Rate & Co-occurring Pairs
-- for the Business Overview -> Sales dashboard.
--
-- Data facts verified read-only against live VPS (fruitsys.receipts 241,958 rows; receipt_lines
-- 990,991 rows; cost_calc 3,983 rows across 4 stores; 90d regular sales 21,359 receipts):
--   * cost_calc: snapshot table per (restaurant_id, kind, product_id) with NO date column.
--       kind=1 = menu products (per-portion cost_net ex-VAT & cost_gross incl. VAT, gross price);
--       kind=2 = raw ingredients (645/store, all cost_net NULL);
--       kind=3 = modifiers/semi-finished.
--     cost_pct in cost_calc equals cost_gross / price * 100.
--     Among 90d dishes with positive cost_net, a sharp natural cliff separates broken/incomplete
--     recipes (0.10%-4.02% of ex-VAT list price, e.g. KIMCHI 0.97 Ft, Csirkés batyu 25.15 Ft,
--     Tiencsin Pörkölt 164.84 Ft) from valid high-margin items (5.19%+, e.g. Szilva Szóda 5.19%,
--     Chongqing Fries 6.03%), and the upper tail jumps straight from 51.44% to 138%-6,692%
--     (unit/batch errors such as wine bottle cost assigned to 1 dl glass).
--     Valid cost threshold: 5% <= (cost_net / list_net_price) < 100%, strictly evaluated against
--     pre-discount ex-VAT list price so discounted dishes are never misclassified as cost errors.
--   * receipt_lines <-> products: no product_id column on receipt_lines (menu_ref is combo header
--     link). Exact match on lower(norm_spaces(name || ' ' || unit)) matches >99% of dish revenue;
--     metadata (category/ntak_category) may fall back to stripped product name, while cost_net is
--     NEVER borrowed across differing units (e.g. 0.3l vs 0.5l beer, 0.75l bottle vs dl glass).
--   * Channel merging: strips leading Delivery / Elvitel / TA prefixes and trailing generic
--     adag / db suffixes (preserving 'kis adag' and volume units like 0,33l / 0,5l / 0,75l / dl).
--     EBED and DC / !DC prefixes are NOT merged (distinct lunch/event menu pricing & portions).
--   * is_sub & non-dish lines:
--       - is_sub=true lines always have unit_price NULL; their surcharge (e.g. "(690)") is rolled
--         into the parent line. Excluding cutlery/packaging (+ Evőpálcika), positive-surcharge
--         is_sub lines represent paid add-ons/toppings for attach-rate analysis.
--       - Combo included sub-items (e.g. Dining City DC ... adag, menu_ref IS NOT NULL) have
--         is_sub=false and unit_price=0; requiring line_total > 0 guarantees 0-Ft included items
--         are never counted as paid attach or standalone dishes.
--       - Non-dish lines (Szervizdíj service fee, Egyéb - Borravaló POS tips, Egyéb -
--         Környezetbarát csomagolás packaging/deposits, Egyéb - Nem vendéglátás / Egyéb merch &
--         vouchers) are excluded from the 4-quadrant matrix and reported explicitly in the
--         reconciliation waterfall so every forint reconciles to Overview.
--   * Storno & internal tabs:
--       - Excluding is_storno=true cleanly drops both storno legs (verified 0 unpaired legs).
--       - Reuses analytics._classify_internal_tab() and analytics._receipt_net() from migration
--         029 (installed conditionally only if absent, never duplicating or overriding 029).
--   * Whole-receipt discounts: negative receipt_lines (sum = -receipts.discount to the forint)
--     are allocated proportionally across discountable positive lines (excluding service fee and
--     POS tips). Statutory Hungarian VAT (5% dine-in food/house non-alc/service fee; 0% tips;
--     27% delivery/takeaway/alcohol/bottled/merch) estimates line ex-VAT amounts, then per-receipt
--     scaling reconciles to exact Overview net (analytics._receipt_net) with 0 Ft unexplained gap.
--   * Does NOT modify fruitsys.*, analytics.mv_sales_daily, or analytics.refresh_all() (0s added
--     refresh cost).
--
-- Ownership & grants:
--   * All functions owned by `postgres` (never superuser supabase_admin).
--   * Internal helpers revoked from public, anon, authenticated, service_role.
--   * Public RPCs granted EXECUTE to `authenticated` ONLY and enforce role & store scoping via
--     analytics.scope_restaurants() (rejecting unauthorized roles & cross-store requests: 42501).
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 0. Reuse 029's internal-tab & receipt-net helpers verbatim when present; install identical
--    fallback only if 029 has not yet been applied (e.g. clean inventory-v1 branch).
-- ------------------------------------------------------------------------------------------------
do $$
begin
  if to_regprocedure('analytics._classify_internal_tab(text,jsonb,text)') is null then
    execute $fn$
      create function analytics._classify_internal_tab(
        p_vip   text,
        p_extra jsonb,
        p_table text
      )
      returns text
      language sql immutable
      as $body$
        select
          case
            when coalesce(p_extra->>'szemelyzet', '') = '1'
              or nullif(trim(coalesce(p_vip, '')), '') is not null
              or nullif(trim(coalesce(p_extra->>'vipszemely', '')), '') is not null
            then
              case
                when lower(coalesce(
                  nullif(trim(p_vip), ''),
                  nullif(trim(p_extra->>'vipszemely'), ''),
                  nullif(trim(p_table), ''),
                  ''
                )) ~ 'repi' then 'comp_repi'
                when lower(coalesce(
                  nullif(trim(p_vip), ''),
                  nullif(trim(p_extra->>'vipszemely'), ''),
                  nullif(trim(p_table), ''),
                  ''
                )) ~ 'pont' then 'points_pont'
                when lower(coalesce(
                  nullif(trim(p_vip), ''),
                  nullif(trim(p_extra->>'vipszemely'), ''),
                  nullif(trim(p_table), ''),
                  ''
                )) ~ 'szem[eé]lyz' then 'staff_meal'
                when lower(coalesce(
                  nullif(trim(p_vip), ''),
                  nullif(trim(p_extra->>'vipszemely'), ''),
                  nullif(trim(p_table), ''),
                  ''
                )) ~ 'selejt' then 'waste_selejt'
                else 'personal_tab'
              end
            else null
          end;
      $body$;
    $fn$;
    execute 'alter function analytics._classify_internal_tab(text, jsonb, text) owner to postgres';
    execute 'revoke all on function analytics._classify_internal_tab(text, jsonb, text) from public, anon, authenticated, service_role';
  end if;

  if to_regprocedure('analytics._receipt_net(numeric,jsonb)') is null then
    execute $fn$
      create function analytics._receipt_net(
        p_total numeric,
        p_extra jsonb
      )
      returns numeric
      language sql immutable
      as $body$
        select
          case
            when p_total is null or p_total = 0 then 0::numeric
            else coalesce(nullif((
              select sum(
                e.value::numeric / (
                  1 + (
                    case
                      when pg_input_is_valid(split_part(e.key, '_', 3), 'numeric')
                        then split_part(e.key, '_', 3)
                      else substring(e.key from '_(\d+)$')
                    end
                  )::numeric / 100.0
                )
              )
              from jsonb_each_text(coalesce(p_extra, '{}'::jsonb)) e
              where e.key like 'afa%'
                and pg_input_is_valid(e.value, 'numeric')
                and (
                  pg_input_is_valid(split_part(e.key, '_', 3), 'numeric')
                  or substring(e.key from '_(\d+)$') is not null
                )
            ), 0), p_total / 1.27)
          end;
      $body$;
    $fn$;
    execute 'alter function analytics._receipt_net(numeric, jsonb) owner to postgres';
    execute 'revoke all on function analytics._receipt_net(numeric, jsonb) from public, anon, authenticated, service_role';
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------
-- 1. Internal immutable helpers for Menu Matrix & Attach Rate (owned by postgres, private)
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._menu_item_channel(p_item text)
returns text
language sql immutable
as $$
  select
    case
      when lower(trim(coalesce(p_item, ''))) ~ '^delivery\s+' then 'delivery'
      when lower(trim(coalesce(p_item, ''))) ~ '^(elvitel|ta)\s+' then 'takeaway'
      else 'dine_in'
    end;
$$;

alter function analytics._menu_item_channel(text) owner to postgres;
revoke all on function analytics._menu_item_channel(text) from public, anon, authenticated, service_role;

create or replace function analytics._menu_canon_name(p_item text)
returns text
language sql immutable
as $$
  with s1 as (
    select trim(regexp_replace(coalesce(p_item, ''), '\s+', ' ', 'g')) as s
  ),
  s2 as (
    -- Strip channel prefixes only (Delivery / Elvitel / TA); keep EBÉD and DC / !DC separate
    select trim(regexp_replace(s, '^(delivery|elvitel|ta)\s+', '', 'i')) as s
    from s1
  )
  select
    case
      -- Preserve 'kis adag' (small portion) and explicit volume/size units (0,33l, 0,5l, dl, ml)
      when lower(s) ~ '\ykis\s+adag$' then s
      else trim(regexp_replace(s, '\s+(adag|db)$', '', 'i'))
    end
  from s2;
$$;

alter function analytics._menu_canon_name(text) owner to postgres;
revoke all on function analytics._menu_canon_name(text) from public, anon, authenticated, service_role;

create or replace function analytics._menu_is_set_menu(
  p_ntak text,
  p_item text
)
returns boolean
language sql immutable
as $$
  select
    coalesce(p_ntak, '') = 'Étel - Ételcsomag'
    or lower(trim(coalesce(p_item, ''))) ~ '(^!dc\s+|eb[eé]d\s+men[uü]|valentin\s+napi\s+men[uü]|suzy&tekerg[őo]\s+men[uü])';
$$;

alter function analytics._menu_is_set_menu(text, text) owner to postgres;
revoke all on function analytics._menu_is_set_menu(text, text) from public, anon, authenticated, service_role;

create or replace function analytics._menu_non_dish_bucket(
  p_item text,
  p_ntak text
)
returns text
language sql immutable
as $$
  select
    case
      when lower(trim(coalesce(p_item, ''))) ~ '^(szervizd[ií]j|service\s*fee)' then 'service_fee'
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

create or replace function analytics._menu_major_group(
  p_ntak text,
  p_cat  text,
  p_item text
)
returns text
language sql immutable
as $$
  select
    case
      when coalesce(p_ntak, '') in (
        'Étel - Főétel',
        'Étel - Főétel körettel',
        'Étel - Leves',
        'Étel - Szendvics',
        'Étel - Ételcsomag'
      ) then 'mains'
      when coalesce(p_ntak, '') like 'Alkoholos Ital%'
        or coalesce(p_ntak, '') like '%alkoholmentes ital%'
        then 'drinks'
      when coalesce(p_ntak, '') like 'Étel - %'
        then 'sides_desserts'
      when lower(coalesce(p_cat, '') || ' ' || coalesce(p_item, '')) ~ '(ital|bor|s[öo]r|prosecco|sz[oó]da|tea|k[aá]v[eé]|kokt[eé]l|cola|fanta|sprite|fr[öo]ccs|nigori|sak[eé]|limon[aá]d|v[ií]z|\d+ml|\d+dl|0,\d+l|\bl$)'
        then 'drinks'
      when lower(coalesce(p_cat, '') || ' ' || coalesce(p_item, '')) ~ '(leves|ramen|t[eé]szta|udon|bao|katsu|steak|p[öo]rk[öo]lt|csirke|tofu|men[uü]|f[őo][eé]tel|rizses)'
        then 'mains'
      else 'sides_desserts'
    end;
$$;

alter function analytics._menu_major_group(text, text, text) owner to postgres;
revoke all on function analytics._menu_major_group(text, text, text) from public, anon, authenticated, service_role;

create or replace function analytics._menu_vat_divisor(
  p_non_dish text,
  p_ntak     text,
  p_area     text,
  p_channel  text
)
returns numeric
language sql immutable
as $$
  select
    case
      when p_non_dish = 'pos_tip' then 1.00
      when p_non_dish = 'service_fee' then 1.05
      when p_non_dish in ('packaging_deposit', 'merch_voucher_other') then 1.27
      when coalesce(p_area, '') = 'Házhozszállítás' or coalesce(p_channel, '') in ('delivery', 'takeaway') then 1.27
      when coalesce(p_ntak, '') like 'Alkoholos Ital%'
        or coalesce(p_ntak, '') like 'Nem helyben készített%' then 1.27
      when coalesce(p_ntak, '') like 'Étel%'
        or coalesce(p_ntak, '') like 'Helyben készített%' then 1.05
      else 1.27
    end;
$$;

alter function analytics._menu_vat_divisor(text, text, text, text) owner to postgres;
revoke all on function analytics._menu_vat_divisor(text, text, text, text) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Public RPC: analytics.menu_matrix()
--    Menu Engineering 4-Quadrant Matrix + Cost-to-Verify Audit List + Overview Reconciliation.
--    Enforces backend role & store scope via analytics.scope_restaurants().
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
        'median_method', 'same_group_median',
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
  win_wd as materialized (
    select w.id, w.restaurant_id, date(timezone('Europe/Budapest', w.opened_at)) as bdate
    from fruitsys.workdays w
    where w.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
  ),
  win_rc as materialized (
    select
      r.restaurant_id,
      r.id,
      w.bdate,
      r.total,
      r.discount,
      r.service_fee,
      r.area,
      (analytics._classify_internal_tab(r.vip, r.extra, r.table_name) is not null) as is_internal,
      analytics._receipt_net(r.total, r.extra) as rc_net
    from fruitsys.receipts r
    join win_wd w on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
    where not r.is_storno
  ),
  win_stats as materialized (
    select
      count(distinct bdate)::int as open_days,
      count(*)::bigint as overview_rc,
      count(*) filter (where is_internal)::bigint as internal_rc,
      count(*) filter (where not is_internal)::bigint as regular_rc,
      coalesce(sum(total), 0) as overview_gross,
      coalesce(sum(rc_net), 0) as overview_net,
      coalesce(sum(total) filter (where is_internal), 0) as internal_gross,
      coalesce(sum(rc_net) filter (where is_internal), 0) as internal_net,
      coalesce(sum(total) filter (where not is_internal), 0) as regular_gross,
      coalesce(sum(rc_net) filter (where not is_internal), 0) as regular_net
    from win_rc
  ),
  thresh as materialized (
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
  -- Product + cost_calc exact-unit lookup (kind=1)
  prod_exact as materialized (
    select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))))
      p.restaurant_id,
      p.id as product_id,
      p.name,
      p.unit,
      p.category,
      p.ntak_category,
      c.cost_net,
      c.price as cc_price,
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
  -- Name-only fallback for metadata (category/ntak_category) ONLY — never borrows cost_net across units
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
  -- Scan receipt_lines ONCE for regular non-storno receipts
  reg_lines as materialized (
    select
      rl.restaurant_id,
      rl.receipt_id,
      rl.item,
      rl.qty,
      rl.unit_price,
      rl.line_total,
      r.bdate,
      r.area,
      r.total as rc_total,
      r.rc_net
    from win_rc r
    join fruitsys.receipt_lines rl
      on rl.restaurant_id = r.restaurant_id and rl.receipt_id = r.id
    where not r.is_internal
      and not rl.is_sub
      and rl.item is not null
  ),
  -- Resolve each distinct (restaurant_id, raw_item) once (avoids regex in hot per-line loop)
  item_dict as materialized (
    select
      d.restaurant_id,
      d.item,
      pe.product_id,
      coalesce(pe.category, pm.category) as category,
      coalesce(pe.ntak_category, pm.ntak_category) as ntak_category,
      pe.cost_net,
      analytics._menu_item_channel(d.item) as item_channel,
      analytics._menu_canon_name(d.item) as canon_display,
      lower(analytics._menu_canon_name(d.item)) as canon_key,
      analytics._menu_non_dish_bucket(d.item, coalesce(pe.ntak_category, pm.ntak_category)) as non_dish_bucket,
      analytics._menu_is_set_menu(coalesce(pe.ntak_category, pm.ntak_category), d.item) as is_set_menu,
      analytics._menu_major_group(
        coalesce(pe.ntak_category, pm.ntak_category),
        coalesce(pe.category, pm.category),
        d.item
      ) as major_group
    from (
      select distinct restaurant_id, item,
        lower(trim(regexp_replace(item, '\s+', ' ', 'g'))) as k_norm
      from reg_lines
    ) d
    left join prod_exact pe
      on pe.restaurant_id = d.restaurant_id and pe.k_exact = d.k_norm
    left join prod_meta_only pm
      on pe.product_id is null
     and pm.restaurant_id = d.restaurant_id
     and pm.k_name = lower(trim(regexp_replace(d.k_norm, '\s+(kis\s+adag|adag|db|dl|l|\d+dl|\d+ml|0,\d+l)$', '', 'i')))
  ),
  -- Single-pass per-receipt window totals, discount allocation & VAT reconciliation
  -- (all window functions share ONE partition (restaurant_id, receipt_id) -> ONE sort!)
  reg_with_rc as materialized (
    select
      l.restaurant_id,
      l.receipt_id,
      l.bdate,
      l.area,
      l.item,
      l.qty,
      l.unit_price,
      l.line_total,
      l.rc_total,
      l.rc_net,
      m.product_id,
      m.category,
      m.ntak_category,
      m.cost_net,
      m.item_channel,
      m.canon_display,
      m.canon_key,
      m.non_dish_bucket,
      m.is_set_menu,
      m.major_group,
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
    from reg_lines l
    join item_dict m on m.restaurant_id = l.restaurant_id and m.item = l.item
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
    window w_rc as (partition by l.restaurant_id, l.receipt_id)
  ),
  unalloc_disc as materialized (
    select
      coalesce(sum(neg_disc) filter (where rc_rn = 1 and neg_disc < 0 and disc_base <= 0), 0) as gross_val,
      coalesce(sum(neg_disc / 1.27) filter (where rc_rn = 1 and neg_disc < 0 and disc_base <= 0), 0) as net_val
    from reg_with_rc
  ),
  pos_lines as materialized (
    select
      r.restaurant_id,
      r.receipt_id,
      r.bdate,
      r.item,
      r.qty,
      r.unit_price,
      r.line_total as raw_gross,
      calc.alloc_disc,
      (r.line_total + calc.alloc_disc) as post_disc_gross,
      case
        when abs(r.rc_total - r.sum_all_lines) <= 5
         and calc.rc_sum_est_net > 0
         and r.rc_net > 0
        then ((r.line_total + calc.alloc_disc) / r.vat_div) * (r.rc_net / calc.rc_sum_est_net)
        else ((r.line_total + calc.alloc_disc) / r.vat_div)
      end as post_disc_net,
      -- Pre-discount ex-VAT normal list unit price (strictly unaffected by receipt discounts)
      (r.unit_price / r.vat_div) as list_net_unit_price,
      r.product_id,
      r.category,
      r.ntak_category,
      r.cost_net,
      r.item_channel,
      r.canon_display,
      r.canon_key,
      r.non_dish_bucket,
      r.is_set_menu,
      r.major_group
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
    from pos_lines
  ),
  -- Per raw-variant dish aggregation (restaurant_id + raw_item)
  dish_variants as materialized (
    select
      pl.restaurant_id,
      coalesce(sn.restaurant_name, 'Store #' || pl.restaurant_id::text) as store_name,
      pl.item as raw_item,
      pl.canon_key,
      pl.canon_display,
      case when p_merge_channels then pl.canon_key else lower(pl.item) end as group_item_key,
      pl.item_channel,
      pl.product_id,
      pl.category,
      pl.ntak_category,
      pl.major_group,
      pl.is_set_menu,
      pl.cost_net,
      sum(pl.qty) as qty,
      count(distinct pl.bdate)::int as sold_days,
      min(pl.bdate) as first_sold_date,
      max(pl.bdate) as last_sold_date,
      sum(pl.raw_gross) as raw_gross,
      sum(pl.alloc_disc) as alloc_disc,
      sum(pl.post_disc_gross) as gross,
      sum(pl.post_disc_net) as net_rev,
      sum(pl.qty * pl.list_net_unit_price) / nullif(sum(pl.qty), 0) as list_net_price
    from pos_lines pl
    left join store_names sn on sn.restaurant_id = pl.restaurant_id
    where pl.non_dish_bucket is null
    group by 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13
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
  -- Aggregate per (restaurant_id, group_item_key)
  -- Pick canonical display name & category from highest-revenue variant (preferring dine_in)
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
      -- Compute true distinct sold_days across merged channels from pos_lines below via join
      min(v.first_sold_date) as first_sold_date,
      max(v.last_sold_date) as last_sold_date,
      sum(v.raw_gross) as raw_gross,
      sum(v.alloc_disc) as alloc_disc,
      sum(v.gross) as gross,
      sum(v.net_rev) as net_rev,
      sum(v.qty * v.list_net_price) / nullif(sum(v.qty), 0) as list_net_price,
      case
        when bool_or(v.v_status = 'set_menu') then 'set_menu'
        -- Channel cost mismatch: >1 variant where at least one has positive cost and at least one fails cost validation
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
  -- True distinct sold_days per (restaurant_id, group_item_key) across merged channels
  dish_days as materialized (
    select
      restaurant_id,
      case when p_merge_channels then canon_key else lower(item) end as group_item_key,
      count(distinct bdate)::int as sold_days
    from pos_lines
    where non_dish_bucket is null
    group by 1, 2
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
      (
        t.open_days >= 7 and (
          coalesce(dd.sold_days, 0) < t.min_sold_days
          or a.qty < t.min_qty
          or (t.open_days >= 21 and a.first_sold_date >= (v_to - 13) and coalesce(dd.sold_days, 0) < 10)
        )
      ) as is_insufficient
    from dish_agg a
    left join dish_days dd
      on dd.restaurant_id = a.restaurant_id and dd.group_item_key = a.group_item_key
    cross join thresh t
  ),
  -- Per major_group medians computed strictly over verified, sufficient-data dishes
  group_medians as materialized (
    select
      major_group,
      coalesce(
        percentile_cont(0.5) within group (order by qty) filter (where status = 'ok' and not is_insufficient),
        percentile_cont(0.5) within group (order by qty) filter (where status = 'ok')
      ) as median_qty,
      coalesce(
        percentile_cont(0.5) within group (order by unit_margin_net) filter (where status = 'ok' and not is_insufficient),
        percentile_cont(0.5) within group (order by unit_margin_net) filter (where status = 'ok')
      ) as median_unit_margin
    from dish_full
    where status = 'ok'
    group by major_group
  ),
  matrix_scored as materialized (
    select
      d.*,
      gm.median_qty,
      gm.median_unit_margin,
      case
        when d.is_insufficient then 'insufficient_data'
        when d.qty >= gm.median_qty and d.unit_margin_net >= gm.median_unit_margin then 'star'
        when d.qty >= gm.median_qty and d.unit_margin_net <  gm.median_unit_margin then 'plowhorse'
        when d.qty <  gm.median_qty and d.unit_margin_net >= gm.median_unit_margin then 'puzzle'
        else 'dog'
      end as quadrant
    from dish_full d
    join group_medians gm on gm.major_group = d.major_group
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
  -- Rounded reconciliation lines (guaranteed sum == regular_total and regular + internal == overview)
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
      round(case when p_net then ud.net_val else ud.gross_val end) as unallocated_discount,
      round(nd.dish_raw_gross) as raw_dish_gross_before_discount,
      round(nd.dish_alloc_disc) as allocated_dish_discount,
      ws.overview_rc,
      ws.internal_rc,
      ws.regular_rc
    from win_stats ws
    cross join dish_totals dt
    cross join non_dish_agg nd
    cross join unalloc_disc ud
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
      round(max(m.median_qty)::numeric, 1) as median_qty,
      round(max(m.median_unit_margin)::numeric) as median_unit_margin,
      round(coalesce(sum(case when p_net then m.net_rev else m.gross end), 0)) as revenue,
      round(coalesce(sum(m.net_rev), 0)) as revenue_net,
      round(coalesce(sum(m.total_margin_net), 0)) as total_margin_net
    from (values (1, 'mains'), (2, 'sides_desserts'), (3, 'drinks')) g(ord, major_group)
    left join matrix_scored m on m.major_group = g.major_group
    group by g.ord, g.major_group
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
    'window_open_days', (select open_days from thresh),
    'calendar_days', v_cal_days,
    'thresholds', (
      select jsonb_build_object(
        'low_cost_pct', 5,
        'high_cost_pct', 100,
        'min_sold_days', t.min_sold_days,
        'min_qty', t.min_qty,
        'median_method', 'same_group_median',
        'unverified_warn_pct', 30
      ) from thresh t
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
        -- Hard rule: unverified items NEVER expose a theoretical margin or 100% margin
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
-- 3. Public RPC: analytics.menu_attach_and_pairs()
--    Store x Channel (Dine-in vs Delivery) Attach Rates (Drinks / Sides / Add-ons on Mains
--    receipts, with avg check & per-guest spend) + Top Co-occurring Pairs with Store-Stratified
--    Lift (eliminating cross-store menu-partition Simpson's Paradox).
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
  win_wd as materialized (
    select w.id, w.restaurant_id
    from fruitsys.workdays w
    where w.restaurant_id = any(v_rest)
      and date(timezone('Europe/Budapest', w.opened_at)) between v_from and v_to
  ),
  -- Non-storno receipts first (keep _classify_internal_tab in SELECT, not WHERE, so PG uses Hash Join!)
  win_rc_all as materialized (
    select
      r.restaurant_id,
      r.id,
      case when r.area = 'Házhozszállítás' then 'delivery' else 'dine_in' end as channel,
      r.guests,
      (r.guests is not null and r.guests > 0) as has_guests,
      (analytics._classify_internal_tab(r.vip, r.extra, r.table_name) is not null) as is_internal,
      case when p_net then analytics._receipt_net(r.total, r.extra) else r.total end as rc_rev
    from fruitsys.receipts r
    join win_wd w on w.id = r.workday_id and w.restaurant_id = r.restaurant_id
    where not r.is_storno
  ),
  win_rc as (
    select restaurant_id, id, channel, guests, has_guests, rc_rev
    from win_rc_all
    where not is_internal
  ),
  prod_exact as materialized (
    select distinct on (p.restaurant_id, lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))))
      p.restaurant_id,
      p.category,
      p.ntak_category,
      lower(trim(regexp_replace(p.name || ' ' || coalesce(p.unit, ''), '\s+', ' ', 'g'))) as k_exact
    from fruitsys.products p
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
  -- Scan receipt_lines ONCE carrying receipt attributes directly (eliminates win_rc x line_flags CTE join!)
  raw_lines as materialized (
    select
      r.restaurant_id,
      r.id as receipt_id,
      r.channel,
      r.rc_rev,
      r.guests,
      r.has_guests,
      rl.item,
      coalesce(rl.is_sub, false) as is_sub,
      rl.line_total
    from win_rc r
    left join fruitsys.receipt_lines rl
      on rl.restaurant_id = r.restaurant_id
     and rl.receipt_id = r.id
     and rl.item is not null
     and (rl.is_sub or rl.line_total > 0)
  ),
  -- Classify each distinct (restaurant_id, item, is_sub) once
  line_dict as materialized (
    select
      d.restaurant_id,
      d.item,
      d.is_sub,
      coalesce(pe.category, pm.category) as category,
      coalesce(pe.ntak_category, pm.ntak_category) as ntak_category,
      analytics._menu_non_dish_bucket(d.item, coalesce(pe.ntak_category, pm.ntak_category)) as non_dish_bucket,
      analytics._menu_canon_name(d.item) as canon_display,
      lower(analytics._menu_canon_name(d.item)) as canon_key,
      analytics._menu_major_group(
        coalesce(pe.ntak_category, pm.ntak_category),
        coalesce(pe.category, pm.category),
        d.item
      ) as major_group,
      -- Paid food/drink modifier on is_sub=true (must have positive surcharge "(NNN)", exclude cutlery/packaging)
      (
        d.is_sub
        and d.item ~ '\([1-9][0-9]*\)\s*$'
        and lower(d.item) !~ '(ev[őo]p[aá]lcika|p[aá]lcika|csomagol|doboz|tasak|t[aá]ska)'
      ) as is_paid_sub_addon,
      -- Paid drink sub-modifier (e.g. "Coca Cola (990)", "Extra Szilva szörp (650)")
      (
        d.is_sub
        and d.item ~ '\([1-9][0-9]*\)\s*$'
        and lower(d.item) ~ '(cola|sprite|fanta|cappy|tea|sz[öo]rp|sz[oó]da|limon[aá]d|v[ií]z|s[öo]r|bor|k[aá]v[eé])'
      ) as is_paid_sub_drink
    from (
      select distinct restaurant_id, item, is_sub,
        lower(trim(regexp_replace(item, '\s+', ' ', 'g'))) as k_norm
      from raw_lines
      where item is not null
    ) d
    left join prod_exact pe
      on not d.is_sub and pe.restaurant_id = d.restaurant_id and pe.k_exact = d.k_norm
    left join prod_meta_only pm
      on not d.is_sub and pe.k_exact is null
     and pm.restaurant_id = d.restaurant_id
     and pm.k_name = lower(trim(regexp_replace(d.k_norm, '\s+(kis\s+adag|adag|db|dl|l|\d+dl|\d+ml|0,\d+l)$', '', 'i')))
  ),
  -- Single-pass per-receipt attach flags + pair basket array (ZERO 21k x 21k CTE joins!)
  rc_flags as materialized (
    select
      l.restaurant_id,
      l.receipt_id,
      l.channel,
      l.rc_rev,
      l.guests,
      l.has_guests,
      coalesce(bool_or(
        l.item is not null and not l.is_sub and l.line_total > 0 and ld.non_dish_bucket is null
        and ld.major_group = 'mains'
      ), false) as has_main,
      coalesce(bool_or(
        (l.item is not null and not l.is_sub and l.line_total > 0 and ld.non_dish_bucket is null and ld.major_group = 'drinks')
        or coalesce(ld.is_paid_sub_drink, false)
      ), false) as has_drink,
      coalesce(bool_or(
        l.item is not null and not l.is_sub and l.line_total > 0 and ld.non_dish_bucket is null
        and ld.ntak_category in (
          'Étel - Előétel',
          'Étel - Savanyúság/saláta',
          'Étel - Snack',
          'Étel - Desszert, sütemény, édesség',
          'Étel - Kóstolóétel,kóstolófalat'
        )
      ), false) as has_side,
      coalesce(bool_or(
        coalesce(ld.is_paid_sub_addon, false)
        or (
          l.item is not null and not l.is_sub and l.line_total > 0 and ld.non_dish_bucket is null
          and (
            ld.ntak_category = 'Étel - Köret, mártás'
            or lower(coalesce(ld.category, '')) ~ 'extra'
          )
        )
      ), false) as has_addon,
      array_agg(distinct ld.canon_key order by ld.canon_key) filter (
        where l.item is not null and not l.is_sub and l.line_total > 0 and ld.non_dish_bucket is null
      ) as pair_items
    from raw_lines l
    left join line_dict ld on ld.restaurant_id = l.restaurant_id and ld.item = l.item and ld.is_sub = l.is_sub
    group by l.restaurant_id, l.receipt_id, l.channel, l.rc_rev, l.guests, l.has_guests
  ),
  -- Aggregate per (store, channel) + Group summary row per channel when multi-store
  attach_agg as (
    select
      restaurant_id,
      channel,
      count(*)::int as total_receipts,
      count(*) filter (where has_main)::int as main_receipts,
      -- Drink attach
      count(*) filter (where has_main and has_drink)::int as drink_rc,
      avg(rc_rev) filter (where has_main and has_drink) as drink_chk_w,
      avg(rc_rev) filter (where has_main and not has_drink) as drink_chk_wo,
      avg(guests) filter (where has_main and has_drink and has_guests) as drink_g_w,
      avg(guests) filter (where has_main and not has_drink and has_guests) as drink_g_wo,
      sum(rc_rev) filter (where has_main and has_drink and has_guests)
        / nullif(sum(guests) filter (where has_main and has_drink and has_guests), 0) as drink_pg_w,
      sum(rc_rev) filter (where has_main and not has_drink and has_guests)
        / nullif(sum(guests) filter (where has_main and not has_drink and has_guests), 0) as drink_pg_wo,
      count(*) filter (where has_main and has_guests)::int as main_with_guests,
      -- Side attach
      count(*) filter (where has_main and has_side)::int as side_rc,
      avg(rc_rev) filter (where has_main and has_side) as side_chk_w,
      avg(rc_rev) filter (where has_main and not has_side) as side_chk_wo,
      avg(guests) filter (where has_main and has_side and has_guests) as side_g_w,
      avg(guests) filter (where has_main and not has_side and has_guests) as side_g_wo,
      sum(rc_rev) filter (where has_main and has_side and has_guests)
        / nullif(sum(guests) filter (where has_main and has_side and has_guests), 0) as side_pg_w,
      sum(rc_rev) filter (where has_main and not has_side and has_guests)
        / nullif(sum(guests) filter (where has_main and not has_side and has_guests), 0) as side_pg_wo,
      -- Add-on attach
      count(*) filter (where has_main and has_addon)::int as addon_rc,
      avg(rc_rev) filter (where has_main and has_addon) as addon_chk_w,
      avg(rc_rev) filter (where has_main and not has_addon) as addon_chk_wo,
      avg(guests) filter (where has_main and has_addon and has_guests) as addon_g_w,
      avg(guests) filter (where has_main and not has_addon and has_guests) as addon_g_wo,
      sum(rc_rev) filter (where has_main and has_addon and has_guests)
        / nullif(sum(guests) filter (where has_main and has_addon and has_guests), 0) as addon_pg_w,
      sum(rc_rev) filter (where has_main and not has_addon and has_guests)
        / nullif(sum(guests) filter (where has_main and not has_addon and has_guests), 0) as addon_pg_wo
    from rc_flags
    group by grouping sets ((restaurant_id, channel), (channel))
    having restaurant_id is not null or cardinality(v_rest) > 1
  ),
  -- Co-occurring dish pairs (reuses pair_items already aggregated in rc_flags!)
  pair_rc_items as (
    select restaurant_id, receipt_id, pair_items as items
    from rc_flags
    where pair_items is not null and cardinality(pair_items) > 0
  ),
  store_rc_cnt as materialized (
    select restaurant_id, count(*)::numeric as n_rc
    from pair_rc_items
    group by restaurant_id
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
  -- Canonical display name & major group for each canon_key
  canon_labels as materialized (
    select distinct on (canon_key)
      canon_key,
      canon_display,
      major_group
    from line_dict
    where not is_sub and non_dish_bucket is null
    order by canon_key, length(canon_display) asc
  ),
  -- Per-store item frequencies (needed for store-stratified expected co-occurrence)
  store_item_freq as materialized (
    select p.restaurant_id, u as canon_key, count(*)::numeric as cnt
    from pair_rc_items p,
         lateral unnest(p.items) u
    group by 1, 2
  ),
  -- Per-store pair counts (cap basket <= 25 distinct dishes to prevent banquet combinatorics)
  store_pairs as materialized (
    select
      p.restaurant_id,
      p.items[i] as item_a,
      p.items[j] as item_b,
      count(*)::int as co_cnt
    from pair_rc_items p,
         lateral generate_subscripts(p.items, 1) i,
         lateral generate_subscripts(p.items, 1) j
    where j > i
      and cardinality(p.items) <= 25
    group by 1, 2, 3
  ),
  -- Aggregate pairs across scoped stores with Store-Stratified Lift:
  -- expected_random = sum_s( cnt_a(s) * cnt_b(s) / N_s ) over stores carrying both items
  agg_pairs as materialized (
    select
      sp.item_a,
      sp.item_b,
      sum(sp.co_cnt)::int as co_receipts,
      sum(fa.cnt)::int as cnt_a,
      sum(fb.cnt)::int as cnt_b,
      sum(sr.n_rc)::int as eligible_receipts,
      sum((fa.cnt * fb.cnt) / nullif(sr.n_rc, 0)) as expected_co,
      array_agg(distinct coalesce(sn.restaurant_name, 'Store #' || sp.restaurant_id::text) order by coalesce(sn.restaurant_name, 'Store #' || sp.restaurant_id::text)) as stores
    from store_pairs sp
    join store_item_freq fa on fa.restaurant_id = sp.restaurant_id and fa.canon_key = sp.item_a
    join store_item_freq fb on fb.restaurant_id = sp.restaurant_id and fb.canon_key = sp.item_b
    join store_rc_cnt sr on sr.restaurant_id = sp.restaurant_id
    left join store_names sn on sn.restaurant_id = sp.restaurant_id
    group by sp.item_a, sp.item_b
  ),
  qualified_pairs as materialized (
    select
      ap.*,
      round((ap.co_receipts::numeric / nullif(ap.expected_co, 0)), 2) as lift,
      round(ap.co_receipts::numeric / nullif(ap.eligible_receipts, 0) * 100, 2) as support_pct,
      round(ap.co_receipts::numeric / nullif(ap.cnt_a, 0) * 100, 1) as conf_a_to_b_pct,
      round(ap.co_receipts::numeric / nullif(ap.cnt_b, 0) * 100, 1) as conf_b_to_a_pct
    from agg_pairs ap
    cross join total_pair_rc tr
    where ap.co_receipts >= tr.min_co
      and ap.expected_co > 0
      and (ap.co_receipts::numeric / ap.expected_co) >= 1.05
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
        'item_a', coalesce(la.canon_display, qp.item_a),
        'item_b', coalesce(lb.canon_display, qp.item_b),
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
        'stores', to_jsonb(qp.stores)
      ) order by qp.co_receipts desc, qp.lift desc)
      from (
        select * from qualified_pairs
        order by co_receipts desc, lift desc
        limit 25
      ) qp
      left join canon_labels la on la.canon_key = qp.item_a
      left join canon_labels lb on lb.canon_key = qp.item_b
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
