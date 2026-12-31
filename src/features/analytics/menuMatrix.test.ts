import { describe, expect, it } from 'vitest'
import type { CoPairRow, MenuMatrixItem, MenuReconciliation, MenuUnverifiedItem } from '@/lib/analytics'
import {
  QUADRANT_SYMBOL,
  attachBarWidthPct,
  computeScatterLayout,
  findOverlappingPoints,
  reconciliationRegularSum,
  sortCoPairs,
  sumMatrixRows,
  sumUnverifiedRows,
} from './menuMatrix'

function mkItem(overrides: Partial<MenuMatrixItem>): MenuMatrixItem {
  return {
    item_key: '1:test',
    restaurant_id: 1,
    store_name: '101 Tigris',
    display_name: 'Test Dish',
    major_group: 'mains',
    category: 'Étel - Leves',
    ntak_category: 'Étel - Leves',
    qty: 100,
    sold_days: 40,
    first_sold_date: '2026-10-01',
    last_sold_date: '2026-12-29',
    is_insufficient: false,
    quadrant: 'star',
    revenue: 400000,
    revenue_net: 400000,
    revenue_gross: 420000,
    avg_net_price: 4000,
    avg_gross_price: 4200,
    list_net_price: 4000,
    unit_cost_net: 800,
    unit_margin_net: 3200,
    margin_pct: 80,
    total_margin_net: 320000,
    cost_ratio_list_pct: 20,
    variant_count: 1,
    has_channel_cost_spread: false,
    variants: [],
    ...overrides,
  }
}

describe('menuMatrix helpers', () => {
  it('assigns distinct non-color symbols to every quadrant', () => {
    const syms = new Set(Object.values(QUADRANT_SYMBOL))
    expect(syms.size).toBe(5)
  })

  it('places scatter labels without overlapping even with densely clustered points', () => {
    const clustered = Array.from({ length: 20 }, (_, idx) =>
      mkItem({
        item_key: `1:d${idx}`,
        display_name: `Dish Long Name #${idx}`,
        qty: 100 + (idx % 3) * 2,
        unit_margin_net: 2500 + (idx % 2) * 20,
        revenue: 1_000_000 - idx * 30_000,
      }),
    )
    const layout = computeScatterLayout(clustered, 100, 2500, { maxLabels: 12 })
    expect(layout.points).toHaveLength(20)
    const labeled = layout.points.filter(p => p.showLabel)
    expect(labeled.length).toBeGreaterThan(0)
    expect(labeled.length).toBeLessThanOrEqual(12)
    // Verify no two shown labels sit at identical coordinates
    for (let i = 0; i < labeled.length; i++) {
      for (let j = i + 1; j < labeled.length; j++) {
        const dx = Math.abs(labeled[i].labelX - labeled[j].labelX)
        const dy = Math.abs(labeled[i].labelY - labeled[j].labelY)
        expect(dx > 5 || dy > 5).toBe(true)
      }
    }
  })

  it('sums matrix and unverified rows exactly for table footers', () => {
    const rows = [
      mkItem({ qty: 10, revenue: 50000, revenue_net: 50000, total_margin_net: 40000 }),
      mkItem({ qty: 25, revenue: 125000, revenue_net: 125000, total_margin_net: 90000 }),
    ]
    expect(sumMatrixRows(rows)).toEqual({
      qty: 35,
      revenue: 175000,
      revenueNet: 175000,
      totalMarginNet: 130000,
    })

    const unv: MenuUnverifiedItem[] = [
      {
        item_key: '1:a', restaurant_id: 1, store_name: '101 Tigris', display_name: '!DC Menu',
        major_group: 'mains', category: 'Dining City', ntak_category: 'Étel - Ételcsomag',
        reason: 'set_menu', qty: 100, sold_days: 20, revenue: 500000, revenue_net: 500000,
        revenue_gross: 525000, revenue_share_pct: 5.5, list_net_price: 5000, unit_cost_net: 0,
        cost_ratio_list_pct: null, unit_margin_net: null, margin_pct: null, variant_count: 1, variants: [],
      },
      {
        item_key: '1:b', restaurant_id: 1, store_name: '101 Tigris', display_name: 'Zero Dish',
        major_group: 'mains', category: 'Étel', ntak_category: 'Étel - Főétel',
        reason: 'zero_cost', qty: 50, sold_days: 15, revenue: 200000, revenue_net: 200000,
        revenue_gross: 210000, revenue_share_pct: 2.2, list_net_price: 4000, unit_cost_net: 0,
        cost_ratio_list_pct: null, unit_margin_net: null, margin_pct: null, variant_count: 1, variants: [],
      },
    ]
    const s = sumUnverifiedRows(unv)
    expect(s.qty).toBe(150)
    expect(s.revenue).toBe(700000)
    expect(s.revenueSharePct).toBeCloseTo(7.7, 5)
  })

  it('reconciles regular revenue waterfall with zero discrepancy', () => {
    const rec: MenuReconciliation = {
      overview_total: 1_000_000,
      internal_tabs: 50_000,
      regular_total: 950_000,
      verified_dishes: 600_000,
      unverified_dishes: 250_000,
      service_fee: 60_000,
      pos_tips: 15_000,
      packaging_deposit: 10_000,
      merch_voucher_other: 14_000,
      unallocated_discount: 0,
      rounding_and_unparsed: 1_000,
      raw_dish_gross_before_discount: 900_000,
      allocated_dish_discount: -30_000,
      overview_receipts: 100,
      internal_receipts: 5,
      regular_receipts: 95,
    }
    expect(reconciliationRegularSum(rec)).toBe(rec.regular_total)
    expect(rec.regular_total + rec.internal_tabs).toBe(rec.overview_total)
  })

  it('suppresses bar fill for low-sample attach rates so tiny samples never render full bars', () => {
    expect(attachBarWidthPct(100, true)).toBe(0)
    expect(attachBarWidthPct(74.4, false)).toBe(74.4)
    expect(attachBarWidthPct(null, false)).toBe(0)
  })

  it('sorts co-occurring pairs by co_receipts or lift cleanly', () => {
    const pairs: CoPairRow[] = [
      {
        item_a: 'A', item_b: 'B', group_a: 'mains', group_b: 'drinks',
        co_receipts: 200, cnt_a: 1000, cnt_b: 800, eligible_receipts: 5000,
        support_pct: 4.0, conf_a_to_b_pct: 20, conf_b_to_a_pct: 25, lift: 1.25, stores: ['101 Tigris'],
      },
      {
        item_a: 'C', item_b: 'D', group_a: 'sides_desserts', group_b: 'sides_desserts',
        co_receipts: 120, cnt_a: 300, cnt_b: 250, eligible_receipts: 5000,
        support_pct: 2.4, conf_a_to_b_pct: 40, conf_b_to_a_pct: 48, lift: 8.0, stores: ['101 Bistro'],
      },
    ]
    expect(sortCoPairs(pairs, 'co_receipts')[0].item_a).toBe('A')
    expect(sortCoPairs(pairs, 'lift')[0].item_a).toBe('C')
  })

  it('plots relative-mode scatter at 1.0x store-median crosshairs and groups overlapping points', () => {
    const items = [
      mkItem({
        item_key: '3:a', restaurant_id: 3, store_name: '101 Bistro', display_name: 'Big Star',
        qty: 600, unit_margin_net: 3000, store_median_qty: 300, store_median_unit_margin: 2000,
        rel_qty: 2.0, rel_unit_margin: 1.5, revenue: 1_800_000, quadrant: 'star',
      }),
      mkItem({
        item_key: '1:b', restaurant_id: 1, store_name: '101 Tigris', display_name: 'Small Star Same Spot',
        qty: 400, unit_margin_net: 2400, store_median_qty: 200, store_median_unit_margin: 1600,
        rel_qty: 2.0, rel_unit_margin: 1.5, revenue: 500_000, quadrant: 'star',
      }),
      mkItem({
        item_key: '1:c', restaurant_id: 1, store_name: '101 Tigris', display_name: 'Low Vol',
        qty: 80, unit_margin_net: 800, store_median_qty: 200, store_median_unit_margin: 1600,
        rel_qty: 0.4, rel_unit_margin: 0.5, revenue: 120_000, quadrant: 'dog',
      }),
    ]
    const layout = computeScatterLayout(items, null, null, { mode: 'relative' })
    expect(layout.mode).toBe('relative')
    expect(layout.medianX).not.toBeNull()
    expect(layout.medianY).not.toBeNull()
    // Stars sit strictly top-right of 1.0x crosshair; lower-vol sits strictly bottom-left
    const starPt = layout.points.find(p => p.item.item_key === '3:a')!
    const lowPt = layout.points.find(p => p.item.item_key === '1:c')!
    expect(starPt.cx).toBeGreaterThan(layout.medianX!)
    expect(starPt.cy).toBeLessThan(layout.medianY!)
    expect(lowPt.cx).toBeLessThan(layout.medianX!)
    expect(lowPt.cy).toBeGreaterThan(layout.medianY!)
    // Overlapping stars at identical relative coordinates are grouped for individual selection
    const cluster = findOverlappingPoints(layout.points, starPt)
    expect(cluster.map(c => c.item_key)).toEqual(['3:a', '1:b'])
    expect(findOverlappingPoints(layout.points, lowPt).map(c => c.item_key)).toEqual(['1:c'])
  })
})
