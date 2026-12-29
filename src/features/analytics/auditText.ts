import type { Lang } from '@/lib/i18n'
import { formatNumber, huf, num } from '@/lib/format'

const NBSP = '\u00A0'

function fmtIntString(raw: string, lang: Lang): string {
  const v = Number(raw)
  return Number.isFinite(v) ? num(v, 2, lang) : raw
}

function fmtMoney(raw: string, lang: Lang): string {
  const v = Number(raw)
  return Number.isFinite(v) ? huf(v, lang) : `${raw}${NBSP}Ft`
}

/**
 * Humanize and localize the daily-audit (R1–R4) detail string returned by `analytics.audit()`,
 * ensuring numbers follow the active language decimal & NBSP thousand grouping and no raw
 * English fragments leak into Chinese or Hungarian views.
 */
export function formatAuditDetail(rule: string, detail: string, lang: Lang): string {
  if (!detail) return '—'

  // R1: "123456 Ft gross"
  const r1 = detail.match(/^(-?\d+(?:\.\d+)?)\s+Ft\s+gross$/i)
  if (rule === 'R1' || r1) {
    if (r1) {
      const amt = fmtMoney(r1[1], lang)
      if (lang === 'zh') return `含税营业额 ${amt}`
      if (lang === 'hu') return `${amt} bruttó`
      return `${amt} gross`
    }
  }

  // R2: "2450 -> 2990 Ft/kg (+22.0%, +292669 Ft/90d)"
  const r2 = detail.match(/^(-?\d+(?:\.\d+)?)\s*->\s*(-?\d+(?:\.\d+)?)\s*Ft\/([^\s(]+)\s*\(([+-]?\d+(?:\.\d+)?)%,\s*([+-]?\d+(?:\.\d+)?)\s*Ft\/90d\)$/i)
  if (r2) {
    const [, base, curr, unit, pct, impact] = r2
    const pctNum = Number(pct)
    const pctSign = pctNum > 0 ? '+' : ''
    const pctFmt = Number.isFinite(pctNum) ? `${pctSign}${formatNumber(pctNum, { maxDecimals: 1, minDecimals: 1, lang })}` : pct
    const impactNum = Number(impact)
    const impactSign = impactNum > 0 ? '+' : ''
    const unitPer90 = lang === 'zh' ? 'Ft/90天' : lang === 'hu' ? 'Ft/90n' : 'Ft/90d'
    return `${fmtIntString(base, lang)} → ${fmtIntString(curr, lang)}${NBSP}Ft/${unit} (${pctFmt}%, ${impactSign}${fmtIntString(impact, lang)}${NBSP}${unitPer90})`
  }

  // R3: "Citrus Dressing_KK: qty 13600, value 3477367 Ft"
  const r3 = detail.match(/^(.+?):\s*qty\s+(-?\d+(?:\.\d+)?),\s*value\s+(-?\d+(?:\.\d+)?)\s*Ft$/i)
  if (r3) {
    const [, item, qty, val] = r3
    const q = fmtIntString(qty, lang)
    const v = fmtMoney(val, lang)
    if (lang === 'zh') return `${item}：数量 ${q}，账面值 ${v}`
    if (lang === 'hu') return `${item}: menny. ${q}, érték ${v}`
    return `${item}: qty ${q}, value ${v}`
  }

  // R4: "Main @ 3490 Ft"
  const r4 = detail.match(/^(.+?)\s*@\s*(-?\d+(?:\.\d+)?)\s*Ft$/i)
  if (r4) {
    const [, cat, price] = r4
    return `${cat} · ${fmtMoney(price, lang)}`
  }

  // Generic fallback: group any standalone 4+ digit numbers cleanly
  return detail.replace(/(?<![A-Za-z0-9.,#/-])\d{4,}(?:\.\d+)?(?![A-Za-z0-9.,/-])/g, m => fmtIntString(m, lang))
}
