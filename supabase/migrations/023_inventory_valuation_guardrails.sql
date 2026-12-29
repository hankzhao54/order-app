-- 023: inventory valuation guardrails (Item 46)
-- ================================================================================================
-- Non-destructive, additive, re-runnable. Touches NOTHING in fruitsys.* source tables, sync_ops.*
-- rows, or any existing migration's functions/views.
--
-- Compatibility with concurrent branches (PR #16 / 018_inactive_inventory, PR #17 / 019, PR #18 /
-- 020_dq_items_readable, PR #19 / 021):
--   * Does NOT overwrite analytics.inventory_overview(boolean) (extended by 018) or
--     analytics.dq_items(text) / analytics.dq_canonical(text) (added by 020) or analytics.dq_list.
--   * Adds dedicated read-only RPCs in schema `analytics`:
--       1. analytics.inventory_valuation_guardrails(p_all boolean default false)
--       2. analytics.inventory_valuation_anomalies(p_all boolean, p_layer text, p_limit int, p_offset int)
--   * Applies cleanly both directly on inventory-v1 (001..017 + 023) AND on top of 018+019+020+021.
--
-- What this provides (analysis/display-layer isolation ONLY — never alters fruitsys.* data):
--   * Explicit unverified-book-valuation metadata + live FruitSys daily sales deduction status
--     (last `fogyas` document date from fruitsys.stock_docs; stops between 2024-09 and 2025-07).
--   * Three anomaly-isolation rules presented in two clear layers so long-term un-deducted normal
--     stock is never conflated with blatant unit-price or batch-entry errors:
--       Layer 1 — Obvious price / batch-entry errors (Rules A + B):
--         - Rule A: g/ml unit (`g`, `gr`, `gramm`, `ml`) with valuation unit price > 50 Ft
--                   (effective value/qty when qty > 0, else fifo_price).
--         - Rule B: single cooking/production batch (`fruitsys.stock_docs.type = 'felfozes'`,
--                   positive output line) whose qty > 40x the historical median for that
--                   (warehouse_id, ingredient_name, unit_name).
--       Layer 2 — Long-term un-deducted accumulation (Rule C):
--         - Rule C: current book qty > 0 AND exceeds the warehouse's last 90-day incoming total
--                   (`bevetelezes` + `atvetelezes` + positive `felfozes`, unit-normalized to the
--                   snapshot base unit). Kept separate from Layer 1 because FruitSys stopped
--                   daily sales deductions 1.5 years ago, so most active SKUs hit Rule C.
--   * Strict per-(warehouse, material) de-duplication of sync_ops.dq_flags (folding dual-source
--     codes such as huge_unit_value <-> STOCK_VALUE_EXTREME and unit_price_suspect <->
--     UNIT_PRICE_ANOMALY_G_ML, aligned with PR #18 / 020_dq_items_readable.sql).
--   * Calibre protection: no margin, food-cost %, or waste RPC reads unverified stock valuation.
--
-- Apply as supabase_admin (single transaction, short lock_timeout):
--   docker exec -e PGOPTIONS="-c lock_timeout=5000" order-app-db \
--     psql -U supabase_admin -d postgres --single-transaction -v ON_ERROR_STOP=1 -f /tmp/023_inventory_valuation_guardrails.sql
-- ================================================================================================

set check_function_bodies = off;
set local lock_timeout = '5s';

-- ------------------------------------------------------------------------------------------------
-- 1. Private unit-conversion helper: normalize stock_doc_lines.qty into the snapshot's base unit
--    for Rule C's 90-day incoming comparison. Safe fallback to raw qty on unrecognized pack labels.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._vg_normalize_doc_qty(
  p_qty       numeric,
  p_doc_unit  text,
  p_snap_unit text
)
returns numeric
language sql
immutable
set search_path = pg_catalog
as $$
  with u as (
    select
      lower(trim(coalesce(p_doc_unit, '')))  as du,
      lower(trim(coalesce(p_snap_unit, ''))) as su
  )
  select case
    when p_qty is null then 0
    when u.du = u.su then p_qty
    -- target: grams
    when u.su in ('g', 'gr', 'gramm') then
      case
        when u.du = 'kg'  then p_qty * 1000
        when u.du = 'dkg' then p_qty * 10
        when u.du ~ '^[0-9]+([.,][0-9]+)?\s*kg$'
          then p_qty * replace(substring(u.du from '^([0-9]+([.,][0-9]+)?)'), ',', '.')::numeric * 1000
        when u.du ~ '^[0-9]+([.,][0-9]+)?\s*g$'
          then p_qty * replace(substring(u.du from '^([0-9]+([.,][0-9]+)?)'), ',', '.')::numeric
        when u.du ~ '^[0-9]+,\s*.*zacsk'
          then p_qty * substring(u.du from '^([0-9]+)')::numeric
        else p_qty
      end
    -- target: milliliters
    when u.su = 'ml' then
      case
        when u.du in ('l', 'liter', 'lt') then p_qty * 1000
        when u.du = 'dl' then p_qty * 100
        when u.du = 'cl' then p_qty * 10
        when u.du ~ '^[0-9]+([.,][0-9]+)?\s*l(iter)?$'
          then p_qty * replace(substring(u.du from '^([0-9]+([.,][0-9]+)?)'), ',', '.')::numeric * 1000
        when u.du ~ '^[0-9]+([.,][0-9]+)?\s*ml$'
          then p_qty * replace(substring(u.du from '^([0-9]+([.,][0-9]+)?)'), ',', '.')::numeric
        else p_qty
      end
    -- target: pieces / portions with numeric pack prefix (e.g. "50 db", "16 adag")
    when u.su = 'db' and u.du ~ '^[0-9]+\s*db$'
      then p_qty * substring(u.du from '^([0-9]+)')::numeric
    when u.su = 'adag' and u.du ~ '^[0-9]+\s*adag$'
      then p_qty * substring(u.du from '^([0-9]+)')::numeric
    else p_qty
  end
  from u;
$$;
revoke all on function analytics._vg_normalize_doc_qty(numeric, text, text) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 2. Private canonical DQ issue-code folder (aligned with 020_dq_items_readable.sql, kept under a
--    private name so 020 and 023 never collide regardless of apply order).
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._vg_dq_canonical(p_kind text)
returns text
language sql
immutable
set search_path = pg_catalog
as $$
  select case p_kind
    when 'huge_unit_value'          then 'stock_value_high'
    when 'STOCK_VALUE_EXTREME'      then 'stock_value_high'
    when 'unit_price_suspect'       then 'unit_price_abnormal'
    when 'UNIT_PRICE_ANOMALY_G_ML'  then 'unit_price_abnormal'
    when 'negative_stock'           then 'negative_stock'
    when 'NEGATIVE_STOCK_EXTREME'   then 'negative_stock'
    when 'QTY_EXTREME_KG_L'         then 'qty_extreme'
    when 'sold_without_recipe'      then 'sold_without_recipe'
    when 'receipt_imbalance'        then 'receipt_imbalance'
    when 'RECEIPT_TOTAL_DEVIATION'  then 'receipt_imbalance'
    when 'CONSUMPTION_VARIANCE'     then 'consumption_variance'
    else 'other'
  end;
$$;
revoke all on function analytics._vg_dq_canonical(text) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 3. Private row-level classifier evaluating Rules A, B, and C over analytics.mv_stock_valuation
--    for a pre-validated warehouse array. Strictly read-only; never mutates any source table.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics._vg_classify_stock(p_wh int[])
returns table (
  warehouse_id         int,
  warehouse_name       text,
  is_external_pos      boolean,
  is_central_kitchen   boolean,
  ingredient_id        int,
  ingredient_name      text,
  group_name           text,
  unit                 text,
  qty                  numeric,
  fifo_price           numeric,
  last_price           numeric,
  valuation_unit_price numeric,
  book_value           numeric,
  hit_a                boolean,
  hit_b                boolean,
  hit_c                boolean,
  batch_max_ratio      numeric,
  incoming_90d         numeric
)
language sql
stable
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
  with snap as (
    select max(snapshot_date) as snap_date
    from analytics.mv_stock_valuation
  ),
  -- Rule B: single cooking/production batch (felfozes, positive output line) > 40x historical
  -- median for the same (warehouse_id, ingredient_name, unit_name). Grouping by unit avoids
  -- false positives when an item was cooked under mixed pack labels (e.g. g vs kg).
  prod_stats as (
    select
      sdl.warehouse_id,
      sdl.ingredient_name,
      lower(trim(coalesce(sdl.unit_name, ''))) as unit_key,
      percentile_cont(0.5) within group (order by sdl.qty) as med_qty,
      max(sdl.qty) as max_qty
    from fruitsys.stock_docs sd
    join fruitsys.stock_doc_lines sdl on sdl.doc_id = sd.id
    where sd.type = 'felfozes'
      and sdl.qty > 0
      and sdl.warehouse_id = any(p_wh)
    group by 1, 2, 3
  ),
  rule_b as (
    select
      warehouse_id,
      ingredient_name,
      max(round((max_qty / nullif(med_qty, 0))::numeric, 1)) as max_ratio
    from prod_stats
    where med_qty > 0
      and max_qty > 40 * med_qty
    group by 1, 2
  ),
  -- Rule C: last 90-day incoming quantity per (warehouse_id, ingredient_name), converted into the
  -- snapshot's base unit. Covers purchases (bevetelezes), incoming transfers (atvetelezes), and
  -- cooking/production outputs (felfozes with qty > 0).
  in90 as (
    select
      v.warehouse_id,
      v.ingredient_name,
      sum(analytics._vg_normalize_doc_qty(sdl.qty, sdl.unit_name, v.unit)) as qty_90d
    from analytics.mv_stock_valuation v
    cross join snap
    join fruitsys.stock_doc_lines sdl
      on sdl.ingredient_name = v.ingredient_name
     and sdl.qty > 0
    join fruitsys.stock_docs sd
      on sd.id = sdl.doc_id
     and sd.type in ('bevetelezes', 'atvetelezes', 'felfozes')
     and coalesce(sdl.warehouse_id, sd.to_warehouse_id) = v.warehouse_id
     and date(timezone('Europe/Budapest', sd.at)) >= snap.snap_date - 90
    where v.warehouse_id = any(p_wh)
    group by 1, 2
  ),
  base as (
    select
      v.warehouse_id,
      ml.warehouse_name,
      coalesce(ml.is_external_pos, false) as is_external_pos,
      coalesce(ml.is_central_kitchen, false) as is_central_kitchen,
      v.ingredient_id,
      v.ingredient_name,
      v.group_name,
      v.unit,
      v.qty,
      v.fifo_price,
      v.last_price,
      round(
        coalesce(
          case when v.qty > 0 then v.value / v.qty end,
          v.fifo_price,
          0
        )::numeric,
        2
      ) as valuation_unit_price,
      round(coalesce(v.value, 0)) as book_value,
      rb.max_ratio as batch_max_ratio,
      round(coalesce(i90.qty_90d, 0)::numeric, 2) as incoming_90d
    from analytics.mv_stock_valuation v
    left join sync_ops.map_locations ml on ml.fruitsys_warehouse_id = v.warehouse_id
    left join rule_b rb
      on rb.warehouse_id = v.warehouse_id
     and rb.ingredient_name = v.ingredient_name
    left join in90 i90
      on i90.warehouse_id = v.warehouse_id
     and i90.ingredient_name = v.ingredient_name
    where v.warehouse_id = any(p_wh)
  )
  select
    b.warehouse_id,
    b.warehouse_name,
    b.is_external_pos,
    b.is_central_kitchen,
    b.ingredient_id,
    b.ingredient_name,
    b.group_name,
    b.unit,
    b.qty,
    b.fifo_price,
    b.last_price,
    b.valuation_unit_price,
    b.book_value,
    coalesce(
      lower(trim(coalesce(b.unit, ''))) in ('g', 'gr', 'gramm', 'ml')
      and b.valuation_unit_price > 50,
      false
    ) as hit_a,
    (b.batch_max_ratio is not null) as hit_b,
    coalesce(b.qty > 0 and b.qty > b.incoming_90d, false) as hit_c,
    b.batch_max_ratio,
    b.incoming_90d
  from base b;
$$;
revoke all on function analytics._vg_classify_stock(int[]) from public, anon, authenticated, service_role;

-- ------------------------------------------------------------------------------------------------
-- 4. Public RPC: analytics.inventory_valuation_guardrails(p_all boolean default false)
--    Returns dual/layered valuation figures (unverified book vs excluding A+B vs excluding A+B+C),
--    per-warehouse comparison, live FruitSys daily-deduction status, and strictly de-duplicated
--    DQ flag counts per (warehouse, material).
--    Role gate: {admin, finance_audit, store_manager} via analytics.scope_warehouses(); anon
--    revoked; p_all=true expands to all 11 warehouses for admin only.
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.inventory_valuation_guardrails(p_all boolean default false)
returns jsonb
language plpgsql
stable
security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_wh         int[];
  v_rest       int[];
  v_date       date;
  v_last_fog   date;
  v_summary    jsonb;
  v_by_wh      jsonb;
  v_dq_dedup   jsonb;
begin
  -- Enforce role gate first (throws 42501 for disallowed roles even when p_all=true).
  v_wh   := analytics.scope_warehouses();
  v_rest := analytics.scope_restaurants();
  if p_all and analytics.is_admin() then
    v_wh := array(select fruitsys_warehouse_id from sync_ops.map_locations);
  end if;

  select max(snapshot_date) into v_date from analytics.mv_stock_valuation;
  select max(date(timezone('Europe/Budapest', at)))
    into v_last_fog
  from fruitsys.stock_docs
  where type = 'fogyas';

  -- Evaluate classification once and derive both overall layered summary and per-warehouse rows.
  with c as materialized (
    select * from analytics._vg_classify_stock(v_wh)
  ),
  per_wh as (
    select
      warehouse_id,
      warehouse_name,
      bool_or(is_external_pos)    as is_external_pos,
      bool_or(is_central_kitchen) as is_central_kitchen,
      count(*) as lines,
      count(*) filter (where qty < 0) as negative_lines,
      coalesce(round(sum(book_value)), 0) as book_value,
      count(*) filter (where hit_a) as rule_a_lines,
      count(*) filter (where hit_b) as rule_b_lines,
      count(*) filter (where hit_a or hit_b) as ab_lines,
      coalesce(round(sum(book_value) filter (where hit_a or hit_b)), 0) as ab_value,
      coalesce(round(sum(book_value) - coalesce(sum(book_value) filter (where hit_a or hit_b), 0)), 0) as est_excl_ab,
      count(*) filter (where hit_c and not (hit_a or hit_b)) as c_only_lines,
      coalesce(round(sum(book_value) filter (where hit_c and not (hit_a or hit_b))), 0) as c_only_value,
      coalesce(round(sum(book_value) - coalesce(sum(book_value) filter (where hit_a or hit_b or hit_c), 0)), 0) as est_excl_abc
    from c
    group by warehouse_id, warehouse_name
  )
  select
    jsonb_build_object(
      'book_total',     coalesce(round(sum(book_value)), 0),
      'total_lines',    count(*),
      'positive_lines', count(*) filter (where book_value > 0),
      'layer1_ab', jsonb_build_object(
        'rule_a_lines',            count(*) filter (where hit_a),
        'rule_a_positive_lines',   count(*) filter (where hit_a and book_value > 0),
        'rule_a_value',            coalesce(round(sum(book_value) filter (where hit_a)), 0),
        'rule_b_lines',            count(*) filter (where hit_b),
        'rule_b_positive_lines',   count(*) filter (where hit_b and book_value > 0),
        'rule_b_value',            coalesce(round(sum(book_value) filter (where hit_b)), 0),
        'isolated_lines',          count(*) filter (where hit_a or hit_b),
        'isolated_positive_lines', count(*) filter (where (hit_a or hit_b) and book_value > 0),
        'isolated_value',          coalesce(round(sum(book_value) filter (where hit_a or hit_b)), 0),
        'estimated_value',         coalesce(round(sum(book_value) - coalesce(sum(book_value) filter (where hit_a or hit_b), 0)), 0)
      ),
      'layer2_c', jsonb_build_object(
        'rule_c_total_lines',       count(*) filter (where hit_c),
        'rule_c_total_value',       coalesce(round(sum(book_value) filter (where hit_c)), 0),
        'additional_lines',         count(*) filter (where hit_c and not (hit_a or hit_b)),
        'additional_value',         coalesce(round(sum(book_value) filter (where hit_c and not (hit_a or hit_b))), 0),
        'total_abc_isolated_lines', count(*) filter (where hit_a or hit_b or hit_c),
        'total_abc_isolated_value', coalesce(round(sum(book_value) filter (where hit_a or hit_b or hit_c)), 0),
        'estimated_after_abc',      coalesce(round(sum(book_value) - coalesce(sum(book_value) filter (where hit_a or hit_b or hit_c), 0)), 0)
      )
    ),
    coalesce((select jsonb_agg(row_to_json(t) order by t.book_value desc, t.warehouse_id) from per_wh t), '[]'::jsonb)
  into v_summary, v_by_wh
  from c;

  -- Strictly de-duplicated DQ flag counts per (warehouse, material) (and product/receipt for
  -- non-material flags), folding dual-source codes identically to PR #18 (020_dq_items_readable).
  with scoped as (
    select
      f.severity,
      f.kind,
      f.entity_type,
      f.entity_ref,
      f.warehouse_id,
      f.restaurant_id,
      f.source,
      case
        when f.entity_type in ('stock_level', 'fruitsys.stock_levels', 'fruitsys.stock_doc_lines') then 'material'
        when f.entity_type = 'product' then 'product'
        else 'receipt'
      end as subj,
      case
        when f.detail ? 'fs_ingredient_id' and (f.detail->>'fs_ingredient_id') ~ '^\d+$'
          then (f.detail->>'fs_ingredient_id')::int
        when f.source = 'fruitsys_etl' and split_part(coalesce(f.entity_ref, ''), ':', 3) ~ '^\d+$'
          then split_part(f.entity_ref, ':', 3)::int
        else null
      end as fs_ing_id
    from sync_ops.dq_flags f
    where (f.warehouse_id is not null and f.warehouse_id = any(v_wh))
       or (f.warehouse_id is null and f.restaurant_id = any(v_rest))
  ),
  resolved as (
    select
      s.*,
      coalesce(
        case when s.source = 'analytics.rebuild' and s.subj = 'material' then s.entity_ref end,
        v.ingredient_name
      ) as mat_name,
      analytics._vg_dq_canonical(s.kind) as canon_code,
      case s.severity when 'P0' then 0 when 'P1' then 1 else 2 end as sev_rank
    from scoped s
    left join analytics.mv_stock_valuation v
      on v.warehouse_id = s.warehouse_id
     and (
       (s.fs_ing_id is not null and v.ingredient_id = s.fs_ing_id)
       or (s.fs_ing_id is null and s.source = 'analytics.rebuild' and v.ingredient_name = s.entity_ref)
     )
  ),
  keyed as (
    select
      r.*,
      case
        when r.subj = 'material'
          then 'm:' || coalesce(r.warehouse_id::text, '?') || ':' || coalesce(r.mat_name, 'ING#' || coalesce(r.fs_ing_id::text, r.entity_ref, '?'))
        when r.subj = 'product'
          then 'p:' || coalesce(r.restaurant_id::text, '') || ':' || coalesce(r.entity_ref, '?')
        else 'r:' || coalesce(r.entity_ref, '?')
      end as gkey
    from resolved r
  ),
  by_group as (
    select gkey, min(sev_rank) as sev_rank
    from keyed
    group by gkey
  ),
  sev_counts as (
    select coalesce(jsonb_object_agg(sev, cnt), '{}'::jsonb) as counts
    from (
      select case sev_rank when 0 then 'P0' when 1 then 'P1' else 'P2' end as sev, count(*) as cnt
      from by_group
      group by 1
    ) x
  )
  select jsonb_build_object(
    'raw_flags',           (select count(*) from keyed),
    'dedup_items',         (select count(*) from by_group),
    'extreme_value_raw',   (select count(*) from keyed where canon_code = 'stock_value_high'),
    'extreme_value_dedup', (select count(distinct gkey) from keyed where canon_code = 'stock_value_high'),
    'unit_price_raw',      (select count(*) from keyed where canon_code = 'unit_price_abnormal'),
    'unit_price_dedup',    (select count(distinct gkey) from keyed where canon_code = 'unit_price_abnormal'),
    'counts',              (select counts from sev_counts)
  )
  into v_dq_dedup;

  return jsonb_build_object(
    'snapshot_date', v_date,
    'unverified',    true,
    'daily_deduction', jsonb_build_object(
      'last_fogyas_date', v_last_fog,
      'active',           coalesce(v_last_fog is not null and v_date is not null and (v_date - v_last_fog) <= 7, false),
      'planned_replacement', 'order_app_recipe_stocktake'
    ),
    'book_total',     (v_summary->'book_total'),
    'total_lines',    (v_summary->'total_lines'),
    'positive_lines', (v_summary->'positive_lines'),
    'layer1_ab',      (v_summary->'layer1_ab'),
    'layer2_c',       (v_summary->'layer2_c'),
    'dq_dedup',       v_dq_dedup,
    'by_warehouse',   v_by_wh
  );
end $$;

revoke all on function analytics.inventory_valuation_guardrails(boolean) from public, anon;
grant execute on function analytics.inventory_valuation_guardrails(boolean) to authenticated;

-- ------------------------------------------------------------------------------------------------
-- 5. Public RPC: analytics.inventory_valuation_anomalies(p_all, p_layer, p_limit, p_offset)
--    Paginated detail list behind the reveal toggle so the owner/auditor can inspect every item
--    isolated by Rules A, B, or C without modifying any source data.
--    p_layer: 'ab' (default, Rule A or B) | 'a' | 'b' | 'c' (Rule C only, excl A+B) | 'all' (A|B|C)
-- ------------------------------------------------------------------------------------------------
create or replace function analytics.inventory_valuation_anomalies(
  p_all    boolean default false,
  p_layer  text    default 'ab',
  p_limit  int     default 100,
  p_offset int     default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = analytics, sync_ops, fruitsys, ordering, public
as $$
declare
  v_wh    int[];
  v_layer text := lower(coalesce(p_layer, 'ab'));
  v_lim   int  := greatest(1, least(coalesce(p_limit, 100), 500));
  v_off   int  := greatest(0, coalesce(p_offset, 0));
  v_total int;
  v_val   numeric;
  v_rows  jsonb;
begin
  v_wh := analytics.scope_warehouses();
  if p_all and analytics.is_admin() then
    v_wh := array(select fruitsys_warehouse_id from sync_ops.map_locations);
  end if;

  if v_layer not in ('ab', 'a', 'b', 'c', 'all') then
    v_layer := 'ab';
  end if;

  with filtered as materialized (
    select *
    from analytics._vg_classify_stock(v_wh) c
    where (v_layer = 'ab'  and (c.hit_a or c.hit_b))
       or (v_layer = 'a'   and c.hit_a)
       or (v_layer = 'b'   and c.hit_b)
       or (v_layer = 'c'   and c.hit_c and not (c.hit_a or c.hit_b))
       or (v_layer = 'all' and (c.hit_a or c.hit_b or c.hit_c))
  ),
  paged as (
    select
      f.warehouse_id,
      f.warehouse_name,
      f.ingredient_name,
      f.group_name,
      f.unit,
      f.qty,
      f.valuation_unit_price,
      f.book_value,
      array_remove(array[
        case when f.hit_a then 'A' end,
        case when f.hit_b then 'B' end,
        case when f.hit_c then 'C' end
      ], null) as rules,
      f.batch_max_ratio,
      f.incoming_90d
    from filtered f
    order by abs(f.book_value) desc nulls last, f.warehouse_id, f.ingredient_name
    limit v_lim offset v_off
  )
  select
    (select count(*)::int from filtered),
    (select coalesce(round(sum(book_value)), 0) from filtered),
    coalesce((select jsonb_agg(row_to_json(p)) from paged p), '[]'::jsonb)
  into v_total, v_val, v_rows;

  return jsonb_build_object(
    'layer',       v_layer,
    'total',       v_total,
    'total_value', v_val,
    'limit',       v_lim,
    'offset',      v_off,
    'rows',        v_rows
  );
end $$;

grant usage on schema analytics to authenticated;
revoke usage on schema analytics from anon;

revoke all on function analytics.inventory_valuation_anomalies(boolean, text, int, int) from public, anon;
grant execute on function analytics.inventory_valuation_anomalies(boolean, text, int, int) to authenticated;

-- Reload PostgREST schema cache so the new RPCs are exposed immediately.
notify pgrst, 'reload schema';
