import { BUSINESS_TZ } from './dates'
import type { Lang } from './i18n'

let currentLang: Lang = 'en'
let currentLocale = 'en-GB'

export function setFormatLocale(lang: string) {
  currentLang = lang === 'hu' ? 'hu' : lang === 'zh' ? 'zh' : 'en'
  currentLocale = currentLang === 'hu' ? 'hu-HU' : currentLang === 'zh' ? 'zh-CN' : 'en-GB'
}

export function getFormatLang(): Lang {
  return currentLang
}

// A no-break space binds a unit to its number and serves as the site-wide thousand separator
// across zh / hu / en so figures never wrap apart or mix grouping styles.
const NBSP = '\u00A0'

export interface FormatNumberOptions {
  maxDecimals?: number
  minDecimals?: number
  lang?: Lang
  /** Group integer digits with NBSP when |value| >= groupFrom (default 1000). */
  groupFrom?: number
}

/**
 * Single source of truth for site-wide numeric formatting:
 * - Decimal separator: `.` in zh & en, `,` in hu.
 * - Thousand separator: NBSP (`\u00A0`) in all languages.
 * - Trims trailing decimal zeros down to `minDecimals`.
 */
export function formatNumber(
  n: number | string | null | undefined,
  opts?: FormatNumberOptions,
): string {
  if (n == null || n === '') return ''
  const v = Number(n)
  if (!Number.isFinite(v)) return String(n)
  const lang = opts?.lang ?? currentLang
  const decSep = lang === 'hu' ? ',' : '.'
  const maxDec = Math.max(0, opts?.maxDecimals ?? 2)
  const minDec = Math.max(0, Math.min(maxDec, opts?.minDecimals ?? 0))
  const groupFrom = opts?.groupFrom ?? 1000

  const factor = 10 ** maxDec
  const roundedRaw = Math.round(v * factor) / factor
  const rounded = Object.is(roundedRaw, -0) ? 0 : roundedRaw
  const neg = rounded < 0
  const abs = Math.abs(rounded)

  const fixed = maxDec > 0 ? abs.toFixed(maxDec) : String(Math.round(abs))
  const parts = fixed.split('.')
  let intPart = parts[0]
  let decPart = parts[1] ?? ''
  if (decPart.length > 0) {
    let end = decPart.length
    while (end > minDec && decPart[end - 1] === '0') end--
    decPart = decPart.slice(0, end)
  }
  if (abs >= groupFrom) {
    intPart = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, NBSP)
  }
  const sign = neg ? '-' : ''
  return decPart.length > 0 ? `${sign}${intPart}${decSep}${decPart}` : `${sign}${intPart}`
}

/** Concise list/table number (defaults to at most 2 decimals, unified decimal & NBSP thousands). */
export function num(n: number | string | null | undefined, maxDecimals = 2, lang?: Lang): string {
  return formatNumber(n, { maxDecimals, lang })
}

/** Higher-precision quantity (up to 3 decimals) for detail views that need exact fractions. */
export function numExact(n: number | string | null | undefined, lang?: Lang): string {
  return formatNumber(n, { maxDecimals: 3, lang })
}

export function qtyUnit(q: number | string | null | undefined, unit?: string | null, maxDecimals = 2, lang?: Lang): string {
  const s = num(q, maxDecimals, lang)
  return unit ? `${s}${NBSP}${unit}` : s
}

export function huf(n: number, lang?: Lang): string {
  return formatNumber(Math.round(n), { maxDecimals: 0, lang }) + NBSP + 'Ft'
}

/** Price per small unit (e.g. per gram): keeps decimals when the amount is small, unified by language. */
export function hufUnit(n: number, lang?: Lang): string {
  const abs = Math.abs(n)
  const d = abs >= 100 ? 0 : abs >= 1 ? 1 : abs >= 0.05 ? 2 : 3
  return formatNumber(n, { maxDecimals: d, lang }) + NBSP + 'Ft'
}

/** Percentage formatted with language-appropriate decimal separator (e.g. "22.0%" / "22,0%"). */
export function fmtPct(n: number, decimals = 1, lang?: Lang): string {
  return formatNumber(n, { maxDecimals: decimals, minDecimals: decimals, lang }) + '%'
}

const MISSING_SUPPLIER: Record<Lang, string> = {
  zh: '未填供应商',
  hu: 'Beszállító nincs megadva',
  en: 'Supplier not specified',
}

/** Normalize blank / placeholder ("—", "-") supplier names to a clear localized label. */
export function formatSupplierName(name: string | null | undefined, lang?: Lang): string {
  const trimmed = (name ?? '').trim()
  if (!trimmed || trimmed === '—' || trimmed === '-' || trimmed === '–') {
    return MISSING_SUPPLIER[lang ?? currentLang]
  }
  return trimmed
}

export function fmtDate(d: string | Date | null | undefined): string {
  if (!d) return '—'
  const date = typeof d === 'string' && d.length === 10 ? new Date(d + 'T12:00:00Z') : new Date(d)
  return new Intl.DateTimeFormat(currentLocale, { timeZone: BUSINESS_TZ, day: '2-digit', month: 'short', year: 'numeric' }).format(date)
}

export function fmtShortDate(d: string | Date | null | undefined): string {
  if (!d) return '—'
  const date = typeof d === 'string' && d.length === 10 ? new Date(d + 'T12:00:00Z') : new Date(d)
  return new Intl.DateTimeFormat(currentLocale, { timeZone: BUSINESS_TZ, day: 'numeric', month: 'short' }).format(date)
}

export function fmtDateTime(d: string | Date | null | undefined): string {
  if (!d) return '—'
  return new Intl.DateTimeFormat(currentLocale, {
    timeZone: BUSINESS_TZ, day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit',
  }).format(new Date(d))
}

export function fmtDuration(ms: number): string {
  const h = ms / 36e5
  if (h < 1) return `${Math.round(h * 60)} min`
  if (h < 48) return `${formatNumber(h, { maxDecimals: 1, minDecimals: 1 })} h`
  return `${formatNumber(h / 24, { maxDecimals: 1, minDecimals: 1 })} d`
}

export function matches(haystack: Array<string | null | undefined>, needle: string): boolean {
  const n = needle.trim().toLowerCase()
  if (!n) return true
  return haystack.some(h => (h || '').toLowerCase().includes(n))
}
