// Pure helpers for Item 46 (inventory valuation guardrails):
// - Dual-source DQ flag de-duplication aligned with PR #18 (020_dq_items_readable.sql) and 023.
// - Arithmetic reconciliation & percentage helpers for layered anomaly isolation (Rules A/B vs C).
import type { DqRow, ValuationGuardrails } from '@/lib/analytics'

const CANONICAL_MAP: Record<string, string> = {
  huge_unit_value: 'stock_value_high',
  STOCK_VALUE_EXTREME: 'stock_value_high',
  unit_price_suspect: 'unit_price_abnormal',
  UNIT_PRICE_ANOMALY_G_ML: 'unit_price_abnormal',
  negative_stock: 'negative_stock',
  NEGATIVE_STOCK_EXTREME: 'negative_stock',
  QTY_EXTREME_KG_L: 'qty_extreme',
  sold_without_recipe: 'sold_without_recipe',
  receipt_imbalance: 'receipt_imbalance',
  RECEIPT_TOTAL_DEVIATION: 'receipt_imbalance',
  CONSUMPTION_VARIANCE: 'consumption_variance',
}

const SEV_RANK: Record<'P0' | 'P1' | 'P2', number> = { P0: 0, P1: 1, P2: 2 }

/** Fold dual-source FruitSys ETL + analytics.rebuild DQ codes to one canonical key. */
export function canonicalDqKind(kind: string): string {
  return CANONICAL_MAP[kind] ?? 'other'
}

export interface DedupDqRow extends DqRow {
  canonical_kind: string
  all_kinds: string[]
  merged_count: number
}

export interface DedupDqResult {
  rawCount: number
  dedupCount: number
  counts: { P0: number; P1: number; P2: number }
  rows: DedupDqRow[]
}

function resolveMaterialKey(r: DqRow): string {
  const isMaterial =
    r.entity_type === 'stock_level' ||
    r.entity_type === 'fruitsys.stock_levels' ||
    r.entity_type === 'fruitsys.stock_doc_lines'

  if (isMaterial) {
    const det = r.detail ?? {}
    const ingId = det.fs_ingredient_id
    const name = (r.label ?? '').trim()
    // Match by warehouse + ingredient name when available (or fallback to ingredient_id)
    const mat = name && !name.includes('exceeds') && !name.includes('Snapshot') && !name.includes('Single-item')
      ? name.toLowerCase()
      : (ingId != null ? `ing#${ingId}` : name.toLowerCase())
    return `m:${r.warehouse_id ?? '?'}:${mat}`
  }
  if (r.entity_type === 'product') {
    return `p:${r.restaurant_id ?? ''}:${(r.label ?? '').trim().toLowerCase()}`
  }
  return `r:${(r.label ?? '').trim().toLowerCase()}`
}

/**
 * De-duplicate raw sync_ops.dq_flags rows (e.g. from legacy analytics.dq_list) per
 * (warehouse, material) — or per product/receipt — so dual-source duplicates such as
 * `huge_unit_value` + `STOCK_VALUE_EXTREME` never double-count or appear twice.
 */
export function dedupDqRows(rows: DqRow[]): DedupDqResult {
  const byKey = new Map<string, DedupDqRow>()
  // Build a lookup from (warehouse_id, ingredient_id) -> resolved ingredient_name if any row carries it
  const idToName = new Map<string, string>()
  for (const r of rows) {
    const det = r.detail ?? {}
    if (r.warehouse_id != null && det.fs_ingredient_id != null && r.label && !r.label.includes('exceeds')) {
      idToName.set(`${r.warehouse_id}:${det.fs_ingredient_id}`, r.label.trim().toLowerCase())
    }
  }

  for (const r of rows) {
    const canon = canonicalDqKind(r.kind)
    let key = resolveMaterialKey(r)
    const det = r.detail ?? {}
    if (r.warehouse_id != null && det.fs_ingredient_id != null) {
      const knownName = idToName.get(`${r.warehouse_id}:${det.fs_ingredient_id}`)
      if (knownName) key = `m:${r.warehouse_id}:${knownName}`
    }

    const existing = byKey.get(key)
    if (!existing) {
      byKey.set(key, {
        ...r,
        canonical_kind: canon,
        all_kinds: [canon],
        merged_count: 1,
      })
      continue
    }

    existing.merged_count += 1
    if (!existing.all_kinds.includes(canon)) {
      existing.all_kinds.push(canon)
    }
    // Keep highest severity (lowest rank)
    if (SEV_RANK[r.severity] < SEV_RANK[existing.severity]) {
      existing.severity = r.severity
    }
    // Prefer a human-readable material name over an English ETL log sentence
    const existingLooksLikeLog = existing.label.includes('exceeds') || existing.label.includes('Snapshot')
    const incomingLooksLikeLog = r.label.includes('exceeds') || r.label.includes('Snapshot')
    if (existingLooksLikeLog && !incomingLooksLikeLog) {
      existing.label = r.label
    }
    // Prefer non-zero / larger numeric impact value (ETL rows often store value=0 while rebuild has book value)
    const curVal = existing.value ?? 0
    const newVal = r.value ?? 0
    if (Math.abs(newVal) > Math.abs(curVal)) {
      existing.value = r.value
      existing.kind = r.kind
      existing.canonical_kind = canon
    }
  }

  const deduped = [...byKey.values()].sort(
    (a, b) => SEV_RANK[a.severity] - SEV_RANK[b.severity] || Math.abs(b.value ?? 0) - Math.abs(a.value ?? 0),
  )
  const counts = { P0: 0, P1: 0, P2: 0 }
  for (const r of deduped) counts[r.severity] += 1

  return {
    rawCount: rows.length,
    dedupCount: deduped.length,
    counts,
    rows: deduped,
  }
}

/** Verify arithmetic invariants of a ValuationGuardrails payload (used in UI guards & tests). */
export function guardrailsReconcile(g: ValuationGuardrails): boolean {
  const l1Ok = Math.round(g.book_total) === Math.round(g.layer1_ab.estimated_value + g.layer1_ab.isolated_value)
  const l2Ok = Math.round(g.layer1_ab.estimated_value) === Math.round(g.layer2_c.estimated_after_abc + g.layer2_c.additional_value)
  return l1Ok && l2Ok
}

/** Compute share of book value rounded to 1 decimal place (safe against 0 / negative book total). */
export function shareOfBookPct(part: number, bookTotal: number): number | null {
  if (!Number.isFinite(bookTotal) || bookTotal <= 0) return null
  return Math.round((part / bookTotal) * 1000) / 10
}
