import type { Lang } from '@/lib/i18n'
import type { PriceAlert, PriceOutlier } from '@/lib/analytics'

export type AlertFilterMode = 'all' | 'same' | 'switch'

const NBSP = '\u00A0'

/** Display label for a normalized purchase unit (kg, l, db -> 件/db/pcs, or exact pack unit). */
export function formatStdUnit(stdUnit: string | null | undefined, lang: Lang): string {
  const u = (stdUnit ?? '').trim()
  if (!u) return '—'
  if (u === 'db') return lang === 'zh' ? '件' : lang === 'hu' ? 'db' : 'pcs'
  return u
}

/** Standardized unit price suffix, e.g. "Ft/kg", "Ft/l", "Ft/件", "Ft/550ml". */
export function formatPriceUnit(stdUnit: string | null | undefined, lang: Lang): string {
  return `Ft/${formatStdUnit(stdUnit, lang)}`
}

/** Format a numeric unit price without trailing "Ft" (keeps 1 decimal when <100, integer when >=100). */
export function formatUnitAmount(n: number | null | undefined): string {
  if (n == null || !Number.isFinite(n)) return '—'
  const digits = Math.abs(n) >= 100 ? 0 : 1
  return new Intl.NumberFormat('hu-HU', { maximumFractionDigits: digits }).format(
    digits === 0 ? Math.round(n) : Math.round(n * 10) / 10,
  )
}

/** Signed percentage string (e.g. "+22.0%"). */
export function formatSignedPct(pct: number | null | undefined): string {
  if (pct == null || !Number.isFinite(pct)) return '—'
  const sign = pct > 0 ? '+' : ''
  return `${sign}${pct.toFixed(1)}%`
}

/** Signed integer HUF string (e.g. "+292 669 Ft"). */
export function formatSignedHuf(amount: number | null | undefined): string {
  if (amount == null || !Number.isFinite(amount)) return '—'
  const rounded = Math.round(amount)
  const sign = rounded > 0 ? '+' : rounded < 0 ? '−' : ''
  const abs = new Intl.NumberFormat('hu-HU', { maximumFractionDigits: 0 }).format(Math.abs(rounded))
  return `${sign}${abs}${NBSP}Ft`
}

/** Compact outlier ratio label (e.g. "10.0×", "0.16×", "1056×", "<0.01×"). */
export function formatOutlierRatio(ratio: number | null | undefined): string {
  if (ratio == null || !Number.isFinite(ratio)) return '—'
  if (ratio > 0 && ratio < 0.01) return '<0.01×'
  if (ratio >= 100) return `${Math.round(ratio)}×`
  if (ratio >= 10) return `${ratio.toFixed(1)}×`
  return `${ratio.toFixed(2)}×`
}

/** Filter alerts by same-supplier vs supplier-switch mode while preserving cost-impact DESC order. */
export function filterPriceAlerts(alerts: PriceAlert[], mode: AlertFilterMode): PriceAlert[] {
  const filtered =
    mode === 'same' ? alerts.filter(a => !a.supplier_changed)
    : mode === 'switch' ? alerts.filter(a => a.supplier_changed)
    : [...alerts]
  return filtered.sort((a, b) =>
    (b.est_cost_impact ?? 0) - (a.est_cost_impact ?? 0)
    || (b.pct_change ?? 0) - (a.pct_change ?? 0),
  )
}

/** Summarize alert & outlier counts plus estimated 90d extra spend for same-supplier hikes. */
export function summarizePriceAlerts(alerts: PriceAlert[], outliers: PriceOutlier[]) {
  let sameCount = 0
  let switchCount = 0
  let totalExtraCost = 0
  let sameSupplierExtraCost = 0
  for (const a of alerts) {
    const impact = Math.max(0, Number(a.est_cost_impact) || 0)
    totalExtraCost += impact
    if (a.supplier_changed) {
      switchCount += 1
    } else {
      sameCount += 1
      sameSupplierExtraCost += impact
    }
  }
  return {
    total: alerts.length,
    sameCount,
    switchCount,
    outlierCount: outliers.length,
    totalExtraCost: Math.round(totalExtraCost),
    sameSupplierExtraCost: Math.round(sameSupplierExtraCost),
  }
}

/** Human-readable supplier display (shows "old → new" on supplier switch). */
export function formatSupplierLabel(alert: Pick<PriceAlert, 'supplier_changed' | 'baseline_supplier' | 'last_supplier'>): string {
  const cur = alert.last_supplier?.trim() || '—'
  if (alert.supplier_changed && alert.baseline_supplier?.trim() && alert.baseline_supplier.trim() !== cur) {
    return `${alert.baseline_supplier.trim()} → ${cur}`
  }
  return cur
}
