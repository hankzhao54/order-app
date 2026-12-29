import { describe, expect, it } from 'vitest'
import type { PriceAlert, PriceOutlier } from '@/lib/analytics'
import { ANALYTICS_DICTS } from './labels'
import {
  filterPriceAlerts,
  formatOutlierRatio,
  formatPriceUnit,
  formatSignedHuf,
  formatSignedPct,
  formatStdUnit,
  formatSupplierLabel,
  formatUnitAmount,
  summarizePriceAlerts,
} from './priceAlerts'

const sampleAlerts: PriceAlert[] = [
  {
    ingredient_name: 'Chinkiang Ecet',
    std_unit: '550ml',
    baseline_price: 340.86,
    last_price: 581.68,
    pct_change: 70.7,
    est_cost_impact: 75136,
    spend90: 134016,
    qty90: 312,
    last_at: '2026-12-14',
    prior_days: 3,
    last_supplier: 'Panasia',
    baseline_supplier: 'Liroy',
    supplier_changed: true,
    severity: 'P1',
  },
  {
    ingredient_name: 'Kacsacomb',
    std_unit: 'kg',
    baseline_price: 2450,
    last_price: 2990,
    pct_change: 22.0,
    est_cost_impact: 292669,
    spend90: 1471604,
    qty90: 541.98,
    last_at: '2026-12-28',
    prior_days: 3,
    last_supplier: 'Yoda-Jonny Kft.',
    baseline_supplier: 'Yoda-Jonny Kft.',
    supplier_changed: false,
    severity: 'P1',
  },
  {
    ingredient_name: 'Csirkefarhát',
    std_unit: 'kg',
    baseline_price: 400,
    last_price: 450,
    pct_change: 12.5,
    est_cost_impact: 46679,
    spend90: 392613,
    qty90: 933.57,
    last_at: '2026-12-22',
    prior_days: 27,
    last_supplier: 'Yoda-Jonny Kft.',
    baseline_supplier: 'Yoda-Jonny Kft.',
    supplier_changed: false,
    severity: 'P2',
  },
]

const sampleOutliers: PriceOutlier[] = [
  {
    doc_id: 1001,
    ingredient_name: 'Fritu Olaj',
    std_unit: '10liter olaj',
    raw_unit_name: '10liter olaj',
    purchase_date: '2026-12-23',
    warehouse_id: 7,
    warehouse_name: 'TiKk Raktár',
    supplier_name: 'Fusion Kft.',
    qty: 8,
    norm_qty: 8,
    unit_price_net: 8300,
    norm_price: 8300,
    median_price: 830,
    ratio: 10.0,
    line_total_net: 66400,
  },
]

describe('unit & number formatting', () => {
  it('formats standardized units per language and preserves special pack units', () => {
    expect(formatStdUnit('kg', 'zh')).toBe('kg')
    expect(formatStdUnit('l', 'hu')).toBe('l')
    expect(formatStdUnit('db', 'zh')).toBe('件')
    expect(formatStdUnit('db', 'hu')).toBe('db')
    expect(formatStdUnit('db', 'en')).toBe('pcs')
    expect(formatStdUnit('550ml', 'zh')).toBe('550ml')
    expect(formatPriceUnit('kg', 'zh')).toBe('Ft/kg')
    expect(formatPriceUnit('db', 'zh')).toBe('Ft/件')
    expect(formatPriceUnit('2,27kg', 'en')).toBe('Ft/2,27kg')
  })

  it('formats unit amounts, signed percentages, HUF deltas, and outlier ratios per language', () => {
    expect(formatUnitAmount(2450, 'zh')).toBe('2\u00A0450')
    expect(formatUnitAmount(26.23, 'zh')).toBe('26.2')
    expect(formatUnitAmount(26.23, 'en')).toBe('26.2')
    expect(formatUnitAmount(26.23, 'hu')).toBe('26,2')
    expect(formatSignedPct(22, 'zh')).toBe('+22.0%')
    expect(formatSignedPct(22, 'hu')).toBe('+22,0%')
    expect(formatSignedPct(null, 'zh')).toBe('—')
    expect(formatSignedHuf(292669, 'zh')).toBe('+292\u00A0669\u00A0Ft')
    expect(formatSignedHuf(-500, 'zh')).toBe('−500\u00A0Ft')
    expect(formatOutlierRatio(10, 'zh')).toBe('10.0×')
    expect(formatOutlierRatio(10, 'hu')).toBe('10,0×')
    expect(formatOutlierRatio(0.16, 'zh')).toBe('0.16×')
    expect(formatOutlierRatio(1056.43, 'zh')).toBe('1\u00A0056×')
    expect(formatOutlierRatio(0.0006, 'zh')).toBe('<0.01×')
    expect(formatOutlierRatio(0.0006, 'hu')).toBe('<0,01×')
  })
})

describe('filtering, sorting, and summarizing alerts', () => {
  it('always ranks by est_cost_impact DESC and filters same vs switch accurately', () => {
    const all = filterPriceAlerts(sampleAlerts, 'all')
    expect(all.map(a => a.ingredient_name)).toEqual(['Kacsacomb', 'Chinkiang Ecet', 'Csirkefarhát'])

    const same = filterPriceAlerts(sampleAlerts, 'same')
    expect(same.map(a => a.ingredient_name)).toEqual(['Kacsacomb', 'Csirkefarhát'])

    const sw = filterPriceAlerts(sampleAlerts, 'switch')
    expect(sw.map(a => a.ingredient_name)).toEqual(['Chinkiang Ecet'])
  })

  it('formats supplier label with old -> new only when supplier changed and handles missing supplier', () => {
    expect(formatSupplierLabel(sampleAlerts[0], 'zh')).toBe('Liroy → Panasia')
    expect(formatSupplierLabel(sampleAlerts[1], 'zh')).toBe('Yoda-Jonny Kft.')
    expect(formatSupplierLabel({ supplier_changed: false, baseline_supplier: null, last_supplier: null }, 'zh')).toBe('未填供应商')
    expect(formatSupplierLabel({ supplier_changed: false, baseline_supplier: null, last_supplier: '—' }, 'hu')).toBe('Beszállító nincs megadva')
    expect(formatSupplierLabel({ supplier_changed: false, baseline_supplier: null, last_supplier: '' }, 'en')).toBe('Supplier not specified')
  })

  it('summarizes counts and extra spend correctly', () => {
    const s = summarizePriceAlerts(sampleAlerts, sampleOutliers)
    expect(s.total).toBe(3)
    expect(s.sameCount).toBe(2)
    expect(s.switchCount).toBe(1)
    expect(s.outlierCount).toBe(1)
    expect(s.totalExtraCost).toBe(292669 + 75136 + 46679)
    expect(s.sameSupplierExtraCost).toBe(292669 + 46679)
  })

  it('exposes trilingual per-supplier impact methodology note and breakdown labels', () => {
    for (const lang of ['zh', 'hu', 'en'] as const) {
      expect(ANALYTICS_DICTS[lang].psImpactSub).toBeTruthy()
      expect(ANALYTICS_DICTS[lang].psBlankSupplier).toBeTruthy()
      expect(ANALYTICS_DICTS[lang].psBlankNote).toBeTruthy()
      expect(ANALYTICS_DICTS[lang].psUncounted).toBeTruthy()
    }
    expect(ANALYTICS_DICTS.zh.psImpactSub).toBe('按各供应商自己的进货量估算')
  })
})
