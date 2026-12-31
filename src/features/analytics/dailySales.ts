import type { Lang } from '@/lib/i18n'
import { formatNumber } from '@/lib/format'
import type {
  DailySalesDayStatus,
  DailySalesRow,
  DailySalesTableResponse,
} from '@/lib/analytics'
import { weekdayLabel } from './weekdayHeatmap'

export type DailySalesCsvMode = 'summary' | 'with_stores'

export const DEFAULT_VISIBLE_DAYS = 31
export const PAGE_STEP_DAYS = 60

export const UTF8_BOM = '\uFEFF'

/**
 * Hungarian-locale Excel CSV delimiter (`;`) and decimal separator (`,`).
 * - Semicolon splits columns natively on double-click in `hu-HU` Windows/Excel without needing a
 *   `sep=;` header row (which conflicts with UTF-8 BOM in several Excel versions).
 * - Comma decimal separator lets Excel parse decimals (`12,3`, `1,85`, `110,5`) as real numbers
 *   rather than text or dates, while pure integers (`1244885`, `-890`) parse cleanly in all locales.
 */
export const CSV_DELIMITER = ';'

/** Replace every `{key}` occurrence in a template string (handles repeated placeholders safely). */
export function fillTemplate(
  template: string,
  vars: Record<string, string | number>,
): string {
  return template.replace(/\{(\w+)\}/g, (match, key: string) =>
    Object.prototype.hasOwnProperty.call(vars, key) ? String(vars[key]) : match,
  )
}

/** Whether a [from, to] range crosses calendar years (so rows should include YYYY). */
export function spansMultipleYears(
  from: string | null | undefined,
  to: string | null | undefined,
): boolean {
  if (!from || !to || from.length < 4 || to.length < 4) return false
  return from.slice(0, 4) !== to.slice(0, 4)
}

/** Format business date + weekday (e.g. `12-29 周二` or `2025-12-29 周一`). */
export function formatDailyDate(
  isoDate: string,
  dow: number,
  lang: Lang,
  includeYear: boolean,
): string {
  const datePart = includeYear ? isoDate : isoDate.slice(5, 10)
  return `${datePart} ${weekdayLabel(dow, lang, true)}`
}

/**
 * Neutralize spreadsheet formula injection (OWASP CWE-1236) for TEXT cells ONLY.
 * Any text cell starting with `=`, `+`, `-`, `@`, `\t`, or `\r` is prefixed with a single quote `'`.
 * Numeric cells bypass this function and go through `formatCsvNumber()` so negative numbers
 * (`-890`, `-4,5`) remain genuine Excel numbers and are never corrupted.
 */
export function sanitizeCsvText(value: string): string {
  if (!value) return ''
  if (/^[=+\-@\t\r]/.test(value)) {
    return `'${value}`
  }
  return value
}

/**
 * Format a finite numeric value for Hungarian-locale Excel CSV:
 * - No thousand separators, no currency or `%` suffix -> Excel evaluates it directly in SUM/AVERAGE.
 * - Negative numbers remain pure numbers (e.g. `-890`, `-4,5`), never prefixed with `'`.
 * - Decimal separator is `,` for `hu-HU` Excel compatibility.
 * - `null` / `undefined` -> empty string `""` so Excel formulas ignore closed/missing days.
 */
export function formatCsvNumber(
  value: number | null | undefined,
  maxDecimals = 0,
): string {
  if (value == null || !Number.isFinite(value)) return ''
  const factor = 10 ** maxDecimals
  const roundedRaw = Math.round(value * factor) / factor
  const rounded = Object.is(roundedRaw, -0) ? 0 : roundedRaw
  if (maxDecimals <= 0) {
    return String(Math.round(rounded))
  }
  const fixed = rounded.toFixed(maxDecimals)
  const trimmed = fixed.replace(/\.?0+$/, '')
  return trimmed.replace('.', ',')
}

/** RFC-4180 field quoting for a given delimiter (`;`). */
export function quoteCsvField(raw: string, delimiter = CSV_DELIMITER): string {
  if (
    raw.includes(delimiter) ||
    raw.includes('"') ||
    raw.includes('\n') ||
    raw.includes('\r')
  ) {
    return `"${raw.replace(/"/g, '""')}"`
  }
  return raw
}

export type CsvTypedCell =
  | { kind: 'text'; value: string | null | undefined }
  | { kind: 'number'; value: number | null | undefined; maxDecimals?: number }

export function serializeCsvCell(
  cell: CsvTypedCell,
  delimiter = CSV_DELIMITER,
): string {
  if (cell.kind === 'number') {
    return quoteCsvField(formatCsvNumber(cell.value, cell.maxDecimals ?? 0), delimiter)
  }
  const text = cell.value == null ? '' : sanitizeCsvText(String(cell.value))
  return quoteCsvField(text, delimiter)
}

export function statusLabelKey(status: DailySalesDayStatus): string {
  switch (status) {
    case 'open': return 'dsStatusOpen'
    case 'closed': return 'dsStatusClosed'
    case 'unclosed': return 'dsStatusUnclosed'
    case 'no_data': return 'dsStatusNoData'
  }
}

export function formatWowDisplay(
  wowPct: number | null,
  lang: Lang,
): { text: string; dir: 'up' | 'down' | 'flat' | 'none' } {
  if (wowPct == null || !Number.isFinite(wowPct)) {
    return { text: '—', dir: 'none' }
  }
  const absFormatted = formatNumber(Math.abs(wowPct), {
    maxDecimals: 1,
    minDecimals: 1,
    lang,
  })
  if (wowPct > 0) {
    return { text: `▲ +${absFormatted}%`, dir: 'up' }
  }
  if (wowPct < 0) {
    return { text: `▼ -${absFormatted}%`, dir: 'down' }
  }
  return { text: `${absFormatted}%`, dir: 'flat' }
}

/**
 * Build the complete UTF-8 BOM + CRLF + `;`-delimited CSV for the entire filtered window.
 * Supports:
 * - `summary`: one row per day (Group or Single Store) + Totals row + Daily Avg row.
 * - `with_stores`: in Group view, each day row (`日汇总`) followed by its 4 store rows (`分店`),
 *   with an explicit `Level` column so Excel users can filter without double-counting, plus
 *   Totals and Daily Avg rows at the bottom.
 */
export function buildDailySalesCsv(
  data: DailySalesTableResponse,
  opts: {
    mode: DailySalesCsvMode
    lang: Lang
    L: (key: string) => string
  },
): string {
  const { lang, L } = opts
  const isGroup = data.meta.is_group
  const effectiveMode: DailySalesCsvMode = isGroup ? opts.mode : 'summary'
  const taxTag = data.net ? L('dsTaxNetShort') : L('dsTaxGrossShort')
  const grossTag = L('dsTaxGrossShort')
  const scopeLabel = isGroup
    ? L('groupTotal')
    : (data.meta.restaurant_name ?? L('store'))

  const txt = (value: string | null | undefined): CsvTypedCell => ({ kind: 'text', value })
  const numCell = (value: number | null | undefined, maxDecimals = 0): CsvTypedCell => ({
    kind: 'number',
    value,
    maxDecimals,
  })

  const headers: CsvTypedCell[] = [
    txt(L('dsCsvColDate')),
    txt(L('dsCsvColWeekday')),
    ...(effectiveMode === 'with_stores' ? [txt(L('dsCsvColLevel'))] : []),
    txt(L('dsCsvColScope')),
    txt(L('dsCsvColStatus')),
    txt(`${L('dsColRevenue')} (${taxTag}, Ft)`),
    txt(`${L('dsColWow')} (%)`),
    txt(L('dsCsvColWowNote')),
    txt(L('dsColReceipts')),
    txt(L('dsColGuests')),
    txt(`${L('dsColPerGuest')} (${taxTag}, Ft)`),
    txt(`${L('dsColDiscount')} (${grossTag}, Ft)`),
    txt(L('dsCsvColStornoCount')),
    txt(`${L('dsCsvColStornoRate')} (%)`),
  ]

  const lines: string[] = [
    headers.map(c => serializeCsvCell(c, CSV_DELIMITER)).join(CSV_DELIMITER),
  ]

  const pushRow = (cells: CsvTypedCell[]) => {
    lines.push(cells.map(c => serializeCsvCell(c, CSV_DELIMITER)).join(CSV_DELIMITER))
  }

  const dayWowNote = (row: DailySalesRow): string => {
    if (row.status === 'unclosed') return L('dsUnclosedIncomplete')
    if (row.wow_store_mismatch) {
      return fillTemplate(L('dsWowStoreMismatchDetail'), {
        cur: row.open_store_count,
        prev: row.wow_prev_open_store_count,
        total: data.meta.store_count,
      })
    }
    return ''
  }

  for (const row of data.rows) {
    const wd = weekdayLabel(row.dow, lang, true)
    pushRow([
      txt(row.business_date),
      txt(wd),
      ...(effectiveMode === 'with_stores' ? [txt(L('dsCsvLevelDay'))] : []),
      txt(scopeLabel),
      txt(L(statusLabelKey(row.status))),
      numCell(row.revenue, 0),
      numCell(row.wow_pct, 1),
      txt(dayWowNote(row)),
      numCell(row.receipts, 0),
      numCell(row.guests, 0),
      numCell(row.rev_per_guest, 0),
      numCell(row.discount, 0),
      numCell(row.storno_receipts, 0),
      numCell(row.storno_rate, 2),
    ])

    if (effectiveMode === 'with_stores' && row.stores.length > 0) {
      for (const st of row.stores) {
        pushRow([
          txt(row.business_date),
          txt(wd),
          txt(L('dsCsvLevelStore')),
          txt(st.restaurant_name),
          txt(L(statusLabelKey(st.status))),
          numCell(st.revenue, 0),
          numCell(st.wow_pct, 1),
          txt(st.status === 'unclosed' ? L('dsUnclosedIncomplete') : ''),
          numCell(st.receipts, 0),
          numCell(st.guests, 0),
          numCell(st.rev_per_guest, 0),
          numCell(st.discount, 0),
          numCell(st.storno_receipts, 0),
          numCell(st.storno_rate, 2),
        ])
      }
    }
  }

  // Totals row (entire filtered window)
  pushRow([
    txt(L('dsRowTotals')),
    txt(''),
    ...(effectiveMode === 'with_stores' ? [txt(L('dsCsvLevelSummary'))] : []),
    txt(scopeLabel),
    txt(`${data.from} ~ ${data.to}`),
    numCell(data.totals.revenue, 0),
    numCell(null, 1),
    txt(''),
    numCell(data.totals.receipts, 0),
    numCell(data.totals.guests, 0),
    numCell(data.totals.rev_per_guest, 0),
    numCell(data.totals.discount, 0),
    numCell(data.totals.storno_receipts, 0),
    numCell(data.totals.storno_rate, 2),
  ])

  // Daily Average row (complete open days only)
  pushRow([
    txt(L('dsRowDailyAvg')),
    txt(''),
    ...(effectiveMode === 'with_stores' ? [txt(L('dsCsvLevelSummary'))] : []),
    txt(scopeLabel),
    txt(fillTemplate(L('dsDailyAvgDenom'), { n: data.daily_avg.open_days })),
    numCell(data.daily_avg.revenue, 0),
    numCell(null, 1),
    txt(''),
    numCell(data.daily_avg.receipts, 1),
    numCell(data.daily_avg.guests, 1),
    numCell(data.daily_avg.rev_per_guest, 0),
    numCell(data.daily_avg.discount, 0),
    numCell(data.daily_avg.storno_receipts, 1),
    numCell(data.daily_avg.storno_rate, 2),
  ])

  return UTF8_BOM + lines.join('\r\n') + '\r\n'
}

export function buildDailySalesCsvFilename(
  data: DailySalesTableResponse,
  mode: DailySalesCsvMode,
): string {
  const scopeSlug = data.meta.is_group
    ? 'group'
    : (data.meta.restaurant_name ?? `store-${data.meta.restaurant_id ?? 'own'}`)
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, '-')
        .replace(/^-|-$/g, '') || 'store'
  const basis = data.net ? 'net' : 'gross'
  const modeSlug = data.meta.is_group ? `_${mode}` : ''
  return `daily-sales_${scopeSlug}_${data.from}_${data.to}_${basis}${modeSlug}.csv`
}

export function triggerCsvDownload(filename: string, csvWithBom: string) {
  const content = csvWithBom.startsWith(UTF8_BOM) ? csvWithBom : UTF8_BOM + csvWithBom
  const blob = new Blob([content], { type: 'text/csv;charset=utf-8;' })
  const url = URL.createObjectURL(blob)
  const a = document.createElement('a')
  a.href = url
  a.download = filename.endsWith('.csv') ? filename : `${filename}.csv`
  document.body.appendChild(a)
  a.click()
  a.remove()
  setTimeout(() => URL.revokeObjectURL(url), 1000)
}
