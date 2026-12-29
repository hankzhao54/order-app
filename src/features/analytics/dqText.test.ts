import { describe, it, expect } from 'vitest'
import { RAW_TO_CANONICAL, SEVERITY_LABEL, SUBJECT_LABEL, issueText, severityText } from './dqText'
import type { Lang } from '@/lib/i18n'
import type { DqIssue } from '@/lib/analytics'

const LANGS: Lang[] = ['zh', 'hu', 'en']

// The complete set of dq codes the backend can store in sync_ops.dq_flags:
//   - analytics.rebuild_dq_flags()  (supabase/migrations/012_sync_ops_and_analytics.sql)
//   - the FruitSys ETL              (etl/fruitsys/fruitsys_etl/dq.py)
// If either side adds a code, this list must grow and the code must get 3-language text — that is
// exactly what this test guards (the boss must never see a raw code / English log line again).
const BACKEND_CODES = [
  // migration 012
  'huge_unit_value', 'negative_stock', 'unit_price_suspect', 'sold_without_recipe', 'receipt_imbalance',
  // etl/fruitsys/fruitsys_etl/dq.py
  'STOCK_VALUE_EXTREME', 'UNIT_PRICE_ANOMALY_G_ML', 'QTY_EXTREME_KG_L',
  'NEGATIVE_STOCK_EXTREME', 'RECEIPT_TOTAL_DEVIATION', 'CONSUMPTION_VARIANCE',
]

const UPPER_CODE = /\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b/   // STOCK_VALUE_EXTREME etc.

const sampleParams: DqIssue['params'] = {
  value: 8_924_473, qty: -5316.67, unit: 'g', unit_price: 8784.25, price_unit: 'g',
  category: 'Leves', pct: 12.5, raw_code: 'SAMPLE',
}

describe('dqText — every backend dq code is readable in zh/hu/en', () => {
  it('maps every known backend code to a canonical issue key', () => {
    for (const code of BACKEND_CODES) {
      expect(RAW_TO_CANONICAL[code], `missing canonical mapping for ${code}`).toBeTruthy()
    }
    // no stray mappings beyond the known backend codes
    expect(Object.keys(RAW_TO_CANONICAL).sort()).toEqual([...BACKEND_CODES].sort())
  })

  it('renders a real, code-free sentence for every code in all three languages', () => {
    for (const raw of BACKEND_CODES) {
      const issue: DqIssue = { code: RAW_TO_CANONICAL[raw], severity: 'P0', params: sampleParams }
      for (const lang of LANGS) {
        const txt = issueText(issue, lang)
        expect(txt.length, `${raw}/${lang} empty`).toBeGreaterThan(0)
        expect(txt, `${raw}/${lang} leaks a raw code`).not.toMatch(UPPER_CODE)
        // must be a dedicated template, not the generic "(unknown)" fallback
        expect(txt, `${raw}/${lang} fell back to generic`).not.toMatch(/未知类型|ismeretlen|unknown/i)
      }
    }
  })

  it('shows a readable generic line (never raw text) for an unknown future code', () => {
    const issue: DqIssue = { code: 'other', severity: 'P1', params: { raw_code: 'BRAND_NEW_CODE' } }
    for (const lang of LANGS) {
      const txt = issueText(issue, lang)
      expect(txt.length).toBeGreaterThan(0)
      // the raw code may appear inside parentheses as a trace id, but there is readable prose around it
      expect(txt.replace('BRAND_NEW_CODE', '').trim().length).toBeGreaterThan(5)
    }
  })

  it('has plain-word severity labels (no P0/P1/P2) in all languages', () => {
    for (const sev of ['P0', 'P1', 'P2'] as const) {
      for (const lang of LANGS) {
        const txt = severityText(sev, lang)
        expect(txt.length).toBeGreaterThan(0)
        expect(txt).not.toMatch(/P[012]/)
      }
      expect(Object.keys(SEVERITY_LABEL[sev]).sort()).toEqual([...LANGS].sort())
    }
  })

  it('has plain-word labels for every subject enum in all languages', () => {
    for (const subj of ['material', 'product', 'receipt']) {
      for (const lang of LANGS) {
        expect(SUBJECT_LABEL[subj]?.[lang], `${subj}/${lang}`).toBeTruthy()
      }
    }
  })
})
