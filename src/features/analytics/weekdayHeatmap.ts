import type { Lang } from '@/lib/i18n'
import { formatNumber } from '@/lib/format'
import type { HeatmapCell, HeatmapMealPeriod, HeatmapOtherCell } from '@/lib/analytics'

export type HeatmapMetric = 'revenue' | 'receipts' | 'guests'

// Monday-first (ISO 1..7) localized weekday labels
const WEEKDAYS_FULL: Record<Lang, readonly string[]> = {
  zh: ['周一', '周二', '周三', '周四', '周五', '周六', '周日'],
  hu: ['Hétfő', 'Kedd', 'Szerda', 'Csütörtök', 'Péntek', 'Szombat', 'Vasárnap'],
  en: ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'],
}

const WEEKDAYS_SHORT: Record<Lang, readonly string[]> = {
  zh: ['周一', '周二', '周三', '周四', '周五', '周六', '周日'],
  hu: ['Hét', 'Ked', 'Sze', 'Csü', 'Pén', 'Szo', 'Vas'],
  en: ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'],
}

export function weekdayLabel(dow: number, lang: Lang, short = false): string {
  const idx = dow - 1
  const list = short ? (WEEKDAYS_SHORT[lang] ?? WEEKDAYS_SHORT.en) : (WEEKDAYS_FULL[lang] ?? WEEKDAYS_FULL.en)
  return list[idx] ?? String(dow)
}

export function formatHourSlot(hour: number): string {
  return `${String(hour).padStart(2, '0')}:00`
}

export function formatHourRange(hour: number): string {
  const next = (hour + 1) % 24
  return `${String(hour).padStart(2, '0')}:00–${String(next).padStart(2, '0')}:00`
}

/** Group sorted hour numbers like [0, 1, 2, 9, 10] into concise spans ["00:00–03:00", "09:00–11:00"]. */
export function formatFoldedHours(hours: readonly number[]): string {
  if (!hours.length) return ''
  const sorted = [...new Set(hours)].sort((a, b) => a - b)
  const spans: string[] = []
  let start = sorted[0]
  let prev = sorted[0]
  for (let i = 1; i < sorted.length; i++) {
    if (sorted[i] === prev + 1) {
      prev = sorted[i]
    } else {
      spans.push(`${String(start).padStart(2, '0')}:00–${String((prev + 1) % 24).padStart(2, '0')}:00`)
      start = sorted[i]
      prev = sorted[i]
    }
  }
  spans.push(`${String(start).padStart(2, '0')}:00–${String((prev + 1) % 24).padStart(2, '0')}:00`)
  return spans.join(', ')
}

export function cellMetricAvg(cell: Pick<HeatmapCell | HeatmapOtherCell, 'has_data' | 'revenue_avg' | 'receipts_avg' | 'guests_avg'>, metric: HeatmapMetric): number | null {
  if (!cell.has_data) return null
  if (metric === 'revenue') return cell.revenue_avg
  if (metric === 'receipts') return cell.receipts_avg
  return cell.guests_avg
}

export function cellMetricTotal(cell: Pick<HeatmapCell | HeatmapOtherCell, 'has_data' | 'revenue_total' | 'receipts_total' | 'guests_total'>, metric: HeatmapMetric): number | null {
  if (!cell.has_data) return null
  if (metric === 'revenue') return cell.revenue_total
  if (metric === 'receipts') return cell.receipts_total
  return cell.guests_total
}

/** Compact non-wrapping value printed inside each heatmap grid cell. */
export function formatCompactCell(value: number | null, metric: HeatmapMetric, lang: Lang): string {
  if (value == null) return '—'
  if (value === 0) return '0'
  if (metric === 'revenue') {
    const abs = Math.abs(value)
    if (abs >= 1_000_000) {
      return `${formatNumber(value / 1_000_000, { maxDecimals: abs >= 10_000_000 ? 1 : 2, lang })}M`
    }
    if (abs >= 1_000) {
      return `${formatNumber(value / 1_000, { maxDecimals: abs >= 100_000 ? 0 : 1, lang })}k`
    }
    return formatNumber(Math.round(value), { maxDecimals: 0, lang })
  }
  // receipts / guests (average per open day)
  const abs = Math.abs(value)
  return formatNumber(value, { maxDecimals: abs >= 10 ? 0 : 1, lang })
}

/** Map a positive cell value against the grid max to intensity level 0..5. */
export function computeHeatLevel(value: number | null, maxValue: number): 0 | 1 | 2 | 3 | 4 | 5 {
  if (value == null || value <= 0 || maxValue <= 0) return 0
  const ratio = value / maxValue
  if (ratio >= 0.8) return 5
  if (ratio >= 0.6) return 4
  if (ratio >= 0.4) return 3
  if (ratio >= 0.2) return 2
  return 1
}

export interface PeakTroughSummary {
  peak: HeatmapCell | null
  trough: HeatmapCell | null
  maxValue: number
}

/** Find the highest and lowest active core cells for the chosen metric (ignoring no-data weekdays). */
export function findPeakAndTrough(cells: readonly HeatmapCell[], metric: HeatmapMetric): PeakTroughSummary {
  let peak: HeatmapCell | null = null
  let peakVal = -Infinity
  let trough: HeatmapCell | null = null
  let troughVal = Infinity
  let maxValue = 0

  for (const c of cells) {
    const v = cellMetricAvg(c, metric)
    if (v == null) continue
    if (v > maxValue) maxValue = v
    if (v > 0) {
      if (v > peakVal) {
        peakVal = v
        peak = c
      }
      if (v < troughVal) {
        troughVal = v
        trough = c
      }
    }
  }
  return { peak, trough, maxValue }
}

export function sumMealPeriods(periods: readonly HeatmapMealPeriod[]): {
  revenue: number
  receipts: number
  guests: number
} {
  return periods.reduce(
    (acc, p) => ({
      revenue: acc.revenue + p.revenue,
      receipts: acc.receipts + p.receipts,
      guests: acc.guests + p.guests,
    }),
    { revenue: 0, receipts: 0, guests: 0 },
  )
}
