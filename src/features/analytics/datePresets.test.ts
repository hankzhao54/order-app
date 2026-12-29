import { describe, expect, it } from 'vitest'
import {
  DATE_PRESETS,
  computeDateWindow,
  defaultSalesBucket,
  formatDateRange,
  getFoodCostDisplay,
  presetDays,
  presetLabelKey,
} from './datePresets'
import { ANALYTICS_DICTS, useL } from './labels'
import type { Lang } from '@/lib/i18n'

const scope = {
  min_date: '2025-01-01',
  max_date: '2026-12-28',
  latest_complete_date: '2026-12-28',
}

describe('analytics date presets & window calculation', () => {
  it('exposes Yesterday (1d), 7d, 14d, 30d, 90d, 12m, and all in order', () => {
    expect(DATE_PRESETS).toEqual(['1', '7', '14', '30', '90', '12m', 'all'])
    expect(DATE_PRESETS.map(presetDays)).toEqual([1, 7, 14, 30, 90, 365, null])
  })

  it('anchors Yesterday (1d) to the latest complete business day with 1-day prior comparison', () => {
    const win = computeDateWindow(scope, '1')
    expect(win).toEqual({
      from: '2026-12-28',
      to: '2026-12-28',
      days: 1,
      windowDays: 1,
      prevFrom: '2026-12-27',
      prevTo: '2026-12-27',
      isSingleDay: true,
    })
  })

  it('prefers latest_complete_date over max_date when they differ', () => {
    const win = computeDateWindow(
      { min_date: '2025-01-01', max_date: '2026-12-29', latest_complete_date: '2026-12-28' },
      '1',
    )
    expect(win.from).toBe('2026-12-28')
    expect(win.to).toBe('2026-12-28')
    expect(win.prevFrom).toBe('2026-12-27')
    expect(win.prevTo).toBe('2026-12-27')
  })

  it('computes 7d and 14d trailing windows with equal-length prior periods', () => {
    const w7 = computeDateWindow(scope, '7')
    expect(w7).toEqual({
      from: '2026-12-22',
      to: '2026-12-28',
      days: 7,
      windowDays: 7,
      prevFrom: '2026-12-15',
      prevTo: '2026-12-21',
      isSingleDay: false,
    })

    const w14 = computeDateWindow(scope, '14')
    expect(w14).toEqual({
      from: '2026-12-15',
      to: '2026-12-28',
      days: 14,
      windowDays: 14,
      prevFrom: '2026-12-01',
      prevTo: '2026-12-14',
      isSingleDay: false,
    })
  })

  it('computes 30d, 90d, 12m and all-history windows across month and year boundaries', () => {
    const w30 = computeDateWindow(scope, '30')
    expect(w30.from).toBe('2026-11-29')
    expect(w30.to).toBe('2026-12-28')
    expect(w30.windowDays).toBe(30)
    expect(w30.prevFrom).toBe('2026-10-30')
    expect(w30.prevTo).toBe('2026-11-28')

    const w90 = computeDateWindow(scope, '90')
    expect(w90.from).toBe('2026-09-30')
    expect(w90.to).toBe('2026-12-28')
    expect(w90.windowDays).toBe(90)
    expect(w90.prevFrom).toBe('2026-07-02')
    expect(w90.prevTo).toBe('2026-09-29')

    const w12m = computeDateWindow(scope, '12m')
    expect(w12m.from).toBe('2025-12-29')
    expect(w12m.to).toBe('2026-12-28')
    expect(w12m.windowDays).toBe(365)

    const wAll = computeDateWindow(scope, 'all')
    expect(wAll.from).toBe('2025-01-01')
    expect(wAll.to).toBe('2026-12-28')
    expect(wAll.days).toBeNull()
  })

  it('formats transparent start/end date labels concisely', () => {
    expect(formatDateRange('2026-12-28', '2026-12-28')).toBe('12-28')
    expect(formatDateRange('2026-12-22', '2026-12-28')).toBe('12-22 ~ 12-28')
    expect(formatDateRange('2026-12-15', '2026-12-28')).toBe('12-15 ~ 12-28')
    expect(formatDateRange('2025-12-29', '2026-12-28')).toBe('2025-12-29 ~ 2026-12-28')
    expect(formatDateRange(null, null)).toBe('—')
  })

  it('picks sensible default chart buckets for short and long presets', () => {
    expect(defaultSalesBucket('1')).toBe('day')
    expect(defaultSalesBucket('7')).toBe('day')
    expect(defaultSalesBucket('14')).toBe('day')
    expect(defaultSalesBucket('30')).toBe('day')
    expect(defaultSalesBucket('90')).toBe('week')
    expect(defaultSalesBucket('12m')).toBe('month')
    expect(defaultSalesBucket('all')).toBe('month')
  })
})

describe('trilingual analytics date preset & food-cost labels', () => {
  const langs: Lang[] = ['zh', 'hu', 'en']
  const requiredKeys = [
    ...DATE_PRESETS.map(presetLabelKey),
    'foodCostIncomplete',
    'foodCostSingleDayShort',
    'foodCostSingleDay',
    'foodCostSingleDayHint',
    'foodCostNetBasis',
    'foodCostNaCk',
    'foodCostNaNeutral',
    'purchScopeCk',
    'purchScopeNeutral',
    'lastPurchaseDoc',
    'purchTrendNote',
  ]

  it('provides non-empty translations in zh, hu, and en for every preset and food-cost key', () => {
    for (const lang of langs) {
      const dict = ANALYTICS_DICTS[lang]
      const L = useL(lang)
      for (const key of requiredKeys) {
        expect(dict[key], `${lang}.${key} missing`).toBeTruthy()
        expect(L(key)).toBe(dict[key])
      }
    }
  })

  it('keeps preset button labels compact for 360/390px mobile viewports', () => {
    for (const lang of langs) {
      const L = useL(lang)
      for (const p of DATE_PRESETS) {
        expect(L(presetLabelKey(p)).length).toBeLessThanOrEqual(10)
      }
    }
  })

  it('matches the expected Chinese labels for Yesterday / 7d / 14d / 30d / 90d', () => {
    const L = useL('zh')
    expect(L('r1')).toBe('昨天')
    expect(L('r7')).toBe('7天')
    expect(L('r14')).toBe('14天')
    expect(L('r30')).toBe('30天')
    expect(L('r90')).toBe('90天')
    expect(L('foodCostSingleDay')).toContain('单日仅供参考')
    expect(L('foodCostSingleDay')).toContain('数据不完整')
    expect(L('foodCostNetBasis')).toBe('按未税口径计算')
    expect(L('foodCostNaCk')).toBe('进货记在中厨，单店不适用')
  })
})

describe('single-day food-cost reference state & PR #17 compatibility', () => {
  it('suppresses ratio and traffic light when food_cost_na_reason is set (even on 1-day or green)', () => {
    const ck = getFoodCostDisplay(
      { food_cost_pct: null, food_cost_light: 'na', food_cost_complete: false, food_cost_single_day: true, food_cost_na_reason: 'central_kitchen' },
      { from: '2026-12-28', to: '2026-12-28' },
    )
    expect(ck).toMatchObject({
      mode: 'not_applicable',
      isNotApplicable: true,
      naReason: 'central_kitchen',
      isSingleDay: false,
      isDataIncomplete: false,
      showLight: false,
      tone: 'neutral',
      light: 'na',
    })

    const neutral = getFoodCostDisplay(
      { food_cost_pct: 0.5, food_cost_light: 'green', food_cost_complete: true, food_cost_single_day: false, food_cost_na_reason: 'no_regular_purchases' },
      { from: '2026-11-29', to: '2026-12-28' },
    )
    expect(neutral).toMatchObject({
      mode: 'not_applicable',
      isNotApplicable: true,
      naReason: 'no_regular_purchases',
      showLight: false,
      tone: 'neutral',
      light: 'na',
    })
  })
  it('suppresses the traffic light and forces neutral tone for Yesterday (1-day) even when backend says green/red', () => {
    const fc = getFoodCostDisplay(
      { food_cost_pct: 45.2, food_cost_light: 'red', food_cost_complete: true, food_cost_single_day: false },
      { from: '2026-12-28', to: '2026-12-28' },
    )
    expect(fc.mode).toBe('single_day')
    expect(fc.isSingleDay).toBe(true)
    expect(fc.showLight).toBe(false)
    expect(fc.tone).toBe('neutral')
  })

  it('combines single-day reference state with PR #17 stale-warehouse details when both apply', () => {
    const fc = getFoodCostDisplay(
      {
        food_cost_pct: 12.0,
        food_cost_light: 'incomplete',
        food_cost_complete: false,
        food_cost_single_day: true,
        food_cost_dq: {
          incomplete: true,
          stale_days: 14,
          missing_share_threshold: 0.25,
          window_days: 1,
          stores: [{ warehouse_id: 2, warehouse_name: '101 Bistro', last_doc: '2026-12-05', missing_days: 1, open_days: 1, reason: 'recent' }],
        },
      },
      { from: '2026-12-28', to: '2026-12-28' },
    )
    expect(fc.mode).toBe('single_day_and_incomplete')
    expect(fc.isSingleDay).toBe(true)
    expect(fc.isDataIncomplete).toBe(true)
    expect(fc.showLight).toBe(false)
    expect(fc.tone).toBe('neutral')
    expect(fc.stores).toHaveLength(1)
  })

  it('preserves PR #17 data-incomplete neutral display on multi-day windows', () => {
    const fc = getFoodCostDisplay(
      {
        food_cost_pct: 14.1,
        food_cost_light: 'incomplete',
        food_cost_complete: false,
        food_cost_single_day: false,
        food_cost_dq: {
          incomplete: true,
          stale_days: 14,
          missing_share_threshold: 0.25,
          window_days: 30,
          stores: [{ warehouse_id: 5, warehouse_name: '101 Neo', last_doc: '2026-12-01', missing_days: 18, open_days: 28, reason: 'recent' }],
        },
      },
      { from: '2026-11-29', to: '2026-12-28' },
    )
    expect(fc.mode).toBe('incomplete')
    expect(fc.isSingleDay).toBe(false)
    expect(fc.isDataIncomplete).toBe(true)
    expect(fc.showLight).toBe(false)
    expect(fc.tone).toBe('neutral')
    expect(fc.stores[0].warehouse_name).toBe('101 Neo')
  })

  it('renders normal traffic lights on complete multi-day windows', () => {
    const green = getFoodCostDisplay(
      { food_cost_pct: 31.2, food_cost_light: 'green', food_cost_complete: true, food_cost_single_day: false },
      { from: '2026-12-22', to: '2026-12-28' },
    )
    expect(green).toMatchObject({ mode: 'normal', showLight: true, tone: 'ok', light: 'green' })

    const amber = getFoodCostDisplay(
      { food_cost_pct: 36.5, food_cost_light: 'amber', food_cost_complete: true, food_cost_single_day: false },
      { from: '2026-12-15', to: '2026-12-28' },
    )
    expect(amber).toMatchObject({ mode: 'normal', showLight: true, tone: 'warn', light: 'amber' })

    const red = getFoodCostDisplay(
      { food_cost_pct: 41.0, food_cost_light: 'red', food_cost_complete: true, food_cost_single_day: false },
      { from: '2026-11-29', to: '2026-12-28' },
    )
    expect(red).toMatchObject({ mode: 'normal', showLight: true, tone: 'bad', light: 'red' })
  })
})
