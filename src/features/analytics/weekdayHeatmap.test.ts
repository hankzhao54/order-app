import { describe, expect, it } from 'vitest'
import type { HeatmapCell, HeatmapMealPeriod } from '@/lib/analytics'
import {
  cellMetricAvg,
  computeHeatLevel,
  findPeakAndTrough,
  formatCompactCell,
  formatFoldedHours,
  formatHourRange,
  sumMealPeriods,
  weekdayLabel,
} from './weekdayHeatmap'

function makeCell(overrides: Partial<HeatmapCell>): HeatmapCell {
  return {
    dow: 1,
    hour: 12,
    open_days: 12,
    has_data: true,
    revenue_total: 1200000,
    revenue_avg: 100000,
    receipts_total: 120,
    receipts_avg: 10,
    guests_total: 360,
    guests_avg: 30,
    avg_check: 10000,
    rev_per_guest: 3333,
    missing_guest_receipts: 0,
    ...overrides,
  }
}

describe('weekdayHeatmap helpers', () => {
  it('returns Monday-first localized weekday labels across zh / hu / en', () => {
    expect([1, 2, 3, 4, 5, 6, 7].map(d => weekdayLabel(d, 'zh'))).toEqual([
      '周一', '周二', '周三', '周四', '周五', '周六', '周日',
    ])
    expect([1, 2, 3, 4, 5, 6, 7].map(d => weekdayLabel(d, 'hu', true))).toEqual([
      'Hét', 'Ked', 'Sze', 'Csü', 'Pén', 'Szo', 'Vas',
    ])
    expect([1, 2, 3, 4, 5, 6, 7].map(d => weekdayLabel(d, 'en'))).toEqual([
      'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun',
    ])
  })

  it('formats folded sparse hours into compact ranges', () => {
    expect(formatFoldedHours([])).toBe('')
    expect(formatFoldedHours([9])).toBe('09:00–10:00')
    expect(formatFoldedHours([0, 1, 2, 9, 10])).toBe('00:00–03:00, 09:00–11:00')
    expect(formatFoldedHours([23, 0])).toBe('00:00–01:00, 23:00–00:00')
    expect(formatHourRange(23)).toBe('23:00–00:00')
  })

  it('formats compact cell values cleanly with localized decimals and no wrapping', () => {
    expect(formatCompactCell(null, 'revenue', 'zh')).toBe('—')
    expect(formatCompactCell(0, 'revenue', 'zh')).toBe('0')
    expect(formatCompactCell(256420, 'revenue', 'zh')).toBe('256k')
    expect(formatCompactCell(42500, 'revenue', 'hu')).toBe('42,5k')
    expect(formatCompactCell(1250000, 'revenue', 'en')).toBe('1.25M')
    expect(formatCompactCell(4.3, 'receipts', 'zh')).toBe('4.3')
    expect(formatCompactCell(4.3, 'receipts', 'hu')).toBe('4,3')
    expect(formatCompactCell(28.6, 'guests', 'en')).toBe('29')
  })

  it('computes 0..5 heat levels cleanly across edge values', () => {
    expect(computeHeatLevel(null, 100)).toBe(0)
    expect(computeHeatLevel(0, 100)).toBe(0)
    expect(computeHeatLevel(10, 100)).toBe(1)
    expect(computeHeatLevel(25, 100)).toBe(2)
    expect(computeHeatLevel(45, 100)).toBe(3)
    expect(computeHeatLevel(70, 100)).toBe(4)
    expect(computeHeatLevel(85, 100)).toBe(5)
  })

  it('identifies peak and trough ignoring no-data weekdays (e.g. Yesterday view)', () => {
    const cells: HeatmapCell[] = [
      makeCell({ dow: 1, hour: 12, revenue_avg: 320000, guests_avg: 95 }),
      makeCell({ dow: 1, hour: 15, revenue_avg: 80000, guests_avg: 22 }),
      makeCell({ dow: 1, hour: 19, revenue_avg: 450000, guests_avg: 130 }),
      makeCell({ dow: 2, hour: 12, open_days: 0, has_data: false, revenue_avg: null, guests_avg: null }),
    ]
    expect(cellMetricAvg(cells[3], 'revenue')).toBeNull()
    const res = findPeakAndTrough(cells, 'revenue')
    expect(res.peak?.hour).toBe(19)
    expect(res.trough?.hour).toBe(15)
    expect(res.maxValue).toBe(450000)
  })

  it('sums all 4 meal periods to match total exactly', () => {
    const periods: HeatmapMealPeriod[] = [
      { period: 'lunch', revenue: 71399984, revenue_share_pct: 34.4, receipts: 7840, receipts_share_pct: 36.3, guests: 20892, guests_share_pct: 35.1, avg_check: 9107, rev_per_guest: 3400, missing_guest_receipts: 90 },
      { period: 'afternoon', revenue: 29633499, revenue_share_pct: 14.3, receipts: 3278, receipts_share_pct: 15.2, guests: 8702, guests_share_pct: 14.6, avg_check: 9040, rev_per_guest: 3390, missing_guest_receipts: 40 },
      { period: 'dinner', revenue: 106707715, revenue_share_pct: 51.4, receipts: 10451, receipts_share_pct: 48.5, guests: 29962, guests_share_pct: 50.3, avg_check: 10210, rev_per_guest: 3550, missing_guest_receipts: 168 },
      { period: 'other', revenue: 0, revenue_share_pct: 0, receipts: 1, receipts_share_pct: 0, guests: 0, guests_share_pct: 0, avg_check: 0, rev_per_guest: null, missing_guest_receipts: 1 },
    ]
    expect(sumMealPeriods(periods)).toEqual({
      revenue: 207741198,
      receipts: 21570,
      guests: 59556,
    })
  })
})
