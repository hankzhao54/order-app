import { addDays, daysBetween } from '@/lib/dates'
import type { FoodCostDqStore, FoodCostNaReason, OverviewKpis, ScopeInfo } from '@/lib/analytics'

export type DatePreset = '1' | '7' | '14' | '30' | '90' | '12m' | 'all'

export const DATE_PRESETS: readonly DatePreset[] = ['1', '7', '14', '30', '90', '12m', 'all'] as const

export interface DateWindow {
  from: string
  to: string
  days: number | null
  windowDays: number
  prevFrom: string
  prevTo: string
  isSingleDay: boolean
}

export function presetDays(preset: DatePreset): number | null {
  switch (preset) {
    case '1': return 1
    case '7': return 7
    case '14': return 14
    case '30': return 30
    case '90': return 90
    case '12m': return 365
    case 'all': return null
  }
}

export function presetLabelKey(preset: DatePreset): string {
  return preset === 'all' ? 'all' : `r${preset}`
}

/**
 * Compute the inclusive [from, to] window and equal-length prior period [prevFrom, prevTo]
 * anchored to the latest synced COMPLETE business day (never an open/partial today).
 */
export function computeDateWindow(
  scope: Pick<ScopeInfo, 'min_date' | 'max_date' | 'latest_complete_date'>,
  preset: DatePreset,
): DateWindow {
  const to = scope.latest_complete_date || scope.max_date
  const days = presetDays(preset)
  const from = days == null
    ? (scope.min_date && scope.min_date <= to ? scope.min_date : to)
    : addDays(to, -(days - 1))
  const span = Math.max(0, daysBetween(from, to))
  const prevTo = addDays(from, -1)
  const prevFrom = addDays(prevTo, -span)
  return {
    from,
    to,
    days,
    windowDays: span + 1,
    prevFrom,
    prevTo,
    isSingleDay: from === to,
  }
}

/**
 * Format an inclusive ISO date range for compact display next to the range switcher:
 * - Single day: `12-28`
 * - Same calendar year: `12-22 ~ 12-28`
 * - Cross-year: `2025-12-29 ~ 2026-12-28`
 */
export function formatDateRange(from: string | null | undefined, to: string | null | undefined): string {
  if (!from || !to) return '—'
  if (from === to) return from.length >= 10 ? from.slice(5, 10) : from
  if (from.length >= 10 && to.length >= 10 && from.slice(0, 4) === to.slice(0, 4)) {
    return `${from.slice(5, 10)} ~ ${to.slice(5, 10)}`
  }
  return `${from} ~ ${to}`
}

/** Sensible default chart bucket when switching the Sales tab range preset. */
export function defaultSalesBucket(preset: DatePreset): 'day' | 'week' | 'month' {
  if (preset === '1' || preset === '7' || preset === '14' || preset === '30') return 'day'
  if (preset === '90') return 'week'
  return 'month'
}

export type FoodCostMode = 'normal' | 'single_day' | 'incomplete' | 'single_day_and_incomplete' | 'not_applicable' | 'na'

export interface FoodCostDisplay {
  mode: FoodCostMode
  isNotApplicable: boolean
  naReason: FoodCostNaReason | null
  isSingleDay: boolean
  isDataIncomplete: boolean
  showLight: boolean
  tone: 'neutral' | 'ok' | 'warn' | 'bad'
  light: OverviewKpis['food_cost_light']
  stores: FoodCostDqStore[]
}

/**
 * Resolve how the Food Cost % KPI card and its warning banner should render.
 * - Non-regular direct-purchasing store (`food_cost_na_reason` set): suppresses both ratio and
 *   traffic light so stores whose goods-in is booked under Central Kitchen (or with no regular
 *   direct goods-in) never show a misleading 0.5% green light.
 * - Single-day ("Yesterday"): always suppresses the traffic light (neutral tone) because a single
 *   day may not have any goods-in delivery document, avoiding misleading red/green signals.
 * - PR #17 data-incomplete flag (`food_cost_dq.incomplete` / `food_cost_light === 'incomplete'`):
 *   likewise suppresses the traffic light and surfaces the stale warehouse list.
 */
export function getFoodCostDisplay(
  kpis: Pick<OverviewKpis, 'food_cost_pct' | 'food_cost_light' | 'food_cost_complete' | 'food_cost_single_day' | 'food_cost_na_reason' | 'food_cost_dq'>,
  window: { from?: string | null; to?: string | null },
): FoodCostDisplay {
  if (kpis.food_cost_na_reason) {
    return {
      mode: 'not_applicable',
      isNotApplicable: true,
      naReason: kpis.food_cost_na_reason,
      isSingleDay: false,
      isDataIncomplete: false,
      showLight: false,
      tone: 'neutral',
      light: 'na',
      stores: [],
    }
  }

  const isSingleDay = Boolean(
    kpis.food_cost_single_day || (window.from && window.to && window.from === window.to),
  )
  const stores = kpis.food_cost_dq?.stores ?? []
  const isDataIncomplete = Boolean(
    kpis.food_cost_dq?.incomplete ||
    (!isSingleDay && (kpis.food_cost_light === 'incomplete' || kpis.food_cost_complete === false)),
  )

  if (isSingleDay && isDataIncomplete) {
    return { mode: 'single_day_and_incomplete', isNotApplicable: false, naReason: null, isSingleDay: true, isDataIncomplete: true, showLight: false, tone: 'neutral', light: 'incomplete', stores }
  }
  if (isSingleDay) {
    return { mode: 'single_day', isNotApplicable: false, naReason: null, isSingleDay: true, isDataIncomplete: false, showLight: false, tone: 'neutral', light: 'incomplete', stores }
  }
  if (isDataIncomplete) {
    return { mode: 'incomplete', isNotApplicable: false, naReason: null, isSingleDay: false, isDataIncomplete: true, showLight: false, tone: 'neutral', light: 'incomplete', stores }
  }
  if (kpis.food_cost_pct == null || kpis.food_cost_light === 'na') {
    return { mode: 'na', isNotApplicable: false, naReason: null, isSingleDay: false, isDataIncomplete: false, showLight: true, tone: 'neutral', light: 'na', stores }
  }

  const light = kpis.food_cost_light
  const tone = light === 'red' ? 'bad' : light === 'amber' ? 'warn' : light === 'green' ? 'ok' : 'neutral'
  return { mode: 'normal', isNotApplicable: false, naReason: null, isSingleDay: false, isDataIncomplete: false, showLight: true, tone, light, stores }
}
