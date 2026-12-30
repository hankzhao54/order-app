// Pure sorting, diagnosis, and formatting helpers for Stornos, Discounts, Comps & Staff Ranking (029).
import { BUSINESS_TZ } from '@/lib/dates'
import type { Lang } from '@/lib/i18n'
import type {
  InternalTabCategory,
  StaffRiskHourRow,
  StaffRiskInternalBucket,
  StaffRiskRow,
} from '@/lib/analytics'

export type StaffSortKey =
  | 'revenue'
  | 'receipts'
  | 'avg_per_guest'
  | 'storno_count'
  | 'storno_rate'
  | 'discount_amount'
  | 'discount_rate'
  | 'comp_amount'
  | 'points_amount'
  | 'staff_meal_amount'
  | 'tip_amount'
  | 'tip_rate'

export type SortDir = 'desc' | 'asc'

export const DEFAULT_MIN_DISCOUNT_FT = 5000
export const DISCOUNT_THRESHOLD_PRESETS = [3000, 5000, 10000, 20000] as const
export const DEFAULT_MIN_SAMPLE_RECEIPTS = 30

const RATE_KEYS = new Set<StaffSortKey>(['storno_rate', 'discount_rate', 'tip_rate', 'avg_per_guest'])

function numericValue(r: StaffRiskRow, key: StaffSortKey): number | null {
  switch (key) {
    case 'revenue': return r.revenue
    case 'receipts': return r.receipts
    case 'avg_per_guest': return r.avg_per_guest
    case 'storno_count': return r.storno_count
    case 'storno_rate': return r.storno_rate
    case 'discount_amount': return r.discount_amount
    case 'discount_rate': return r.discount_rate
    case 'comp_amount': return r.comp_amount
    case 'points_amount': return r.points_amount
    case 'staff_meal_amount': return r.staff_meal_amount
    case 'tip_amount': return r.tip_amount
    case 'tip_rate': return r.tip_rate
  }
}

/**
 * Sorts staff / POS-account rows while:
 * 1) Keeping individual employees before shared POS accounts (so shared accounts are never
 *    mixed ahead of individual staff when both exist).
 * 2) Pushing low-sample rows (< min_sample_receipts) after sufficient-sample rows by default
 *    and whenever sorting by a rate/average column (so a 2-receipt account with 50% storno
 *    never ranks #1).
 */
export function sortStaffRows(
  rows: StaffRiskRow[],
  sortKey: StaffSortKey,
  sortDir: SortDir,
): StaffRiskRow[] {
  const pushLowSample = RATE_KEYS.has(sortKey) || sortKey === 'revenue'
  return [...rows].sort((a, b) => {
    if (a.is_shared_account !== b.is_shared_account) {
      return a.is_shared_account ? 1 : -1
    }
    if (pushLowSample && a.low_sample !== b.low_sample) {
      return a.low_sample ? 1 : -1
    }
    const va = numericValue(a, sortKey)
    const vb = numericValue(b, sortKey)
    if (va == null && vb == null) return b.revenue - a.revenue
    if (va == null) return 1
    if (vb == null) return -1
    if (va !== vb) return sortDir === 'desc' ? vb - va : va - vb
    if (b.revenue !== a.revenue) return b.revenue - a.revenue
    return b.receipts - a.receipts
  })
}

export interface HourlyPeakDiagnosis {
  peakStornoHour: StaffRiskHourRow | null
  peakDiscountRateHour: StaffRiskHourRow | null
  peakDiscountAmtHour: StaffRiskHourRow | null
  lateClosingShareStorno: number | null
  lateClosingShareDiscountAmt: number | null
  maxStornoRate: number
  maxDiscountRate: number
  maxReceipts: number
}

/**
 * Summarizes hourly storno & discount concentration, preferring hours with sufficient sample
 * (low_sample = false) for rate peaks so sparse edge hours don't distort the headline.
 */
export function analyzeHourlyRisk(hours: StaffRiskHourRow[]): HourlyPeakDiagnosis {
  const eligible = hours.filter(h => !h.low_sample)
  const pool = eligible.length > 0 ? eligible : hours

  let peakStornoHour: StaffRiskHourRow | null = null
  let peakDiscountRateHour: StaffRiskHourRow | null = null
  let peakDiscountAmtHour: StaffRiskHourRow | null = null

  for (const h of pool) {
    if (h.storno_count > 0 && h.storno_rate != null) {
      if (
        !peakStornoHour
        || (h.storno_rate > (peakStornoHour.storno_rate ?? -1))
        || (h.storno_rate === peakStornoHour.storno_rate && h.storno_count > peakStornoHour.storno_count)
      ) {
        peakStornoHour = h
      }
    }
    if (h.discount_count > 0 && h.discount_rate != null) {
      if (
        !peakDiscountRateHour
        || (h.discount_rate > (peakDiscountRateHour.discount_rate ?? -1))
        || (h.discount_rate === peakDiscountRateHour.discount_rate && h.discount_count > peakDiscountRateHour.discount_count)
      ) {
        peakDiscountRateHour = h
      }
    }
  }

  for (const h of hours) {
    if (h.discount_amount > 0) {
      if (!peakDiscountAmtHour || h.discount_amount > peakDiscountAmtHour.discount_amount) {
        peakDiscountAmtHour = h
      }
    }
  }

  const totalStorno = hours.reduce((s, h) => s + h.storno_count, 0)
  const lateStorno = hours.filter(h => h.hour >= 21 || h.hour < 4).reduce((s, h) => s + h.storno_count, 0)
  const totalDiscAmt = hours.reduce((s, h) => s + h.discount_amount, 0)
  const lateDiscAmt = hours.filter(h => h.hour >= 21 || h.hour < 4).reduce((s, h) => s + h.discount_amount, 0)

  // Scale bar chart axes against sufficient-sample hours so a single 0-receipt
  // edge hour (e.g. 1 storno at 10:00 = 100%*) never crushes all regular hours.
  const maxStornoRate = Math.max(0.1, ...pool.map(h => h.storno_rate ?? 0))
  const maxDiscountRate = Math.max(0.1, ...pool.map(h => h.discount_rate ?? 0))
  const maxReceipts = Math.max(1, ...hours.map(h => h.receipts))

  return {
    peakStornoHour,
    peakDiscountRateHour,
    peakDiscountAmtHour,
    lateClosingShareStorno: totalStorno > 0 ? Math.round((lateStorno / totalStorno) * 1000) / 10 : null,
    lateClosingShareDiscountAmt: totalDiscAmt > 0 ? Math.round((lateDiscAmt / totalDiscAmt) * 1000) / 10 : null,
    maxStornoRate,
    maxDiscountRate,
    maxReceipts,
  }
}

export function formatHourLabel(hour: number): string {
  return `${String(hour).padStart(2, '0')}:00`
}

export function formatBudapestDateTime(iso: string | null | undefined, lang: Lang): string {
  if (!iso) return '—'
  const locale = lang === 'hu' ? 'hu-HU' : lang === 'zh' ? 'zh-CN' : 'en-GB'
  const dt = new Date(iso)
  if (Number.isNaN(dt.getTime())) return iso
  return new Intl.DateTimeFormat(locale, {
    timeZone: BUSINESS_TZ,
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  }).format(dt)
}

export function internalCategoryLabelKey(cat: InternalTabCategory): string {
  switch (cat) {
    case 'comp_repi': return 'srCatComp'
    case 'points_pont': return 'srCatPoints'
    case 'staff_meal': return 'srCatStaffMeal'
    case 'waste_selejt': return 'srCatWaste'
    case 'personal_tab': return 'srCatPersonal'
  }
}

export interface ReconciliationSummary {
  individualReceipts: number
  individualRevenue: number
  sharedReceipts: number
  sharedRevenue: number
  regularDiscount: number
  regularTip: number
  staffAttributedInternalWaived: number
  otherInternalCount: number
  otherInternalWaived: number
  internalReceipts: number
  internalRevenue: number
  internalDiscount: number
  grandReceipts: number
  grandRevenue: number
}

export function computeReconciliation(
  staffRows: StaffRiskRow[],
  internalBuckets: StaffRiskInternalBucket[],
): ReconciliationSummary {
  let individualReceipts = 0
  let individualRevenue = 0
  let sharedReceipts = 0
  let sharedRevenue = 0
  let regularDiscount = 0
  let regularTip = 0
  let staffAttributedInternalWaived = 0
  for (const r of staffRows) {
    if (r.is_shared_account) {
      sharedReceipts += r.receipts
      sharedRevenue += r.revenue
    } else {
      individualReceipts += r.receipts
      individualRevenue += r.revenue
    }
    regularDiscount += r.discount_amount
    regularTip += r.tip_amount
    staffAttributedInternalWaived += r.comp_amount + r.points_amount + r.staff_meal_amount
  }
  let internalReceipts = 0
  let internalRevenue = 0
  let internalDiscount = 0
  let otherInternalCount = 0
  let otherInternalWaived = 0
  for (const b of internalBuckets) {
    internalReceipts += b.receipts
    internalRevenue += b.revenue
    internalDiscount += b.discount_amount
    if (b.category === 'waste_selejt' || b.category === 'personal_tab') {
      otherInternalCount += b.receipts
      otherInternalWaived += b.discount_amount
    }
  }
  return {
    individualReceipts,
    individualRevenue,
    sharedReceipts,
    sharedRevenue,
    regularDiscount,
    regularTip,
    staffAttributedInternalWaived,
    otherInternalCount,
    otherInternalWaived,
    internalReceipts,
    internalRevenue,
    internalDiscount,
    grandReceipts: individualReceipts + sharedReceipts + internalReceipts,
    grandRevenue: individualRevenue + sharedRevenue + internalRevenue,
  }
}
