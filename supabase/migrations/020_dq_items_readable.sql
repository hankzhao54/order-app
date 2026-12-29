-- 020: human-readable "problem items" board (经营总览 → 库存对账与数据体检 → 问题物料清单)
-- ================================================================================================
-- Additive, re-runnable. MUST be applied as supabase_admin (the only superuser on this VPS; the
-- owner of the 012/013 SECURITY DEFINER analytics functions this one sits beside). `postgres` is not
-- a superuser here. Single transaction; sets a short lock_timeout; reloads the PostgREST cache at the
-- end. Does NOT modify any existing migration, any sync_ops.dq_flags row, or any fruitsys.* table.
--
-- Why: the board rendered raw internal codes and English ETL/log strings with no warehouse, material,
-- qty, unit, unit price or impact amount — unreadable for the operator (see boss screenshot). The ETL
-- (source='fruitsys_etl') and the in-DB rebuild (source='analytics.rebuild') each flag the SAME items
-- with DIFFERENT codes/labels, so the list also double-counted every problem material.
--
-- This migration adds ONE read-only RPC, analytics.dq_items(p_severity), that:
--   * resolves every stock flag back to its warehouse (sync_ops.map_locations) and material
--     (analytics.mv_stock_valuation, by (warehouse_id, ingredient_id) for ETL rows or by
--     (warehouse_id, ingredient_name) for rebuild rows) with its current book qty / unit / unit price
--     / book value;
--   * de-duplicates to ONE row per (warehouse, material) — or per product / per receipt for the two
--     non-material data-health checks — and lists every distinct problem that material hit, after
--     folding the two sources' codes into one canonical issue per problem;
--   * returns BOTH the raw flag count and the de-duplicated row count, plus the number of rows whose
--     material could not be resolved (shown as "未能识别物料 / Nem azonosított / Unidentified" with a
--     traceable ref — currently 0 in prod, but handled so a future unmapped ingredient never blanks);
--   * emits STRUCTURED params per issue (numbers only, no English prose) so the frontend renders the
--     explanation in zh/hu/en; the raw English label is never shown.
--   * enforces the exact same visibility rule as the old dq_list: admin sees all included
--     warehouses/restaurants, everyone else only their own. anon gets no execute.
--
-- The old analytics.dq_list(text) is left untouched (harmless) so nothing else breaks; the frontend
-- is repointed at dq_items. A later task will add the "unverified valuation" relabel and the three
-- anomaly-isolation rules — this RPC keeps the de-dup + structured params it will build on.

set local lock_timeout = '5s';

-- ---- canonical issue mapping -------------------------------------------------------------------
-- Folds the two sources' raw codes into one stable issue key the frontend has zh/hu/en text for.
--   stock_value_high     ← huge_unit_value / STOCK_VALUE_EXTREME
--   unit_price_abnormal  ← unit_price_suspect / UNIT_PRICE_ANOMALY_G_ML
--   negative_stock       ← negative_stock / NEGATIVE_STOCK_EXTREME
--   qty_extreme          ← QTY_EXTREME_KG_L
--   sold_without_recipe  ← sold_without_recipe
--   receipt_imbalance    ← receipt_imbalance / RECEIPT_TOTAL_DEVIATION
--   consumption_variance ← CONSUMPTION_VARIANCE
--   other                ← anything new/unknown (frontend shows a generic readable fallback)
create or replace function analytics.dq_canonical(p_kind text)
returns text language sql immutable set search_path = pg_catalog as $$
  select case p_kind
    when 'huge_unit_value' then 'stock_value_high'
    when 'STOCK_VALUE_EXTREME' then 'stock_value_high'
    when 'unit_price_suspect' then 'unit_price_abnormal'
    when 'UNIT_PRICE_ANOMALY_G_ML' then 'unit_price_abnormal'
    when 'negative_stock' then 'negative_stock'
    when 'NEGATIVE_STOCK_EXTREME' then 'negative_stock'
    when 'QTY_EXTREME_KG_L' then 'qty_extreme'
    when 'sold_without_recipe' then 'sold_without_recipe'
    when 'receipt_imbalance' then 'receipt_imbalance'
    when 'RECEIPT_TOTAL_DEVIATION' then 'receipt_imbalance'
    when 'CONSUMPTION_VARIANCE' then 'consumption_variance'
    else 'other'
  end;
$$;

-- ---- the board RPC ------------------------------------------------------------------------------
create or replace function analytics.dq_items(p_severity text default null)
returns jsonb language plpgsql stable security definer
set search_path = analytics, sync_ops, ordering, public as $$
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

  -- the visible rows (respect the severity filter, sort by impact desc, cap at 500)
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
             v.unit, v.qty, v.last_price, round(v.value) as book_value, ml.warehouse_name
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
          'unit_price', case when analytics.dq_canonical(r.kind)='unit_price_abnormal'
                             then coalesce((r.detail->>'fifo_unit_cost')::numeric,(r.detail->>'avg_unit_cost')::numeric,
                                           (r.detail->>'last_unit_cost')::numeric,(r.detail->>'unit_price_net')::numeric,
                                           (r.detail->>'last_price')::numeric, r.last_price) else null end,
          'price_unit', case when analytics.dq_canonical(r.kind)='unit_price_abnormal'
                             then coalesce(r.detail->>'unit_code', r.unit) else null end,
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
             max(k.unit) unit, max(k.qty) qty, max(k.last_price) unit_price, max(k.book_value) book_value,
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
      coalesce(g.book_value, g.product_price, abs(g.qty * g.unit_price)) as sort_impact,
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

-- ---- grants: authenticated only; anon gets nothing (same posture as every analytics RPC) --------
revoke all on function analytics.dq_items(text) from public;
revoke all on function analytics.dq_canonical(text) from public;
grant execute on function analytics.dq_items(text) to authenticated;

-- reload PostgREST schema cache so the new RPC is reachable immediately
notify pgrst, 'reload schema';
