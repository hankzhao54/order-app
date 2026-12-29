-- ================================================================================================
-- 026_price_surge_supplier_impact.sql
-- Upgrades price-surge v2 (022) so estimated 90-day extra spend (`est_cost_impact`) is computed
-- strictly PER SUPPLIER rather than multiplying one supplier's hike across all suppliers' volume:
--
--   1. Per (ingredient_name, std_unit, supplier_name) basis (named suppliers only):
--        * current price  = qty-weighted avg on that supplier's latest clean purchase day
--        * baseline price = median (percentile_cont 0.5) of that supplier's prior 120-day valid
--                           purchase days (excl. current day, requiring >= 2 prior days)
--        * 5x / 0.2x outlier isolation (per ingredient + std_unit) and internal exclusions
--          (Rendezvény, _KK/_TI/_BI) remain unchanged from 022.
--   2. Per-supplier extra cost:
--        * `sup_est_cost_impact = ROUND((sup_last_price - sup_baseline_price) * sup_qty90)`
--        * Suppliers with pct_change < 10% contribute 0; price drops never offset hikes.
--   3. One row per (ingredient_name, std_unit) on the leaderboard:
--        * Total `est_cost_impact` = SUM of qualifying suppliers' `sup_est_cost_impact`, ranked DESC.
--        * Main row displays the supplier with the highest `sup_est_cost_impact` (lead supplier),
--          so a hike by a non-latest supplier is never masked by a later purchase from another vendor.
--        * `supplier_breakdown` JSONB exposes every active 90d / hiking supplier's baseline, current
--          price, rise %, 90d qty, spend, supplier-switch tag, and extra cost, plus any blank-supplier
--          volume clearly marked as uncounted.
--   4. Supplier-switch diff (mutually exclusive with same-supplier hike):
--        * When a supplier has < 2 own prior days in 120d, falls back to all-supplier prior 120d
--          median (requiring >= 2 prior days and different dominant prior supplier), tagged
--          `supplier_changed = true`, multiplied ONLY by that new supplier's own 90d qty.
--   5. Eligibility thresholds:
--        * 45-day recency checked per hiking supplier (`sup_last_at >= anchor_date - 45`).
--        * 90-day clean spend >= 30,000 Ft checked at ingredient+std_unit total level.
--        * Rise >= 10% checked per supplier.
--   6. Blank/NULL supplier purchases:
--        * Never attributed to any supplier and contribute 0 to `est_cost_impact`; still included
--          in ingredient 90d spend total and listed explicitly in `supplier_breakdown` as uncounted.
--   7. Keeps `analytics.purchasing()` (preserving 024's `purchase_scope_note`), `analytics.audit()`
--      (R2 synchronized with the new `est_cost_impact`), and `analytics.refresh_all()` aligned.
--
-- Ownership & grants:
--   * All objects owned by `postgres`; internal helpers locked down; public RPCs granted to
--     `authenticated` only; `refresh_all()` granted to `fruitsys_sync`.
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- Drop dependent matview & old signature before recreating with expanded columns
drop materialized view if exists analytics.mv_ingredient_prices cascade;
drop function if exists analytics.compute_ingredient_prices(int[]);

-- ------------------------------------------------------------------------------------------------
-- 1. analytics.compute_ingredient_prices(p_wh int[]) — per-supplier impact + breakdown JSONB
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.compute_ingredient_prices(p_wh int[])
returns table (
  ingredient_name       text,
  std_unit              text,
  warehouse_ids         int[],
  last_at               date,
  last_price            numeric,
  baseline_price        numeric,
  pct_change            numeric,
  spend90               numeric,
  qty90                 numeric,
  est_cost_impact       numeric,
  prior_days            int,
  last_supplier         text,
  baseline_supplier     text,
  supplier_changed      boolean,
  is_alert              boolean,
  severity              text,
  anchor_date           date,
  hiking_supplier_count int,
  supplier_breakdown    jsonb
)
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with base as materialized (
    select
      sdl.ingredient_name,
      date(timezone('Europe/Budapest', sd.at)) as d,
      coalesce(sd.to_warehouse_id, sdl.warehouse_id) as warehouse_id,
      nullif(trim(coalesce(sd.supplier_name, '')), '') as supplier_name,
      u.std_unit,
      sdl.qty * u.qty_factor as norm_qty,
      sdl.unit_price_net * u.price_factor as norm_price,
      coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) as line_total_net
    from fruitsys.stock_doc_lines sdl
    join fruitsys.stock_docs sd on sd.id = sdl.doc_id
    cross join lateral analytics.normalize_purchase_unit(sdl.unit_name) u
    where sd.type = 'bevetelezes'
      and coalesce(sd.to_warehouse_id, sdl.warehouse_id) = any(p_wh)
      and sdl.qty is not null and sdl.qty > 0
      and sdl.unit_price_net is not null and sdl.unit_price_net > 0
      and coalesce(sdl.value_net, sdl.qty * sdl.unit_price_net) > 0
      and coalesce(trim(sdl.ingredient_name), '') <> ''
      and coalesce(trim(sdl.unit_name), '') <> ''
      and not analytics.is_excluded_purchase_line(sd.supplier_name, sdl.ingredient_name)
  ),
  anchor as (
    select greatest(
      coalesce((select max(b.d) from base b), current_date),
      coalesce((select max(business_date) from analytics.mv_sales_daily),
               (select max(b.d) from base b), current_date)
    ) as max_d
  ),
  med_ref as materialized (
    select
      b.ingredient_name,
      b.std_unit,
      case
        when count(*) filter (where b.d >= a.max_d - 180) >= 3
        then (percentile_disc(0.5) within group (order by b.norm_price)
              filter (where b.d >= a.max_d - 180))::numeric
        else (percentile_disc(0.5) within group (order by b.norm_price))::numeric
      end as ref_median,
      count(*) as total_lines
    from base b
    cross join anchor a
    group by b.ingredient_name, b.std_unit
  ),
  -- Rule 5 (from 022): strictly isolate >= 5x or <= 0.2x outlier lines
  clean_lines as materialized (
    select b.*
    from base b
    join med_ref m
      on m.ingredient_name = b.ingredient_name
     and m.std_unit = b.std_unit
    where not (
      m.total_lines >= 3
      and (b.norm_price >= m.ref_median * 5.0 or b.norm_price <= m.ref_median / 5.0)
    )
  ),
  -- Daily weighted average across all lines (used as all-supplier fallback baseline for supplier-switch)
  daily_all as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      c.d,
      sum(c.line_total_net) / nullif(sum(c.norm_qty), 0) as wavg_price
    from clean_lines c
    group by c.ingredient_name, c.std_unit, c.d
  ),
  -- Per-supplier daily weighted average (named suppliers only; blank supplier excluded per Rule 6)
  daily_sup as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      c.supplier_name,
      c.d,
      sum(c.line_total_net) / nullif(sum(c.norm_qty), 0) as wavg_price,
      sum(c.norm_qty) as sup_day_qty,
      sum(c.line_total_net) as sup_day_spend
    from clean_lines c
    where c.supplier_name is not null
    group by c.ingredient_name, c.std_unit, c.supplier_name, c.d
  ),
  -- Ingredient-level aggregates (includes blank supplier in total 90d spend/qty)
  ing_meta as materialized (
    select
      c.ingredient_name,
      c.std_unit,
      array_agg(distinct c.warehouse_id order by c.warehouse_id) as warehouse_ids,
      max(c.d) as any_last_at,
      coalesce(sum(c.line_total_net) filter (where c.d >= a.max_d - 90), 0) as spend90,
      coalesce(sum(c.norm_qty) filter (where c.d >= a.max_d - 90), 0) as qty90,
      coalesce(sum(c.norm_qty) filter (where c.supplier_name is null and c.d >= a.max_d - 90), 0) as blank_qty90,
      coalesce(sum(c.line_total_net) filter (where c.supplier_name is null and c.d >= a.max_d - 90), 0) as blank_spend90,
      max(c.d) filter (where c.supplier_name is null and c.d >= a.max_d - 90) as blank_last_at,
      a.max_d as anchor_date
    from clean_lines c
    cross join anchor a
    group by c.ingredient_name, c.std_unit, a.max_d
  ),
  -- Per-supplier latest clean purchase day & weighted avg price
  sup_latest as materialized (
    select distinct on (ds.ingredient_name, ds.std_unit, ds.supplier_name)
      ds.ingredient_name,
      ds.std_unit,
      ds.supplier_name,
      ds.d as sup_last_at,
      ds.wavg_price as sup_last_price
    from daily_sup ds
    order by ds.ingredient_name, ds.std_unit, ds.supplier_name, ds.d desc
  ),
  -- Per-supplier 90-day clean volume & spend
  sup_win90 as materialized (
    select
      ds.ingredient_name,
      ds.std_unit,
      ds.supplier_name,
      sum(ds.sup_day_qty) as sup_qty90,
      sum(ds.sup_day_spend) as sup_spend90
    from daily_sup ds
    cross join anchor a
    where ds.d >= a.max_d - 90
    group by ds.ingredient_name, ds.std_unit, ds.supplier_name
  ),
  -- Per-supplier own prior 120d median (same-supplier basis)
  sup_prior_same as materialized (
    select
      sl.ingredient_name,
      sl.std_unit,
      sl.supplier_name,
      count(*)::int as same_days,
      (percentile_cont(0.5) within group (order by ds.wavg_price))::numeric as baseline_same
    from sup_latest sl
    join daily_sup ds
      on ds.ingredient_name = sl.ingredient_name
     and ds.std_unit = sl.std_unit
     and ds.supplier_name = sl.supplier_name
     and ds.d < sl.sup_last_at
     and ds.d >= sl.sup_last_at - 120
    group by sl.ingredient_name, sl.std_unit, sl.supplier_name
  ),
  -- All-supplier prior 120d median relative to each supplier's latest day (only for supplier-switch fallback)
  sup_prior_all as materialized (
    select
      sl.ingredient_name,
      sl.std_unit,
      sl.supplier_name,
      count(*)::int as all_days,
      (percentile_cont(0.5) within group (order by da.wavg_price))::numeric as baseline_all
    from sup_latest sl
    left join sup_prior_same ps
      on ps.ingredient_name = sl.ingredient_name
     and ps.std_unit = sl.std_unit
     and ps.supplier_name = sl.supplier_name
    join daily_all da
      on da.ingredient_name = sl.ingredient_name
     and da.std_unit = sl.std_unit
     and da.d < sl.sup_last_at
     and da.d >= sl.sup_last_at - 120
    where coalesce(ps.same_days, 0) < 2
    group by sl.ingredient_name, sl.std_unit, sl.supplier_name
  ),
  -- Dominant prior 120d supplier (for supplier-switch tagging when same_days < 2)
  sup_prior_main as materialized (
    select distinct on (sl.ingredient_name, sl.std_unit, sl.supplier_name)
      sl.ingredient_name,
      sl.std_unit,
      sl.supplier_name,
      ds.supplier_name as prior_main_supplier
    from sup_latest sl
    left join sup_prior_same ps
      on ps.ingredient_name = sl.ingredient_name
     and ps.std_unit = sl.std_unit
     and ps.supplier_name = sl.supplier_name
    join daily_sup ds
      on ds.ingredient_name = sl.ingredient_name
     and ds.std_unit = sl.std_unit
     and ds.d < sl.sup_last_at
     and ds.d >= sl.sup_last_at - 120
    where coalesce(ps.same_days, 0) < 2
    group by sl.ingredient_name, sl.std_unit, sl.supplier_name, ds.supplier_name
    order by sl.ingredient_name, sl.std_unit, sl.supplier_name, sum(ds.sup_day_spend) desc, ds.supplier_name
  ),
  -- Score every named supplier independently (mutually exclusive same-supplier vs supplier-switch)
  sup_scored_raw as (
    select
      sl.ingredient_name,
      sl.std_unit,
      sl.supplier_name,
      sl.sup_last_at,
      sl.sup_last_price,
      coalesce(sw.sup_qty90, 0) as sup_qty90,
      coalesce(sw.sup_spend90, 0) as sup_spend90,
      case
        when coalesce(ps.same_days, 0) >= 2 then ps.baseline_same
        when coalesce(pa.all_days, 0) >= 2
         and pm.prior_main_supplier is not null
         and pm.prior_main_supplier <> sl.supplier_name
        then pa.baseline_all
        else null
      end as baseline_price,
      case
        when coalesce(ps.same_days, 0) >= 2 then ps.same_days
        when coalesce(pa.all_days, 0) >= 2
         and pm.prior_main_supplier is not null
         and pm.prior_main_supplier <> sl.supplier_name
        then pa.all_days
        else 0
      end as prior_days,
      case
        when coalesce(ps.same_days, 0) >= 2 then sl.supplier_name
        when coalesce(pa.all_days, 0) >= 2
         and pm.prior_main_supplier is not null
         and pm.prior_main_supplier <> sl.supplier_name
        then pm.prior_main_supplier
        else null
      end as baseline_supplier,
      case
        when coalesce(ps.same_days, 0) >= 2 then false
        when coalesce(pa.all_days, 0) >= 2
         and pm.prior_main_supplier is not null
         and pm.prior_main_supplier <> sl.supplier_name
        then true
        else false
      end as supplier_changed,
      a.max_d as anchor_date
    from sup_latest sl
    cross join anchor a
    left join sup_win90 sw
      on sw.ingredient_name = sl.ingredient_name
     and sw.std_unit = sl.std_unit
     and sw.supplier_name = sl.supplier_name
    left join sup_prior_same ps
      on ps.ingredient_name = sl.ingredient_name
     and ps.std_unit = sl.std_unit
     and ps.supplier_name = sl.supplier_name
    left join sup_prior_all pa
      on pa.ingredient_name = sl.ingredient_name
     and pa.std_unit = sl.std_unit
     and pa.supplier_name = sl.supplier_name
    left join sup_prior_main pm
      on pm.ingredient_name = sl.ingredient_name
     and pm.std_unit = sl.std_unit
     and pm.supplier_name = sl.supplier_name
  ),
  sup_scored as materialized (
    select
      r.ingredient_name,
      r.std_unit,
      r.supplier_name,
      r.sup_last_at,
      round(r.sup_last_price, 2) as last_price,
      round(r.baseline_price, 2) as baseline_price,
      case
        when r.baseline_price is not null and r.baseline_price > 0
        then round((r.sup_last_price - r.baseline_price) / r.baseline_price * 100.0, 1)
      end as pct_change,
      round(r.sup_qty90, 2) as qty90,
      round(r.sup_spend90) as spend90,
      r.prior_days,
      r.baseline_supplier,
      r.supplier_changed,
      (
        r.sup_last_at >= r.anchor_date - 45
        and r.prior_days >= 2
        and r.baseline_price is not null
        and r.baseline_price > 0
        and round((r.sup_last_price - r.baseline_price) / r.baseline_price * 100.0, 1) >= 10.0
      ) as is_hike,
      case
        when r.sup_last_at >= r.anchor_date - 45
         and r.prior_days >= 2
         and r.baseline_price is not null
         and r.baseline_price > 0
         and round((r.sup_last_price - r.baseline_price) / r.baseline_price * 100.0, 1) >= 10.0
        then greatest(0, round((r.sup_last_price - r.baseline_price) * r.sup_qty90))
        else 0
      end as est_cost_impact
    from sup_scored_raw r
  ),
  -- Choose lead supplier per (ingredient_name, std_unit):
  --   * If any supplier is hiking, pick the hiking supplier with the highest est_cost_impact DESC.
  --   * Otherwise fall back to the most recent supplier (for non-alert inspection rows).
  lead_sup as materialized (
    select distinct on (ss.ingredient_name, ss.std_unit)
      ss.ingredient_name,
      ss.std_unit,
      ss.supplier_name as last_supplier,
      ss.baseline_supplier,
      ss.sup_last_at as last_at,
      ss.last_price,
      ss.baseline_price,
      ss.pct_change,
      ss.prior_days,
      ss.supplier_changed
    from sup_scored ss
    order by
      ss.ingredient_name,
      ss.std_unit,
      ss.is_hike desc,
      ss.est_cost_impact desc nulls last,
      ss.pct_change desc nulls last,
      ss.sup_last_at desc,
      ss.supplier_name asc
  ),
  -- Aggregate per-supplier impacts & build expandable breakdown JSONB (named 90d/hiking + blank 90d)
  sup_rollup as materialized (
    select
      im.ingredient_name,
      im.std_unit,
      coalesce(sum(ss.est_cost_impact) filter (where ss.is_hike), 0) as total_est_cost_impact,
      count(*) filter (where ss.is_hike and ss.est_cost_impact > 0)::int as hiking_supplier_count,
      coalesce(bool_and(ss.supplier_changed) filter (where ss.is_hike and ss.est_cost_impact > 0), false) as all_hikes_are_switch,
      (
        select coalesce(jsonb_agg(item order by ord_group, ord_impact desc, ord_spend desc, ord_name), '[]'::jsonb)
        from (
          select
            case when ss2.is_hike and ss2.est_cost_impact > 0 then 0 else 1 end as ord_group,
            coalesce(ss2.est_cost_impact, 0) as ord_impact,
            coalesce(ss2.spend90, 0) as ord_spend,
            ss2.supplier_name as ord_name,
            jsonb_build_object(
              'supplier_name',     ss2.supplier_name,
              'is_blank_supplier', false,
              'last_at',           ss2.sup_last_at,
              'baseline_price',    ss2.baseline_price,
              'last_price',        ss2.last_price,
              'pct_change',        ss2.pct_change,
              'qty90',             ss2.qty90,
              'spend90',           ss2.spend90,
              'prior_days',        ss2.prior_days,
              'baseline_supplier', ss2.baseline_supplier,
              'supplier_changed',  ss2.supplier_changed,
              'is_hike',           (ss2.is_hike and ss2.est_cost_impact > 0),
              'est_cost_impact',   ss2.est_cost_impact
            ) as item
          from sup_scored ss2
          where ss2.ingredient_name = im.ingredient_name
            and ss2.std_unit = im.std_unit
            and (ss2.is_hike or ss2.qty90 > 0)
          union all
          select
            2 as ord_group,
            0 as ord_impact,
            round(im.blank_spend90) as ord_spend,
            '~blank' as ord_name,
            jsonb_build_object(
              'supplier_name',     null,
              'is_blank_supplier', true,
              'last_at',           im.blank_last_at,
              'baseline_price',    null,
              'last_price',        null,
              'pct_change',        null,
              'qty90',             round(im.blank_qty90, 2),
              'spend90',           round(im.blank_spend90),
              'prior_days',        0,
              'baseline_supplier', null,
              'supplier_changed',  false,
              'is_hike',           false,
              'est_cost_impact',   0
            ) as item
          where im.blank_qty90 > 0
        ) bd
      ) as supplier_breakdown
    from ing_meta im
    left join sup_scored ss
      on ss.ingredient_name = im.ingredient_name
     and ss.std_unit = im.std_unit
    group by im.ingredient_name, im.std_unit, im.blank_qty90, im.blank_spend90, im.blank_last_at
  ),
  -- Fallback latest day when an ingredient had ONLY blank-supplier purchases
  blank_only_latest as (
    select distinct on (da.ingredient_name, da.std_unit)
      da.ingredient_name,
      da.std_unit,
      da.d as last_at,
      round(da.wavg_price, 2) as last_price
    from daily_all da
    order by da.ingredient_name, da.std_unit, da.d desc
  )
  select
    im.ingredient_name,
    im.std_unit,
    im.warehouse_ids,
    coalesce(ls.last_at, bol.last_at) as last_at,
    coalesce(ls.last_price, bol.last_price) as last_price,
    ls.baseline_price,
    ls.pct_change,
    round(im.spend90) as spend90,
    round(im.qty90, 2) as qty90,
    sr.total_est_cost_impact as est_cost_impact,
    coalesce(ls.prior_days, 0) as prior_days,
    ls.last_supplier,
    ls.baseline_supplier,
    case
      when sr.hiking_supplier_count > 0 then sr.all_hikes_are_switch
      else coalesce(ls.supplier_changed, false)
    end as supplier_changed,
    (
      round(im.spend90) >= 30000
      and sr.hiking_supplier_count > 0
      and sr.total_est_cost_impact > 0
    ) as is_alert,
    case
      when coalesce(ls.pct_change, 0) >= 20.0 or coalesce(sr.total_est_cost_impact, 0) >= 50000
      then 'P1'
      else 'P2'
    end as severity,
    im.anchor_date,
    sr.hiking_supplier_count,
    sr.supplier_breakdown
  from ing_meta im
  join sup_rollup sr
    on sr.ingredient_name = im.ingredient_name
   and sr.std_unit = im.std_unit
  left join lead_sup ls
    on ls.ingredient_name = im.ingredient_name
   and ls.std_unit = im.std_unit
  left join blank_only_latest bol
    on bol.ingredient_name = im.ingredient_name
   and bol.std_unit = im.std_unit;
$$;

alter function analytics.compute_ingredient_prices(int[]) owner to postgres;
revoke all on function analytics.compute_ingredient_prices(int[]) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Recreate analytics.mv_ingredient_prices with indexes & grants
-- ------------------------------------------------------------------------------------------------
create materialized view analytics.mv_ingredient_prices as
select *
from analytics.compute_ingredient_prices(
  array(select fruitsys_warehouse_id from sync_ops.map_locations where include_in_analytics)
);

alter materialized view analytics.mv_ingredient_prices owner to postgres;
revoke all on analytics.mv_ingredient_prices from public, anon, authenticated, service_role;
grant select on analytics.mv_ingredient_prices to fruitsys_sync;

create index if not exists mv_ingredient_prices_alert_idx
  on analytics.mv_ingredient_prices (is_alert, est_cost_impact desc)
  where is_alert;
create index if not exists mv_ingredient_prices_name_idx
  on analytics.mv_ingredient_prices (ingredient_name, std_unit);

-- ------------------------------------------------------------------------------------------------
-- 3. analytics.purchasing() — preserve 024's purchase_scope_note + return hiking_supplier_count
--    and supplier_breakdown on every alert row
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.purchasing(
  p_from date default null,
  p_to   date default null,
  p_days int  default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from       date;
  v_to         date;
  v_wh         int[];
  v_rest       int[];
  v_is_group   boolean;
  v_has_sales  boolean := false;
  v_scope_note text := null;
  v_trend      jsonb;
  v_sup        jsonb;
  v_alerts     jsonb;
  v_outliers   jsonb;
  v_anchor     date;
  v_alert_cnt  int := 0;
  v_same_cnt   int := 0;
  v_switch_cnt int := 0;
  v_out_cnt    int := 0;
begin
  v_wh       := analytics.scope_warehouses();
  v_rest     := analytics.scope_restaurants();
  v_is_group := ordering.my_role()::text in ('admin', 'finance_audit');

  if to_regprocedure('analytics.resolve_date_window(date,date,integer,integer,integer[])') is not null then
    execute 'select v_from, v_to from analytics.resolve_date_window($1, $2, $3, 365, $4)'
      into v_from, v_to
      using p_from, p_to, p_days, v_rest;
  else
    v_to := coalesce(p_to, (select max(business_date) from analytics.mv_sales_daily));
    if p_from is not null then
      v_from := p_from;
    elsif p_days is not null and p_days > 0 then
      v_from := v_to - (p_days - 1);
    else
      v_from := v_to - 364;
    end if;
  end if;

  if not v_is_group and v_to is not null
     and to_regprocedure('analytics.purchase_scope_status(integer[],date,boolean)') is not null then
    select exists (
      select 1 from analytics.mv_sales_daily d
      where d.restaurant_id = any(v_rest)
        and d.business_date between v_to - 364 and v_to
        and d.net > 0
    ) into v_has_sales;
    v_scope_note := analytics.purchase_scope_status(v_wh, v_to, v_has_sales);
  end if;

  select coalesce(jsonb_agg(row_to_json(t) order by t.business_month), '[]'::jsonb)
    into v_trend
  from (
    select date_trunc('month', business_date)::date as business_month,
           round(sum(net)) as net,
           sum(docs)       as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to
      and warehouse_id = any(v_wh)
    group by date_trunc('month', business_date)::date
  ) t;

  select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb)
    into v_sup
  from (
    select supplier_name,
           round(sum(net)) as net,
           sum(docs)       as docs
    from analytics.v_purchases_daily
    where business_date between v_from and v_to
      and warehouse_id = any(v_wh)
    group by supplier_name
    order by net desc nulls last
    limit 15
  ) t;

  if v_is_group then
    select max(anchor_date) into v_anchor from analytics.mv_ingredient_prices;

    select
      coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb),
      count(*)::int,
      count(*) filter (where not t.supplier_changed)::int,
      count(*) filter (where t.supplier_changed)::int
      into v_alerts, v_alert_cnt, v_same_cnt, v_switch_cnt
    from (
      select
        ingredient_name,
        std_unit,
        baseline_price,
        last_price,
        pct_change,
        est_cost_impact,
        spend90,
        qty90,
        last_at,
        prior_days,
        last_supplier,
        baseline_supplier,
        supplier_changed,
        severity,
        hiking_supplier_count,
        supplier_breakdown
      from analytics.mv_ingredient_prices
      where is_alert
      order by est_cost_impact desc nulls last, pct_change desc nulls last
      limit 50
    ) t;

    select
      coalesce(jsonb_agg(row_to_json(o)), '[]'::jsonb),
      count(*)::int
      into v_outliers, v_out_cnt
    from (
      select
        doc_id,
        ingredient_name,
        std_unit,
        raw_unit_name,
        purchase_date,
        warehouse_id,
        warehouse_name,
        supplier_name,
        qty,
        norm_qty,
        unit_price_net,
        norm_price,
        median_price,
        ratio,
        line_total_net
      from analytics.mv_price_outliers
      where purchase_date >= anchor_date - 90
      order by purchase_date desc, line_total_net desc nulls last
      limit 50
    ) o;
  else
    with scoped_prices as materialized (
      select * from analytics.compute_ingredient_prices(v_wh)
    ),
    alert_rows as (
      select
        ingredient_name,
        std_unit,
        baseline_price,
        last_price,
        pct_change,
        est_cost_impact,
        spend90,
        qty90,
        last_at,
        prior_days,
        last_supplier,
        baseline_supplier,
        supplier_changed,
        severity,
        hiking_supplier_count,
        supplier_breakdown
      from scoped_prices
      where is_alert
      order by est_cost_impact desc nulls last, pct_change desc nulls last
      limit 50
    )
    select
      (select max(anchor_date) from scoped_prices),
      coalesce((select jsonb_agg(row_to_json(a)) from alert_rows a), '[]'::jsonb),
      (select count(*)::int from alert_rows),
      (select count(*)::int from alert_rows where not supplier_changed),
      (select count(*)::int from alert_rows where supplier_changed)
      into v_anchor, v_alerts, v_alert_cnt, v_same_cnt, v_switch_cnt;

    select
      coalesce(jsonb_agg(row_to_json(o)), '[]'::jsonb),
      count(*)::int
      into v_outliers, v_out_cnt
    from (
      select
        doc_id,
        ingredient_name,
        std_unit,
        raw_unit_name,
        purchase_date,
        warehouse_id,
        warehouse_name,
        supplier_name,
        qty,
        norm_qty,
        unit_price_net,
        norm_price,
        median_price,
        ratio,
        line_total_net
      from analytics.compute_price_outliers(v_wh)
      where purchase_date >= anchor_date - 90
      order by purchase_date desc, line_total_net desc nulls last
      limit 50
    ) o;
  end if;

  return jsonb_build_object(
    'from',                v_from,
    'to',                  v_to,
    'anchor_date',         v_anchor,
    'purchase_scope_note', v_scope_note,
    'trend',               v_trend,
    'suppliers',           v_sup,
    'alerts',              v_alerts,
    'outliers',            v_outliers,
    'alert_meta',          jsonb_build_object(
      'anchor_date',           v_anchor,
      'recency_days',          45,
      'baseline_days',         120,
      'spend_window_days',     90,
      'min_spend_ft',          30000,
      'min_pct_change',        10,
      'outlier_factor',        5,
      'alert_count',           v_alert_cnt,
      'same_supplier_count',   v_same_cnt,
      'supplier_switch_count', v_switch_cnt,
      'outlier_count',         v_out_cnt
    )
  );
end $$;

alter function analytics.purchasing(date, date, int) owner to postgres;
revoke all on function analytics.purchasing(date, date, int) from public, anon;
grant execute on function analytics.purchasing(date, date, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 4. analytics.audit() — R2 stays synchronized with the per-supplier est_cost_impact
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.audit(p_date date default null)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_date     date;
  v_rest     int[];
  v_wh       int[];
  v_is_group boolean;
  v_rows     jsonb;
begin
  v_rest     := analytics.scope_restaurants();
  v_wh       := analytics.scope_warehouses();
  v_is_group := ordering.my_role()::text in ('admin', 'finance_audit');
  v_date     := coalesce(p_date, (select max(business_date) from analytics.mv_sales_daily));

  with checks as (
    -- R1: every analysed restaurant booked revenue on the audit day (TOM has no POS -> info).
    select 'R1' as rule, 'Revenue present per store' as title, mr.restaurant_name as subject,
      case when coalesce(d.gross, 0) > 0 then 'ok' else 'P1' end as severity,
      coalesce(round(d.gross), 0)::text || ' Ft gross' as detail
    from sync_ops.map_restaurants mr
    left join analytics.mv_sales_daily d
      on d.restaurant_id = mr.fruitsys_restaurant_id and d.business_date = v_date
    where mr.include_in_analytics and mr.fruitsys_restaurant_id = any(v_rest)
    union all
    -- R2: verified SKU purchase-price surges (per-supplier est_cost_impact)
    select 'R2', 'Purchase price spikes', ip.ingredient_name,
      ip.severity,
      round(ip.baseline_price)::text || ' -> ' || round(ip.last_price)::text
        || ' Ft/' || ip.std_unit || ' (+' || ip.pct_change || '%, +'
        || coalesce(round(ip.est_cost_impact), 0)::text || ' Ft/90d)'
    from analytics.mv_ingredient_prices ip
    where v_is_group and ip.is_alert and not ip.supplier_changed
    union all
    select 'R2', 'Purchase price spikes', ip.ingredient_name,
      ip.severity,
      round(ip.baseline_price)::text || ' -> ' || round(ip.last_price)::text
        || ' Ft/' || ip.std_unit || ' (+' || ip.pct_change || '%, +'
        || coalesce(round(ip.est_cost_impact), 0)::text || ' Ft/90d)'
    from analytics.compute_ingredient_prices(v_wh) ip
    where (not v_is_group) and ip.is_alert and not ip.supplier_changed
    union all
    -- R3: stock health — negative / absurd valuation (external-POS warehouse TOM downgraded to info).
    select 'R3', 'Stock health', ml.warehouse_name,
      case when ml.is_external_pos then 'info'
           when v.value > 2000000 or v.qty < 0 then 'P0'
           else 'ok' end,
      v.ingredient_name || ': qty ' || v.qty || ', value ' || round(v.value) || ' Ft'
    from analytics.mv_stock_valuation v
    join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = v.warehouse_id
    where (v.value > 2000000 or v.qty < 0) and v.warehouse_id = any(v_wh)
    union all
    -- R4: menu items priced but missing recipe/cost.
    select 'R4', 'Menu without recipe/cost', cc.name,
      'P2', cc.category || ' @ ' || round(cc.price) || ' Ft'
    from fruitsys.cost_calc cc
    where coalesce(cc.inactive, false) = false and cc.price > 0 and (cc.cost_net is null or cc.cost_net = 0)
      and cc.restaurant_id = any(v_rest)
  )
  select coalesce(jsonb_agg(row_to_json(c)), '[]'::jsonb) into v_rows
  from (select * from checks order by rule, (severity = 'ok'), subject limit 500) c;

  return jsonb_build_object('date', v_date, 'checks', v_rows);
end $$;

alter function analytics.audit(date) owner to postgres;
revoke all on function analytics.audit(date) from public, anon;
grant execute on function analytics.audit(date) to authenticated;

notify pgrst, 'reload schema';
