// Human-readable text for the "problem items" board (经营总览 → 库存对账与数据体检 → 问题物料清单).
//
// The board must NEVER show an internal code, DB enum, Hungarian doc-type or a raw English log line.
// The backend (analytics.dq_items) already folds every source code into a small set of canonical
// issue keys and hands us STRUCTURED numeric params; here we turn (code, params) into a sentence in
// zh / hu / en. Every known code has text in all three languages (asserted by dqText.test.ts); an
// unrecognised code falls back to a generic readable line (the raw code goes to the console only).
import type { Lang } from '@/lib/i18n'
import { formatNumber, huf, hufUnit, qtyUnit } from '@/lib/format'
import type { DqIssue } from '@/lib/analytics'

// Severity → plain words (no P0/P1/P2 on screen).  P0 严重 / P1 需核对 / P2 提示
export const SEVERITY_LABEL: Record<'P0' | 'P1' | 'P2', Record<Lang, string>> = {
  P0: { zh: '严重', hu: 'Súlyos', en: 'Severe' },
  P1: { zh: '需核对', hu: 'Ellenőrizendő', en: 'Needs check' },
  P2: { zh: '提示', hu: 'Megjegyzés', en: 'Notice' },
}

// Every raw code the backend can emit (ETL dq.py + analytics.rebuild_dq_flags) → its canonical key.
// Kept here as the single source of truth the coverage test checks against dq.py / migration 012.
export const RAW_TO_CANONICAL: Record<string, string> = {
  // analytics.rebuild (migration 012)
  huge_unit_value: 'stock_value_high',
  unit_price_suspect: 'unit_price_abnormal',
  negative_stock: 'negative_stock',
  sold_without_recipe: 'sold_without_recipe',
  receipt_imbalance: 'receipt_imbalance',
  // fruitsys ETL (etl/fruitsys/fruitsys_etl/dq.py)
  STOCK_VALUE_EXTREME: 'stock_value_high',
  UNIT_PRICE_ANOMALY_G_ML: 'unit_price_abnormal',
  NEGATIVE_STOCK_EXTREME: 'negative_stock',
  QTY_EXTREME_KG_L: 'qty_extreme',
  RECEIPT_TOTAL_DEVIATION: 'receipt_imbalance',
  CONSUMPTION_VARIANCE: 'consumption_variance',
}

// Subject-type (entity) enums → plain words.
export const SUBJECT_LABEL: Record<string, Record<Lang, string>> = {
  material: { zh: '物料', hu: 'Alapanyag', en: 'Material' },
  product: { zh: '菜品', hu: 'Termék', en: 'Product' },
  receipt: { zh: '小票', hu: 'Nyugta', en: 'Receipt' },
}

const SMALL_UNITS = new Set(['g', 'gr', 'gramm', 'ml'])

type P = DqIssue['params']
const unitPriceThreshold = (p: P) => (SMALL_UNITS.has((p.price_unit || p.unit || '').toLowerCase()) ? 50 : 100_000)
const u = (p: P) => p.price_unit || p.unit || ''

// One builder per canonical code, per language. Falls back to a generic line for unknown codes.
type Builder = (p: P) => string
const CANONICAL: Record<string, Record<Lang, Builder>> = {
  stock_value_high: {
    zh: p => `库存金额过高：${huf(p.value ?? 0, 'zh')}，超过 ${huf(2_000_000, 'zh')}`,
    hu: p => `Túl magas készletérték: ${huf(p.value ?? 0, 'hu')} (${huf(2_000_000, 'hu')} felett)`,
    en: p => `Stock value too high: ${huf(p.value ?? 0, 'en')} (over ${huf(2_000_000, 'en')})`,
  },
  unit_price_abnormal: {
    zh: p => {
      if (p.price_source === 'last_only') return '最近进货录入单价异常（疑单位错配），未计入当前账面估值'
      if (p.price_source === 'qty_nonpositive' || p.unit_price == null) return '单价异常（疑单位错配），当前账面数量 ≤ 0'
      return `单价异常（疑单位错配）：每 ${u(p)} ${hufUnit(p.unit_price, 'zh')}，正常应低于 ${huf(unitPriceThreshold(p), 'zh')}`
    },
    hu: p => {
      if (p.price_source === 'last_only') return 'Utolsó beszerzési egységár gyanús (mértékegység-hiba?), a jelenlegi könyv szerinti értéket nem torzítja'
      if (p.price_source === 'qty_nonpositive' || p.unit_price == null) return 'Rendellenes egységár (mértékegység-hiba?), könyv szerinti mennyiség ≤ 0'
      return `Rendellenes egységár (lehet mértékegység-hiba): ${hufUnit(p.unit_price, 'hu')}/${u(p)}, ${huf(unitPriceThreshold(p), 'hu')} alatt kellene`
    },
    en: p => {
      if (p.price_source === 'last_only') return 'Last purchase unit price looks abnormal (unit mismatch?); current book valuation is unaffected'
      if (p.price_source === 'qty_nonpositive' || p.unit_price == null) return 'Abnormal unit price (unit mismatch?), current book qty ≤ 0'
      return `Abnormal unit price (unit mismatch?): ${hufUnit(p.unit_price, 'en')}/${u(p)} — should be under ${huf(unitPriceThreshold(p), 'en')}`
    },
  },
  negative_stock: {
    zh: p => `负库存：账面 ${qtyUnit(p.qty ?? 0, p.unit, 2, 'zh')}`,
    hu: p => `Negatív készlet: ${qtyUnit(p.qty ?? 0, p.unit, 2, 'hu')} könyv szerint`,
    en: p => `Negative stock: ${qtyUnit(p.qty ?? 0, p.unit, 2, 'en')} on book`,
  },
  qty_extreme: {
    zh: p => `数量异常偏大：账面 ${qtyUnit(p.qty ?? 0, p.unit, 2, 'zh')}`,
    hu: p => `Szélsőséges mennyiség: ${qtyUnit(p.qty ?? 0, p.unit, 2, 'hu')} könyv szerint`,
    en: p => `Extreme quantity: ${qtyUnit(p.qty ?? 0, p.unit, 2, 'en')} on book`,
  },
  sold_without_recipe: {
    zh: p => `在售但缺配方/成本${p.category ? `（${p.category}）` : ''}，售价 ${huf(p.value ?? 0, 'zh')}`,
    hu: p => `Menün, recept/költség nélkül${p.category ? ` (${p.category})` : ''}; ár ${huf(p.value ?? 0, 'hu')}`,
    en: p => `On menu, no recipe/cost${p.category ? ` (${p.category})` : ''}; price ${huf(p.value ?? 0, 'en')}`,
  },
  receipt_imbalance: {
    zh: p => `小票金额不平：合计 ${huf(p.value ?? 0, 'zh')}${p.pct != null ? `，偏差 ${formatNumber(p.pct, { maxDecimals: 1, lang: 'zh' })}%` : ''}`,
    hu: p => `A nyugta nem stimmel: összeg ${huf(p.value ?? 0, 'hu')}${p.pct != null ? `, ${formatNumber(p.pct, { maxDecimals: 1, lang: 'hu' })}% eltérés` : ''}`,
    en: p => `Receipt does not add up: total ${huf(p.value ?? 0, 'en')}${p.pct != null ? `, ${formatNumber(p.pct, { maxDecimals: 1, lang: 'en' })}% off` : ''}`,
  },
  consumption_variance: {
    zh: p => `用量差异偏大${p.pct != null ? `：${formatNumber(p.pct, { maxDecimals: 1, lang: 'zh' })}%` : ''}`,
    hu: p => `Nagy fogyáseltérés${p.pct != null ? `: ${formatNumber(p.pct, { maxDecimals: 1, lang: 'hu' })}%` : ''}`,
    en: p => `High consumption variance${p.pct != null ? `: ${formatNumber(p.pct, { maxDecimals: 1, lang: 'en' })}%` : ''}`,
  },
}

const GENERIC: Record<Lang, (raw?: string) => string> = {
  zh: raw => `数据异常（${raw || '未知类型'}），详情见系统日志`,
  hu: raw => `Adatminőségi hiba (${raw || 'ismeretlen'}) — részletek a naplóban`,
  en: raw => `Data-quality issue (${raw || 'unknown'}) — see logs`,
}

/** Localised one-line explanation for a single issue. Unknown codes → generic line (never raw text). */
export function issueText(issue: DqIssue, lang: Lang): string {
  const b = CANONICAL[issue.code]?.[lang]
  if (b) return b(issue.params)
  if (issue.code !== 'other') {
    // a known canonical without text would be a bug — surface the raw code to the console only
    console.warn('[dqText] no template for canonical code', issue.code, issue.params?.raw_code)
  }
  return GENERIC[lang](issue.params?.raw_code)
}

export function severityText(sev: 'P0' | 'P1' | 'P2', lang: Lang): string {
  return SEVERITY_LABEL[sev][lang]
}
