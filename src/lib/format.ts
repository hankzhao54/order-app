import { BUSINESS_TZ } from './dates'

let currentLocale = 'en-GB'
export function setFormatLocale(lang: string) {
  currentLocale = lang === 'hu' ? 'hu-HU' : lang === 'zh' ? 'zh-CN' : 'en-GB'
}

// A no-break space binds a unit to its number so "123 Ft" / "5 kg" never wrap apart,
// even outside tables (cards, inline text). hu-HU already groups digits with U+00A0,
// so the whole figure stays on one line.
const NBSP = '\u00A0'

export function num(n: number | string | null | undefined): string {
  if (n == null || n === '') return ''
  const v = Number(n)
  if (!Number.isFinite(v)) return String(n)
  const rounded = Number.isInteger(v) ? v : Math.round(v * 1000) / 1000
  const s = String(rounded)
  if (Math.abs(rounded) < 10000) return s
  const [intPart, decPart] = s.split('.')
  const grouped = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, NBSP)
  return decPart != null ? `${grouped}.${decPart}` : grouped
}

export function qtyUnit(q: number | string | null | undefined, unit?: string | null): string {
  const s = num(q)
  return unit ? `${s}${NBSP}${unit}` : s
}

export function huf(n: number): string {
  return new Intl.NumberFormat('hu-HU', { maximumFractionDigits: 0 }).format(Math.round(n)) + NBSP + 'Ft'
}

/** Price per small unit (e.g. per gram): keeps decimals when the amount is small. */
export function hufUnit(n: number): string {
  const d = Math.abs(n) >= 100 ? 0 : Math.abs(n) >= 1 ? 1 : 3
  return new Intl.NumberFormat('hu-HU', { maximumFractionDigits: d }).format(n) + NBSP + 'Ft'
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
  if (h < 48) return `${h.toFixed(1)} h`
  return `${(h / 24).toFixed(1)} d`
}

export function matches(haystack: Array<string | null | undefined>, needle: string): boolean {
  const n = needle.trim().toLowerCase()
  if (!n) return true
  return haystack.some(h => (h || '').toLowerCase().includes(n))
}
