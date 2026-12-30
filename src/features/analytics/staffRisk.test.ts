import { describe, expect, it } from 'vitest'
import type { StaffRiskHourRow, StaffRiskInternalBucket, StaffRiskRow } from '@/lib/analytics'
import {
  analyzeHourlyRisk,
  computeReconciliation,
  formatHourLabel,
  internalCategoryLabelKey,
  sortStaffRows,
} from './staffRisk'

function makeRow(over: Partial<StaffRiskRow>): StaffRiskRow {
  return {
    restaurant_id: 3,
    restaurant_name: '101 Bistro',
    staff_name: 'Alice',
    is_shared_account: false,
    low_sample: false,
    receipts: 120,
    revenue: 1_200_000,
    revenue_gross: 1_400_000,
    guests: 240,
    receipts_with_guests: 120,
    avg_per_guest: 5000,
    storno_count: 1,
    storno_paired: 1,
    storno_unpaired: 0,
    storno_amount: 10_000,
    storno_rate: 0.83,
    discount_count: 6,
    discount_amount: 25_000,
    discount_rate: 1.75,
    large_discount_count: 1,
    comp_count: 0,
    comp_amount: 0,
    points_count: 0,
    points_amount: 0,
    staff_meal_count: 0,
    staff_meal_amount: 0,
    other_internal_count: 0,
    other_internal_amount: 0,
    tip_count: 10,
    tip_amount: 20_000,
    tip_rate: 1.43,
    service_fee_amount: 120_000,
    ...over,
  }
}

describe('sortStaffRows', () => {
  it('places individual staff before shared POS accounts and deprioritizes low-sample rows on rate columns', () => {
    const rows: StaffRiskRow[] = [
      makeRow({ staff_name: 'Cashier POS', is_shared_account: true, low_sample: false, storno_rate: 4.5, revenue: 5_000_000 }),
      makeRow({ staff_name: 'Bob', is_shared_account: false, low_sample: true, receipts: 4, storno_rate: 25.0, revenue: 50_000 }),
      makeRow({ staff_name: 'Alice', is_shared_account: false, low_sample: false, receipts: 150, storno_rate: 1.2, revenue: 2_000_000 }),
      makeRow({ staff_name: 'Clara', is_shared_account: false, low_sample: false, receipts: 100, storno_rate: 2.4, revenue: 1_500_000 }),
    ]

    const byStornoRate = sortStaffRows(rows, 'storno_rate', 'desc')
    expect(byStornoRate.map(r => r.staff_name)).toEqual([
      'Clara',       // highest storno_rate among sufficient-sample individuals
      'Alice',       // next sufficient-sample individual
      'Bob',         // low_sample individual pushed below sufficient-sample individuals
      'Cashier POS', // shared POS account separated after individuals
    ])
  })

  it('sorts shared POS accounts by requested column while still keeping low-sample shared accounts below sufficient-sample ones', () => {
    const rows: StaffRiskRow[] = [
      makeRow({ staff_name: 'POS-Small', is_shared_account: true, low_sample: true, receipts: 5, discount_rate: 15.0 }),
      makeRow({ staff_name: 'POS-A', is_shared_account: true, low_sample: false, receipts: 500, discount_rate: 2.1 }),
      makeRow({ staff_name: 'POS-B', is_shared_account: true, low_sample: false, receipts: 300, discount_rate: 3.8 }),
    ]

    const sorted = sortStaffRows(rows, 'discount_rate', 'desc')
    expect(sorted.map(r => r.staff_name)).toEqual(['POS-B', 'POS-A', 'POS-Small'])
  })

  it('handles null avg_per_guest cleanly when sorting', () => {
    const rows: StaffRiskRow[] = [
      makeRow({ staff_name: 'Alice', avg_per_guest: null }),
      makeRow({ staff_name: 'Bob', avg_per_guest: 6200 }),
    ]
    expect(sortStaffRows(rows, 'avg_per_guest', 'desc').map(r => r.staff_name)).toEqual(['Bob', 'Alice'])
  })
})

describe('analyzeHourlyRisk', () => {
  it('picks peak storno rate from sufficient-sample hours and computes late closing share (>= 21:00)', () => {
    const hours: StaffRiskHourRow[] = [
      {
        hour: 10, receipts: 2, storno_count: 1, storno_amount: 5000, storno_rate: 33.33,
        discount_count: 0, large_discount_count: 0, discount_amount: 0, discount_rate: 0,
        discount_value_rate: 0, low_sample: true,
      },
      {
        hour: 13, receipts: 500, storno_count: 3, storno_amount: 30_000, storno_rate: 0.60,
        discount_count: 40, large_discount_count: 1, discount_amount: 100_000, discount_rate: 8.0,
        discount_value_rate: 1.5, low_sample: false,
      },
      {
        hour: 22, receipts: 180, storno_count: 4, storno_amount: 80_000, storno_rate: 2.17,
        discount_count: 18, large_discount_count: 4, discount_amount: 400_000, discount_rate: 10.0,
        discount_value_rate: 12.0, low_sample: false,
      },
    ]

    const diag = analyzeHourlyRisk(hours)
    expect(diag.peakStornoHour?.hour).toBe(22)
    expect(diag.peakDiscountRateHour?.hour).toBe(22)
    expect(diag.peakDiscountAmtHour?.hour).toBe(22)
    // Axis scales from sufficient-sample hours only (2.17, not low-sample 33.33)
    expect(diag.maxStornoRate).toBe(2.17)
    // Late hours (>=21): 4 / (1+3+4) = 50% of stornos, 400k / 500k = 80% of discount amount
    expect(diag.lateClosingShareStorno).toBe(50)
    expect(diag.lateClosingShareDiscountAmt).toBe(80)
  })
})

describe('computeReconciliation', () => {
  it('sums every additive column (receipts, revenue, discounts, internal waived, tips) to exact grand totals', () => {
    const staff: StaffRiskRow[] = [
      makeRow({
        staff_name: 'Alice', is_shared_account: false, receipts: 10, revenue: 100_000,
        discount_amount: 12_000, tip_amount: 5_000, comp_amount: 30_000, points_amount: 0, staff_meal_amount: 0,
      }),
      makeRow({
        staff_name: 'POS-1', is_shared_account: true, receipts: 40, revenue: 400_000,
        discount_amount: 25_000, tip_amount: 15_000, comp_amount: 0, points_amount: 8_000, staff_meal_amount: 0,
      }),
    ]
    const internal: StaffRiskInternalBucket[] = [
      { category: 'comp_repi', receipts: 3, revenue: 5_000, revenue_gross: 5_000, discount_amount: 30_000, face_value: 35_000, storno_count: 0 },
      { category: 'points_pont', receipts: 2, revenue: 10_000, revenue_gross: 10_000, discount_amount: 8_000, face_value: 18_000, storno_count: 0 },
      { category: 'personal_tab', receipts: 1, revenue: 2_000, revenue_gross: 2_000, discount_amount: 11_000, face_value: 13_000, storno_count: 0 },
    ]
    const rec = computeReconciliation(staff, internal)
    expect(rec.individualReceipts).toBe(10)
    expect(rec.sharedReceipts).toBe(40)
    expect(rec.internalReceipts).toBe(6)
    expect(rec.grandReceipts).toBe(56)
    expect(rec.grandRevenue).toBe(517_000)
    expect(rec.regularDiscount).toBe(37_000)
    expect(rec.regularTip).toBe(20_000)
    expect(rec.staffAttributedInternalWaived + rec.otherInternalWaived).toBe(rec.internalDiscount)
    expect(rec.internalDiscount).toBe(49_000)
  })

  it('formats hours and maps internal categories', () => {
    expect(formatHourLabel(9)).toBe('09:00')
    expect(formatHourLabel(22)).toBe('22:00')
    expect(internalCategoryLabelKey('comp_repi')).toBe('srCatComp')
    expect(internalCategoryLabelKey('staff_meal')).toBe('srCatStaffMeal')
  })
})
