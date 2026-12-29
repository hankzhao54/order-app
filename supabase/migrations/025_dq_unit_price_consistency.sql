-- ================================================================================================
-- 025_dq_unit_price_consistency.sql
-- Fixes unit-price vs book-value inconsistency in `analytics.dq_items()` (Problem Items board):
--
--   Why:
--     * `analytics.mv_stock_valuation.value` is calculated from `fifo_price` (`round(qty * fifo_price)`),
--       whereas `020_dq_items_readable.sql` returned `v.last_price` as the card's `unit_price`, and
--       used ETL's `fifo_unit_cost` inside the `unit_price_abnormal` issue params.
--     * Result: cards showed mismatched or contradictory unit prices — e.g. Neo `Jázmin tea`
--       (`1 246 500 g`, `4 986 000 Ft`) displayed `0 Ft/g` (`last_price = 0` vs `fifo_price = 4`),
--       and `Darált Sertés Mix_KK`, `Vörös Marha_KK`, `Paradicsom szósz_KK` displayed two different
--       unit prices on the same card.
--
--   Fix:
--     1. Compute a single canonical valuation unit price per material row when `qty > 0`:
--          `val_unit_price = round((v.value / v.qty)::numeric, 4)`
--        (verified against `v.fifo_price` across all 2,309 rows of `mv_stock_valuation`).
--     2. When `qty <= 0` (zero or negative stock), NEVER divide by zero/negative: `val_unit_price`
--        is `NULL`, so the frontend displays a clear "N/A (qty <= 0)" explanation.
--     3. Both the card's top-level `unit_price` AND any `unit_price_abnormal` issue explanation use
--        that exact same `val_unit_price` whenever `val_unit_price` itself exceeds the unit-price
--        anomaly threshold (`> 50` for `g`/`gr`/`gramm`/`ml`, `> 100000` for other units).
--        When an ETL flag was raised solely on `last_unit_cost` while the valuation unit price is
--        normal (`<= threshold`), `params` emits `price_source = 'last_only'` (omitting a second
--        conflicting `unit_price`) so a single card NEVER displays two different unit prices.
--
-- Ownership & grants:
--   * Owned by `postgres`; `EXECUTE` granted only to `authenticated` (`public`/`anon` revoked).
--   * Non-destructive, re-runnable, zero writes to `fruitsys.*` or `sync_ops.dq_flags`.
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

create or replace function analytics.dq_items(p_severity text default null)
returns jsonb
language plpgsql stable security definer
set search_path = analytics, sync_ops, ordering, public
as $$
declare
  v_wh int[]; v_rest int[]; v_admin boolean; v_date date;
  v_rows jsonb; v_counts jsonb; v_raw int; v_dedup int; v_unident int;
begin
  v_wh := analytics.scope_warehouses();
  v_rest := analytics.scope_restaurants();
  v_admin := analytics.is_admin();
  select max(snapshot_date) into v_date from fruitsys.daily_stock_snapshots;

  -- raw flag total in the caller's scope (pre-dedup)
  select count(*)::int into v_raw
  from sync_ops.dq_flags f
  where v_admin or f.warehouse_id = any(v_wh) or f.restaurant_id = any(v_rest);

  -- de-duplicated group list with its top severity + whether its material resolved, for counts
  with grp as (
    select
      case
        when f.entity_type in ('stock_level','fruitsys.stock_levels','fruitsys.stock_doc_lines')
          then 'm:' || coalesce(f.warehouse_id::text,'?') || ':' ||
               coalesce(
                 case when f.source='analytics.rebuild' then f.entity_ref end,
                 (select v.ingredient_name from analytics.mv_stock_valuation v
                   where v.warehouse_id = f.warehouse_id
                     and v.ingredient_id = (f.detail->>'fs_ingredient_id')::int limit 1),
                 'ING#'||coalesce(f.detail->>'fs_ingredient_id', f.entity_ref, '?'))
        when f.entity_type='product' then 'p:'||coalesce(f.restaurant_id::text,'')||':'||coalesce(f.entity_ref,'?')
        else 'r:'||coalesce(f.entity_ref,'?')
      end as gkey,
      case when f.entity_type in ('stock_level','fruitsys.stock_levels','fruitsys.stock_doc_lines')
             and f.source <> 'analytics.rebuild'
             and not exists (select 1 from analytics.mv_stock_valuation v
                              where v.warehouse_id = f.warehouse_id
                                and v.ingredient_id = (f.detail->>'fs_ingredient_id')::int)
           then true else false end as maybe_unident,
      case f.severity when 'P0' then 0 when 'P1' then 1 else 2 end as sev_rank
    from sync_ops.dq_flags f
    where v_admin or f.warehouse_id = any(v_wh) or f.restaurant_id = any(v_rest)
  ),
  rows_g as (
    select gkey, min(sev_rank) as sev_rank, bool_and(maybe_unident) as unidentified
    from grp group by gkey
  )
  select
    coalesce(jsonb_object_agg(sev, c), '{}'::jsonb),
    coalesce(sum(c),0)::int,
    coalesce(sum(u),0)::int
  into v_counts, v_dedup, v_unident
  from (
    select case sev_rank when 0 then 'P0' when 1 then 'P1' else 'P2' end as sev,
           count(*) c, count(*) filter (where unidentified) u
    from rows_g group by 1
  ) s;

  -- visible rows (respect severity filter, sort by impact desc, cap at 500)
  select coalesce(jsonb_agg(row_to_json(t) order by t.sort_impact desc nulls last, t.subject), '[]'::jsonb)
  into v_rows
  from (
    with scoped as (
      select f.id, f.source, f.severity, f.kind, f.entity_type, f.entity_ref,
             f.warehouse_id, f.restaurant_id, f.detail,
             case when f.detail ? 'fs_ingredient_id' then (f.detail->>'fs_ingredient_id')::int end as fs_ing_id,
             case
               when f.entity_type in ('stock_level','fruitsys.stock_levels','fruitsys.stock_doc_lines') then 'material'
               when f.entity_type = 'product' then 'product' else 'receipt' end as subj
      from sync_ops.dq_flags f
      where v_admin or f.warehouse_id = any(v_wh) or f.restaurant_id = any(v_rest)
    ),
    resolved as (
      select s.*,
             coalesce(case when s.subj='material' and s.source='analytics.rebuild' then s.entity_ref end,
                      v.ingredient_name) as mat_name,
             v.unit,
             v.qty,
             v.fifo_price,
             v.last_price,
             round(v.value) as book_value,
             -- Canonical valuation unit price = book value / qty (strictly when qty > 0; never divide by <= 0).
             case
               when v.qty > 0 and v.value is not null then round((v.value / v.qty)::numeric, 4)
               else null
             end as val_unit_price,
             case
               when lower(trim(coalesce(s.detail->>'unit_code', v.unit, ''))) in ('g','gr','gramm','ml')
                 then 50::numeric
               else 100000::numeric
             end as price_threshold,
             ml.warehouse_name
      from scoped s
      left join analytics.mv_stock_valuation v
        on v.warehouse_id = s.warehouse_id
       and ((s.fs_ing_id is not null and v.ingredient_id = s.fs_ing_id)
         or (s.fs_ing_id is null and s.source='analytics.rebuild' and v.ingredient_name = s.entity_ref))
      left join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = s.warehouse_id
    ),
    keyed as (
      select r.*,
        case when r.subj='material'
               then 'm:'||coalesce(r.warehouse_id::text,'?')||':'||coalesce(r.mat_name,'ING#'||coalesce(r.fs_ing_id::text,r.entity_ref,'?'))
             when r.subj='product' then 'p:'||coalesce(r.restaurant_id::text,'')||':'||coalesce(r.entity_ref,'?')
             else 'r:'||coalesce(r.entity_ref,'?') end as gkey,
        analytics.dq_canonical(r.kind) as code,
        jsonb_strip_nulls(jsonb_build_object(
          'value', case when r.subj='material' then r.book_value
                        when r.subj='product' then (r.detail->>'price')::numeric
                        else coalesce((r.detail->>'total')::numeric,(r.detail->>'receipt_total')::numeric) end,
          'qty', case when analytics.dq_canonical(r.kind) in ('negative_stock','qty_extreme') then r.qty else null end,
          'unit', r.unit,
          -- Single valuation unit price across the entire card:
          --   * qty > 0 & valuation unit price > threshold -> emit val_unit_price (identical to card unit_price)
          --   * qty > 0 & valuation unit price <= threshold -> price_source='last_only' (no second conflicting price)
          --   * qty <= 0 -> price_source='qty_nonpositive' (never divide by 0/negative)
          'unit_price', case
            when analytics.dq_canonical(r.kind) <> 'unit_price_abnormal' then null
            when r.val_unit_price is not null and r.val_unit_price > r.price_threshold then r.val_unit_price
            when r.qty is null and r.val_unit_price is null then
              coalesce((r.detail->>'fifo_unit_cost')::numeric,(r.detail->>'avg_unit_cost')::numeric,
                       (r.detail->>'last_unit_cost')::numeric,(r.detail->>'unit_price_net')::numeric,
                       (r.detail->>'last_price')::numeric)
            else null
          end,
          'price_source', case
            when analytics.dq_canonical(r.kind) <> 'unit_price_abnormal' then null
            when r.val_unit_price is not null and r.val_unit_price > r.price_threshold then 'valuation'
            when r.val_unit_price is not null then 'last_only'
            when r.qty is not null and r.qty <= 0 then 'qty_nonpositive'
            else 'flag'
          end,
          'price_unit', case when analytics.dq_canonical(r.kind)='unit_price_abnormal'
                             then coalesce(r.unit, r.detail->>'unit_code') else null end,
          'category', r.detail->>'category',
          'pct', coalesce((r.detail->>'deviation_pct')::numeric,(r.detail->>'variance_pct')::numeric),
          'raw_code', r.kind
        )) as params
      from resolved r
    ),
    issues as (
      select gkey, code,
             min(case severity when 'P0' then 0 when 'P1' then 1 else 2 end) as sev_rank,
             (array_agg(params order by case severity when 'P0' then 0 when 'P1' then 1 else 2 end,
                                         (params->>'value')::numeric desc nulls last))[1] as params
      from keyed group by gkey, code
    ),
    issue_agg as (
      select gkey,
             jsonb_agg(jsonb_build_object('code',code,
               'severity',case sev_rank when 0 then 'P0' when 1 then 'P1' else 'P2' end,
               'params',params) order by sev_rank) as issues,
             min(sev_rank) as sev_rank
      from issues group by gkey
    ),
    groups as (
      select k.gkey, min(k.subj) subj, min(k.warehouse_id) warehouse_id, max(k.warehouse_name) warehouse_name,
             max(k.mat_name) mat_name, max(k.entity_ref) entity_ref, min(k.restaurant_id) restaurant_id,
             max(k.unit) unit, max(k.qty) qty, max(k.val_unit_price) unit_price, max(k.book_value) book_value,
             max((k.detail->>'price')::numeric) product_price,
             bool_and(k.subj='material' and k.mat_name is null) unidentified
      from keyed k group by k.gkey
    )
    select
      case ia.sev_rank when 0 then 'P0' when 1 then 'P1' else 'P2' end as severity,
      g.subj as subject_type,
      g.warehouse_id, g.warehouse_name,
      coalesce(g.mat_name, case when g.subj<>'material' then g.entity_ref end) as subject,
      (not g.unidentified) as identified,
      g.entity_ref as ref,
      g.unit,
      g.qty,
      g.unit_price,
      coalesce(g.book_value, g.product_price) as book_value,
      coalesce(abs(g.book_value), g.product_price, 0) as sort_impact,
      ia.issues
    from groups g
    join issue_agg ia on ia.gkey = g.gkey
    where p_severity is null or (case ia.sev_rank when 0 then 'P0' when 1 then 'P1' else 'P2' end) = p_severity
    order by sort_impact desc nulls last
    limit 500
  ) t;

  return jsonb_build_object(
    'snapshot_date', v_date,
    'raw_count', v_raw,
    'dedup_count', v_dedup,
    'unidentified_count', v_unident,
    'counts', v_counts,
    'rows', v_rows
  );
end $$;

alter function analytics.dq_canonical(text) owner to postgres;
revoke all on function analytics.dq_canonical(text) from public, anon, authenticated, service_role;

alter function analytics.dq_items(text) owner to postgres;
revoke all on function analytics.dq_items(text) from public, anon;
grant execute on function analytics.dq_items(text) to authenticated;

notify pgrst, 'reload schema';
