import { describe, expect, it } from 'vitest'
import type { DqRow, ValuationGuardrails } from '@/lib/analytics'
import { useL } from './labels'
import { canonicalDqKind, dedupDqRows, guardrailsReconcile, shareOfBookPct } from './valuationGuardrails'

describe('valuation guardrails — DQ canonical folding & de-duplication', () => {
  it('folds dual-source ETL and rebuild DQ codes identically to PR #18 (020)', () => {
    expect(canonicalDqKind('huge_unit_value')).toBe('stock_value_high')
    expect(canonicalDqKind('STOCK_VALUE_EXTREME')).toBe('stock_value_high')
    expect(canonicalDqKind('unit_price_suspect')).toBe('unit_price_abnormal')
    expect(canonicalDqKind('UNIT_PRICE_ANOMALY_G_ML')).toBe('unit_price_abnormal')
    expect(canonicalDqKind('negative_stock')).toBe('negative_stock')
    expect(canonicalDqKind('NEGATIVE_STOCK_EXTREME')).toBe('negative_stock')
    expect(canonicalDqKind('receipt_imbalance')).toBe('receipt_imbalance')
    expect(canonicalDqKind('RECEIPT_TOTAL_DEVIATION')).toBe('receipt_imbalance')
    expect(canonicalDqKind('unknown_future_code')).toBe('other')
  })

  it('de-duplicates huge_unit_value and STOCK_VALUE_EXTREME for the same (warehouse, material)', () => {
    const raw: DqRow[] = [
      {
        severity: 'P0',
        kind: 'huge_unit_value',
        entity_type: 'stock_level',
        label: 'Száz napos tojás paszta_TI',
        warehouse_id: 7,
        restaurant_id: null,
        value: 487242057,
        detail: { fs_ingredient_id: 1094, unit: 'g', qty: 134300 },
        business_date: null,
      },
      {
        severity: 'P0',
        kind: 'STOCK_VALUE_EXTREME',
        entity_type: 'fruitsys.stock_levels',
        label: 'Single-item stock value 487242057 Ft exceeds 2000000 Ft threshold',
        warehouse_id: 7,
        restaurant_id: null,
        value: 0,
        detail: { fs_ingredient_id: 1094, fs_warehouse_id: 7 },
        business_date: null,
      },
      {
        severity: 'P0',
        kind: 'UNIT_PRICE_ANOMALY_G_ML',
        entity_type: 'fruitsys.stock_levels',
        label: 'Snapshot fifo_unit_cost=3628.01 Ft/g exceeds 50 Ft threshold',
        warehouse_id: 7,
        restaurant_id: null,
        value: 0,
        detail: { fs_ingredient_id: 1094, fs_warehouse_id: 7 },
        business_date: null,
      },
      // Same material in a DIFFERENT warehouse stays separate
      {
        severity: 'P0',
        kind: 'huge_unit_value',
        entity_type: 'stock_level',
        label: 'Száz napos tojás paszta_TI',
        warehouse_id: 2,
        restaurant_id: null,
        value: 5000000,
        detail: { fs_ingredient_id: 1094 },
        business_date: null,
      },
    ]

    const res = dedupDqRows(raw)
    expect(res.rawCount).toBe(4)
    expect(res.dedupCount).toBe(2)
    expect(res.counts).toEqual({ P0: 2, P1: 0, P2: 0 })

    const wh7 = res.rows.find(r => r.warehouse_id === 7)!
    expect(wh7.label).toBe('Száz napos tojás paszta_TI')
    expect(wh7.value).toBe(487242057)
    expect(wh7.merged_count).toBe(3)
    expect(wh7.all_kinds).toEqual(['stock_value_high', 'unit_price_abnormal'])
  })

  it('keeps highest severity when merging flags of different severities', () => {
    const raw: DqRow[] = [
      {
        severity: 'P1',
        kind: 'unit_price_suspect',
        entity_type: 'stock_level',
        label: 'Tejföl',
        warehouse_id: 7,
        restaurant_id: null,
        value: 380,
        detail: { fs_ingredient_id: 12 },
        business_date: null,
      },
      {
        severity: 'P0',
        kind: 'STOCK_VALUE_EXTREME',
        entity_type: 'fruitsys.stock_levels',
        label: 'Single-item stock value exceeds threshold',
        warehouse_id: 7,
        restaurant_id: null,
        value: 2007190,
        detail: { fs_ingredient_id: 12 },
        business_date: null,
      },
    ]
    const res = dedupDqRows(raw)
    expect(res.dedupCount).toBe(1)
    expect(res.rows[0].severity).toBe('P0')
    expect(res.rows[0].label).toBe('Tejföl')
  })
})

describe('valuation guardrails — reconciliation & percentages', () => {
  const sample: ValuationGuardrails = {
    snapshot_date: '2026-12-29',
    unverified: true,
    daily_deduction: {
      last_fogyas_date: '2025-07-01',
      active: false,
      planned_replacement: 'order_app_recipe_stocktake',
    },
    book_total: 1596268469,
    total_lines: 1921,
    positive_lines: 1302,
    layer1_ab: {
      rule_a_lines: 25,
      rule_a_positive_lines: 17,
      rule_a_value: 764330781,
      rule_b_lines: 15,
      rule_b_positive_lines: 15,
      rule_b_value: 255914743,
      isolated_lines: 40,
      isolated_positive_lines: 32,
      isolated_value: 1020245524,
      estimated_value: 576022945,
    },
    layer2_c: {
      rule_c_total_lines: 1245,
      rule_c_total_value: 1590904945,
      additional_lines: 1214,
      additional_value: 570660165,
      total_abc_isolated_lines: 1254,
      total_abc_isolated_value: 1590905689,
      estimated_after_abc: 5362780,
    },
    dq_dedup: {
      raw_flags: 1153,
      dedup_items: 798,
      extreme_value_raw: 100,
      extreme_value_dedup: 50,
      unit_price_raw: 31,
      unit_price_dedup: 31,
      counts: { P0: 74, P1: 352, P2: 372 },
    },
    by_warehouse: [],
  }

  it('reconciles both Layer 1 (A+B) and Layer 2 (C) exactly to book_total', () => {
    expect(guardrailsReconcile(sample)).toBe(true)
    expect(shareOfBookPct(sample.layer1_ab.isolated_value, sample.book_total)).toBe(63.9)
    expect(shareOfBookPct(sample.layer2_c.additional_value, sample.book_total)).toBe(35.7)
    expect(shareOfBookPct(100, 0)).toBeNull()
  })

  it('detects arithmetic mismatch if server totals fail to reconcile', () => {
    const broken: ValuationGuardrails = {
      ...sample,
      layer1_ab: { ...sample.layer1_ab, estimated_value: sample.layer1_ab.estimated_value + 100 },
    }
    expect(guardrailsReconcile(broken)).toBe(false)
  })
})

describe('valuation guardrails — trilingual i18n coverage & wording guardrails', () => {
  const keys = [
    'stockValue', 'vgBannerTitle', 'vgBannerBody', 'vgBannerBodyNoDate', 'vgUnverifiedHint',
    'vgBookCard', 'vgEstAbCard', 'vgEstAbSub', 'vgEstAbcCard', 'vgEstAbcSub', 'vgLayerExplain',
    'vgRuleA', 'vgRuleB', 'vgRuleC', 'vgLinesCount', 'vgDqDedupNote', 'vgWhCompare',
    'vgColBook', 'vgColEstAb', 'vgColEstAbc', 'vgColIsoAb', 'vgColIsoC',
    'vgShowAnomalies', 'vgHideAnomalies', 'vgTabAb', 'vgTabA', 'vgTabB', 'vgTabC',
  ]

  it('provides non-empty localized strings in en, hu, and zh for every guardrail key', () => {
    for (const lang of ['en', 'hu', 'zh'] as const) {
      const L = useL(lang)
      for (const k of keys) {
        const val = L(k)
        expect(val, `${lang}.${k}`).toBeTruthy()
        expect(val, `${lang}.${k} should not fall back to key`).not.toBe(k)
      }
    }
  })

  it('explicitly labels book valuation as unverified and daily-deduction replacement as planned', () => {
    expect(useL('zh')('stockValue')).toContain('未核实')
    expect(useL('hu')('stockValue').toLowerCase()).toContain('nem ellenőrzött')
    expect(useL('en')('stockValue').toLowerCase()).toContain('unverified')

    // Replacement must be described as planned (NOT already active)
    expect(useL('zh')('vgBannerBody')).toContain('计划')
    expect(useL('hu')('vgBannerBody')).toContain('tervezett')
    expect(useL('en')('vgBannerBody')).toContain('planned')
  })
})
