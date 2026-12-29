-- ================================================================================================
-- 024_food_cost_edge_cases.sql
-- Fixes two food-cost ratio edge cases on top of 019/021/022/023:
--
--   1. Non-regular direct-purchasing stores (single-store scope):
--      Stores that do not meet `analytics.settings.food_cost_active_min_days` (24 distinct
--      bevetelezes days in the trailing 365 days ending at window end) are not eligible for
--      direct purchase-completeness tracking — e.g. Tigris (8 days/365d, 1 doc in 30d -> fake
--      0.5% green light) and Time Out Market (0 direct purchase days, supplied by Central Kitchen).
--      When NO warehouse in the scoped set is a regular direct purchaser:
--        * `food_cost_pct` is NULL (ratio suppressed)
--        * `food_cost_light` is 'na' (traffic light suppressed)
--        * `food_cost_complete` is false
--        * `food_cost_na_reason` is dynamically classified without hardcoding store names:
--            - 'central_kitchen'      when the scoped warehouse receives transfers (`atvetelezes`)
--              from an `is_central_kitchen` warehouse within 365 days, OR is an analytics-active
--              non-CK store with sales while an active Central Kitchen warehouse exists;
--            - 'no_regular_purchases' (neutral wording) otherwise (e.g. dormant/unlinked stores
--              such as Black Swan or legacy Központi Raktár where CK supply is not factual).
--      Group-level numbers are completely unchanged (Group includes regular purchasers 2, 5, 7).
--      Per-store rows in `overview.stores[]` expose the same store-scoped food-cost fields so
--      admin/finance_audit switching Overview to "By store" sees identical accuracy to a store
--      manager. `purchasing()` also surfaces `purchase_scope_note` for single-store callers.
--
--   2. Net-revenue denominator invariant under Nettó / Bruttó toggle:
--      Goods-in (`v_purchases_daily.net`) is always net (ex-VAT). Previously `overview()` divided
--      net purchases by `v_rev`, which switched to gross when `p_net = false`, causing a fake drop
--      in `food_cost_pct` (e.g. 14.4% -> 12.5%) and potentially flipping traffic lights.
--      Now `food_cost_pct` and `food_cost_light` ALWAYS use net revenue (`sum(net)`) as the
--      denominator regardless of `p_net`. Displayed revenue / avg_check / delta still respect `p_net`.
--
-- Ownership & grants:
--   * All created/replaced functions are owned by `postgres`.
--   * Internal helpers revoke all privileges from public, anon, authenticated, service_role.
--   * Public RPCs grant EXECUTE only to `authenticated` (never `anon` or `public`).
-- ================================================================================================

set check_function_bodies = off;

-- ------------------------------------------------------------------------------------------------
-- 1. Dynamic regular-purchaser classifier (no hardcoded warehouse IDs or store names)
--    Returns:
--      NULL                   -> at least one warehouse in p_wh is a regular direct purchaser
--      'central_kitchen'      -> no regular direct purchaser in p_wh, and store is CK-supplied
--      'no_regular_purchases' -> no regular direct purchaser in p_wh, neutral explanation
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.purchase_scope_status(
  p_wh        int[],
  p_to        date,
  p_has_sales boolean default false
)
returns text
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with cfg as (
    select coalesce((select value from analytics.settings where key = 'food_cost_active_min_days'), 24) as amin
  ),
  regular as (
    select sd.to_warehouse_id as wh
    from fruitsys.stock_docs sd
    where sd.type = 'bevetelezes'
      and sd.to_warehouse_id = any(p_wh)
      and (timezone('Europe/Budapest', sd.at))::date between p_to - 364 and p_to
    group by sd.to_warehouse_id
    having count(distinct (timezone('Europe/Budapest', sd.at))::date) >= (select amin from cfg)
  ),
  ck_active as (
    select exists (
      select 1
      from sync_ops.map_locations ck
      where ck.is_central_kitchen
        and (
          select count(distinct (timezone('Europe/Budapest', sd.at))::date)
          from fruitsys.stock_docs sd
          where sd.type = 'bevetelezes'
            and sd.to_warehouse_id = ck.fruitsys_warehouse_id
            and (timezone('Europe/Budapest', sd.at))::date between p_to - 364 and p_to
        ) >= (select amin from cfg)
    ) as ok
  ),
  ck_transfers as (
    select exists (
      select 1
      from fruitsys.stock_docs sd
      join sync_ops.map_locations ck
        on ck.fruitsys_warehouse_id = sd.from_warehouse_id
       and ck.is_central_kitchen
      where sd.type = 'atvetelezes'
        and sd.to_warehouse_id = any(p_wh)
        and (timezone('Europe/Budapest', sd.at))::date between p_to - 364 and p_to
    ) as ok
  ),
  analytics_store as (
    select exists (
      select 1
      from sync_ops.map_locations ml
      where ml.fruitsys_warehouse_id = any(p_wh)
        and ml.include_in_analytics
        and not coalesce(ml.is_central_kitchen, false)
    ) as ok
  )
  select case
    when p_wh is null or cardinality(p_wh) = 0 or p_to is null then null
    when exists (select 1 from regular) then null
    when (select ok from ck_transfers)
      or (coalesce(p_has_sales, false) and (select ok from analytics_store) and (select ok from ck_active))
      then 'central_kitchen'
    else 'no_regular_purchases'
  end;
$$;

alter function analytics.purchase_scope_status(int[], date, boolean) owner to postgres;
revoke all on function analytics.purchase_scope_status(int[], date, boolean) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. analytics.purchase_completeness() — preserve all 019/021 fields and add regular_warehouses
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.purchase_completeness(p_wh int[], p_from date, p_to date)
returns jsonb
language sql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with cfg as (
    select coalesce((select value from analytics.settings where key = 'food_cost_stale_days'), 14)       as n,
           coalesce((select value from analytics.settings where key = 'food_cost_missing_share'), 0.25)   as p,
           coalesce((select value from analytics.settings where key = 'food_cost_active_min_days'), 24)   as amin
  ),
  regular as (
    select sd.to_warehouse_id as wh
    from fruitsys.stock_docs sd
    where sd.type = 'bevetelezes'
      and sd.to_warehouse_id = any(p_wh)
      and (timezone('Europe/Budapest', sd.at))::date between p_to - 364 and p_to
    group by sd.to_warehouse_id
    having count(distinct (timezone('Europe/Budapest', sd.at))::date) >= (select amin from cfg)
  ),
  wh_rest as (
    select ml.fruitsys_warehouse_id as wh, mr.fruitsys_restaurant_id as rest, ml.warehouse_name
    from sync_ops.map_locations ml
    left join sync_ops.map_restaurants mr on mr.location_id = ml.location_id
  ),
  pdays as (
    select distinct sd.to_warehouse_id as wh, (timezone('Europe/Budapest', sd.at))::date as d
    from fruitsys.stock_docs sd
    join regular r on r.wh = sd.to_warehouse_id
    where sd.type = 'bevetelezes'
  ),
  cal as (
    select r.wh, g::date as d
    from regular r, generate_series(p_from, p_to, interval '1 day') g
  ),
  daym as (
    select c.wh, c.d,
      exists (select 1 from pdays p where p.wh = c.wh and p.d = c.d) as purchased,
      (select max(p.d) from pdays p where p.wh = c.wh and p.d <= c.d) as prev_p,
      coalesce(
        (select sd2.receipts > 0
           from analytics.mv_sales_daily sd2
           join wh_rest wr on wr.wh = c.wh and wr.rest = sd2.restaurant_id
          where sd2.business_date = c.d),
        (select wr.rest is null from wh_rest wr where wr.wh = c.wh)
      ) as open
    from cal c
  ),
  flags as (
    select wh, d, open, purchased, prev_p,
      (open and not purchased and (prev_p is null or (d - prev_p) > (select n from cfg))) as missing
    from daym
  ),
  perwh as (
    select f.wh,
      count(*) filter (where open)    as open_days,
      count(*) filter (where missing) as missing_days,
      (select max(p.d) from pdays p where p.wh = f.wh and p.d <= p_to) as last_doc,
      bool_or(missing and d = p_to
              and not exists (select 1 from pdays p where p.wh = f.wh and p.d > p_to)) as tail_recent
    from flags f
    group by f.wh
  ),
  scored as (
    select pw.*, wr.warehouse_name,
      (pw.tail_recent
       or (pw.open_days > 0 and pw.missing_days::numeric / pw.open_days >= (select p from cfg))) as flagged
    from perwh pw
    join wh_rest wr on wr.wh = pw.wh
  )
  select jsonb_build_object(
    'incomplete',              coalesce(bool_or(flagged), false),
    'stale_days',              (select n from cfg),
    'missing_share_threshold', (select p from cfg),
    'window_days',             (p_to - p_from + 1),
    'regular_warehouses',      (select count(*)::int from regular),
    'stores', coalesce(jsonb_agg(jsonb_build_object(
        'warehouse_id',   wh,
        'warehouse_name', warehouse_name,
        'last_doc',       last_doc,
        'missing_days',   missing_days,
        'open_days',      open_days,
        'reason',         case when tail_recent then 'recent' else 'share' end
      ) order by wh) filter (where flagged), '[]'::jsonb)
  )
  from scored;
$$;

alter function analytics.purchase_completeness(int[], date, date) owner to postgres;
revoke all on function analytics.purchase_completeness(int[], date, date) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. analytics.overview() — always use net revenue as food-cost denominator + suppress ratio/light
--    when scoped warehouse(s) have no regular direct purchasing (both KPI and per-store rows).
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.overview(
  p_from date    default null,
  p_to   date    default null,
  p_net  boolean default true,
  p_days int     default null
)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_from        date;
  v_to          date;
  v_prev_from   date;
  v_prev_to     date;
  v_window_days int;
  v_rest        int[];
  v_wh          int[];
  v_res         jsonb;
  v_rev         numeric;
  v_rev_net     numeric;
  v_prev        numeric;
  v_rc          bigint;
  v_storno      bigint;
  v_guests      numeric;
  v_purch       numeric;
  v_dq          jsonb;
  v_single_day  boolean;
  v_fc_na_why   text;
  v_fc_na       boolean;
  v_complete    boolean;
begin
  v_rest := analytics.scope_restaurants();
  v_wh   := analytics.scope_warehouses();

  select w.v_from, w.v_to into v_from, v_to
  from analytics.resolve_date_window(p_from, p_to, p_days, 30, v_rest) w;

  v_window_days := case when v_from is not null and v_to is not null then (v_to - v_from) + 1 else 0 end;
  v_prev_to     := case when v_from is not null then v_from - 1 else null end;
  v_prev_from   := case when v_prev_to is not null then v_prev_to - (v_to - v_from) else null end;

  select coalesce(sum(case when p_net then net else gross end), 0),
         coalesce(sum(net), 0),
         coalesce(sum(receipts), 0),
         coalesce(sum(storno_receipts), 0),
         coalesce(sum(guests), 0)
    into v_rev, v_rev_net, v_rc, v_storno, v_guests
  from analytics.mv_sales_daily
  where business_date between v_from and v_to and restaurant_id = any(v_rest);

  select coalesce(sum(case when p_net then net else gross end), 0)
    into v_prev
  from analytics.mv_sales_daily
  where business_date between v_prev_from and v_prev_to and restaurant_id = any(v_rest);

  -- Goods-in on the SAME day window as sales (PR #17 day-exact net basis).
  select coalesce(round(sum(net)), 0) into v_purch
  from analytics.v_purchases_daily
  where business_date between v_from and v_to and warehouse_id = any(v_wh);

  -- Check regular direct purchasing first: non-regular single-store scopes suppress ratio & light.
  v_single_day := (v_window_days = 1);
  v_fc_na_why := case
    when v_from is not null and v_to is not null
      then analytics.purchase_scope_status(v_wh, v_to, v_rev_net > 0)
    else null
  end;
  v_fc_na := (v_fc_na_why is not null);

  v_dq := case
    when v_from is not null and v_to is not null
      then analytics.purchase_completeness(v_wh, v_from, v_to)
    else jsonb_build_object(
      'incomplete', false, 'stale_days', 14, 'missing_share_threshold', 0.25,
      'window_days', 0, 'regular_warehouses', 0, 'stores', '[]'::jsonb
    )
  end;
  v_complete := (not v_fc_na) and (not coalesce((v_dq->>'incomplete')::boolean, false)) and (not v_single_day);

  -- Per-store breakdown including equal-length previous-period revenue & store-level food cost
  -- (net revenue denominator invariant + dynamic non-regular-purchaser N/A classification).
  select coalesce(jsonb_agg(row_to_json(s)), '[]'::jsonb) into v_res from (
    with curr as (
      select mr.restaurant_name as store,
             d.restaurant_id,
             ml.fruitsys_warehouse_id as warehouse_id,
             round(sum(case when p_net then d.net else d.gross end)) as revenue,
             coalesce(sum(d.net), 0) as revenue_net,
             sum(d.receipts) as receipts,
             sum(d.storno_receipts) as storno,
             round(sum(d.guests)) as guests,
             case when sum(d.receipts) > 0
                  then round(sum(case when p_net then d.net else d.gross end) / sum(d.receipts)) end as avg_check
      from analytics.mv_sales_daily d
      join sync_ops.map_restaurants mr on mr.fruitsys_restaurant_id = d.restaurant_id
      left join sync_ops.map_locations ml on ml.location_id = mr.location_id
      where d.business_date between v_from and v_to and d.restaurant_id = any(v_rest)
      group by mr.restaurant_name, d.restaurant_id, ml.fruitsys_warehouse_id
    ),
    prev as (
      select d.restaurant_id,
             round(sum(case when p_net then d.net else d.gross end)) as revenue_prev
      from analytics.mv_sales_daily d
      where d.business_date between v_prev_from and v_prev_to and d.restaurant_id = any(v_rest)
      group by d.restaurant_id
    ),
    store_purch as (
      select vp.warehouse_id,
             coalesce(round(sum(vp.net)), 0) as purchases
      from analytics.v_purchases_daily vp
      where vp.business_date between v_from and v_to
        and vp.warehouse_id = any(v_wh)
      group by vp.warehouse_id
    ),
    enriched as (
      select c.store,
             c.restaurant_id,
             c.warehouse_id,
             c.revenue,
             round(c.revenue_net) as revenue_net,
             c.receipts,
             c.storno,
             c.guests,
             c.avg_check,
             coalesce(p.revenue_prev, 0) as revenue_prev,
             case when coalesce(p.revenue_prev, 0) > 0
                  then round((c.revenue - p.revenue_prev) / p.revenue_prev * 100, 1) end as revenue_delta_pct,
             coalesce(sp.purchases, 0) as purchases,
             case
               when c.warehouse_id is not null and v_from is not null and v_to is not null
                 then analytics.purchase_scope_status(array[c.warehouse_id], v_to, c.revenue_net > 0)
               else 'no_regular_purchases'
             end as fc_na_reason,
             case
               when c.warehouse_id is not null and v_from is not null and v_to is not null
                 then analytics.purchase_completeness(array[c.warehouse_id], v_from, v_to)
               else jsonb_build_object(
                 'incomplete', false, 'stale_days', 14, 'missing_share_threshold', 0.25,
                 'window_days', v_window_days, 'regular_warehouses', 0, 'stores', '[]'::jsonb
               )
             end as fc_dq,
             c.revenue_net as rev_net_exact
      from curr c
      left join prev p on p.restaurant_id = c.restaurant_id
      left join store_purch sp on sp.warehouse_id = c.warehouse_id
    )
    select e.store,
           e.restaurant_id,
           e.revenue,
           e.revenue_net,
           e.receipts,
           e.storno,
           e.guests,
           e.avg_check,
           e.revenue_prev,
           e.revenue_delta_pct,
           e.purchases,
           case
             when e.fc_na_reason is not null then null
             when e.rev_net_exact > 0 then round(e.purchases / e.rev_net_exact * 100, 1)
           end as food_cost_pct,
           (e.fc_na_reason is null
            and not coalesce((e.fc_dq->>'incomplete')::boolean, false)
            and not v_single_day) as food_cost_complete,
           v_single_day as food_cost_single_day,
           e.fc_na_reason as food_cost_na_reason,
           e.fc_dq as food_cost_dq,
           case
             when e.fc_na_reason is not null then 'na'
             when coalesce((e.fc_dq->>'incomplete')::boolean, false) or v_single_day then 'incomplete'
             when e.rev_net_exact <= 0 then 'na'
             when e.purchases / e.rev_net_exact * 100 >= 38 then 'red'
             when e.purchases / e.rev_net_exact * 100 >= 35 then 'amber'
             else 'green'
           end as food_cost_light
    from enriched e
    order by e.revenue desc nulls last
  ) s;

  return jsonb_build_object(
    'from',        v_from,
    'to',          v_to,
    'prev_from',   v_prev_from,
    'prev_to',     v_prev_to,
    'window_days', v_window_days,
    'net',         p_net,
    'kpis', jsonb_build_object(
      'revenue',              round(v_rev),
      'revenue_net',          round(v_rev_net),
      'revenue_prev',         round(v_prev),
      'revenue_delta_pct',    case when v_prev > 0 then round((v_rev - v_prev) / v_prev * 100, 1) end,
      'receipts',             v_rc,
      'avg_check',            case when v_rc > 0 then round(v_rev / v_rc) end,
      'guests',               round(v_guests),
      'storno_rate',          case when (v_rc + v_storno) > 0 then round(v_storno::numeric / (v_rc + v_storno) * 100, 2) end,
      'purchases',            round(v_purch),
      'food_cost_pct',        case
        when v_fc_na then null
        when v_rev_net > 0 then round(v_purch / v_rev_net * 100, 1) end,
      'food_cost_complete',   v_complete,
      'food_cost_single_day', v_single_day,
      'food_cost_na_reason',  v_fc_na_why,
      'food_cost_dq',         v_dq,
      'food_cost_light', case
        when v_fc_na then 'na'
        when not v_complete then 'incomplete'
        when v_rev_net <= 0 then 'na'
        when v_purch / v_rev_net * 100 >= 38 then 'red'
        when v_purch / v_rev_net * 100 >= 35 then 'amber'
        else 'green' end
    ),
    'stores', v_res
  );
end $$;

alter function analytics.overview(date, date, boolean, int) owner to postgres;
revoke all on function analytics.overview(date, date, boolean, int) from public, anon;
grant execute on function analytics.overview(date, date, boolean, int) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 4. analytics.purchasing() — preserve 022 price-surge v2 verbatim + expose purchase_scope_note
--    so non-regular single-store scopes (e.g. Tigris, Time Out) explain why direct docs are sparse.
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
  -- Enforces 5-role access gate via require_read_access()
  v_wh       := analytics.scope_warehouses();
  v_rest     := analytics.scope_restaurants();
  v_is_group := ordering.my_role()::text in ('admin', 'finance_audit');

  -- Date window resolution: delegate to 021 helper when installed; fallback cleanly otherwise.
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

  if not v_is_group and v_to is not null then
    select exists (
      select 1 from analytics.mv_sales_daily d
      where d.restaurant_id = any(v_rest)
        and d.business_date between v_to - 364 and v_to
        and d.net > 0
    ) into v_has_sales;
    v_scope_note := analytics.purchase_scope_status(v_wh, v_to, v_has_sales);
  end if;

  -- Monthly goods-in trend (day-exact within [v_from, v_to])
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

  -- Top suppliers (day-exact within [v_from, v_to])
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

  -- Price-rise alerts (Rules 1..7) & 5x outliers (Rule 5)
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
        severity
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
        severity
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

notify pgrst, 'reload schema';
