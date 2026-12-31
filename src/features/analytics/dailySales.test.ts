import { describe, expect, it } from 'vitest'
import type { DailySalesTableResponse } from '@/lib/analytics'
import { useL } from './labels'
import {
  CSV_DELIMITER,
  UTF8_BOM,
  buildDailySalesCsv,
  buildDailySalesCsvFilename,
  fillTemplate,
  formatCsvNumber,
  formatDailyDate,
  formatWowDisplay,
  sanitizeCsvText,
  serializeCsvCell,
  spansMultipleYears,
} from './dailySales'

function sampleResponse(overrides?: Partial<DailySalesTableResponse>): DailySalesTableResponse {
  return {
    from: '2026-12-24',
    to: '2026-12-29',
    net: true,
    latest_complete_date: '2026-12-29',
    rows: [
      {
        business_date: '2026-12-29',
        dow: 2,
        status: 'open',
        open_store_count: 4,
        unclosed_store_count: 0,
        closed_store_count: 0,
        no_data_store_count: 0,
        revenue: 2828240,
        wow_pct: 24.2,
        wow_prev_revenue: 2277542,
        wow_prev_status: 'open',
        wow_store_mismatch: false,
        wow_prev_open_store_count: 4,
        receipts: 283,
        guests: 862,
        rev_per_guest: 3281,
        discount: 25763,
        storno_receipts: 1,
        storno_rate: 0.35,
        missing_guest_receipts: 5,
        stores: [
          {
            restaurant_id: 1,
            restaurant_name: '101 Tigris',
            status: 'open',
            revenue: 1244885,
            wow_pct: 23.4,
            wow_prev_revenue: 1008834,
            wow_prev_status: 'open',
            receipts: 114,
            guests: 347,
            rev_per_guest: 3588,
            discount: 12957,
            storno_receipts: 0,
            storno_rate: 0,
            missing_guest_receipts: 0,
          },
          {
            restaurant_id: 2,
            restaurant_name: '101 Neo',
            status: 'open',
            revenue: 431315,
            wow_pct: -4.5,
            wow_prev_revenue: 451639,
            wow_prev_status: 'open',
            receipts: 50,
            guests: 110.5,
            rev_per_guest: 3903,
            discount: -890, // legacy negative rounding discount must remain a real number!
            storno_receipts: 0,
            storno_rate: 0,
            missing_guest_receipts: 2,
          },
        ],
      },
      {
        business_date: '2026-12-26',
        dow: 6,
        status: 'open',
        open_store_count: 1,
        unclosed_store_count: 0,
        closed_store_count: 3,
        no_data_store_count: 0,
        revenue: 340243,
        wow_pct: -86.0,
        wow_prev_revenue: 2429720,
        wow_prev_status: 'open',
        wow_store_mismatch: true,
        wow_prev_open_store_count: 4,
        receipts: 77,
        guests: 285,
        rev_per_guest: 1194,
        discount: 9997,
        storno_receipts: 0,
        storno_rate: 0,
        missing_guest_receipts: 0,
        stores: [],
      },
      {
        business_date: '2026-12-25',
        dow: 5,
        status: 'closed',
        open_store_count: 0,
        unclosed_store_count: 0,
        closed_store_count: 4,
        no_data_store_count: 0,
        revenue: null,
        wow_pct: null,
        wow_prev_revenue: 2461862,
        wow_prev_status: 'open',
        wow_store_mismatch: false,
        wow_prev_open_store_count: 4,
        receipts: null,
        guests: null,
        rev_per_guest: null,
        discount: null,
        storno_receipts: null,
        storno_rate: null,
        missing_guest_receipts: 0,
        stores: [],
      },
    ],
    totals: {
      revenue: 3168483,
      revenue_net: 3168483,
      revenue_gross: 3571592,
      receipts: 360,
      guests: 1147,
      guests_exact: 1147,
      rev_per_guest: 2762,
      discount: 35760,
      storno_receipts: 1,
      storno_rate: 0.28,
      receipts_with_guests: 355,
      missing_guest_receipts: 5,
      missing_guest_pct: 1.4,
    },
    daily_avg: {
      open_days: 2,
      revenue: 1584242,
      receipts: 180.0,
      guests: 573.5,
      rev_per_guest: 2762,
      discount: 17880,
      storno_receipts: 0.5,
      storno_rate: 0.28,
    },
    meta: {
      calendar_days: 3,
      open_days: 2,
      closed_days: 1,
      unclosed_days: 0,
      no_data_days: 0,
      is_group: true,
      store_count: 4,
      restaurant_id: null,
      restaurant_name: null,
      discount_basis: 'gross',
      discount_includes_internal: true,
      per_guest_basis: 'heatmap_all_valid_with_guests',
    },
    ...overrides,
  }
}

describe('dailySales helpers & CSV export', () => {
  it('neutralizes formula-injection prefixes in text cells (=, +, -, @, tab, CR)', () => {
    expect(sanitizeCsvText('=SUM(A1:A5)')).toBe("'=SUM(A1:A5)")
    expect(sanitizeCsvText('+cmd|"/c calc"')).toBe("'+cmd|\"/c calc\"")
    expect(sanitizeCsvText('-1+1')).toBe("'-1+1")
    expect(sanitizeCsvText('@SUM(1,2)')).toBe("'@SUM(1,2)")
    expect(sanitizeCsvText('\t=1+1')).toBe("'\t=1+1")
    expect(sanitizeCsvText('\r=1+1')).toBe("'\r=1+1")
    expect(sanitizeCsvText('101 Bistro')).toBe('101 Bistro')
    expect(sanitizeCsvText('停业')).toBe('停业')
    expect(sanitizeCsvText('Üzletvezető')).toBe('Üzletvezető')
  })

  it('keeps negative numbers as genuine numeric cells (never prefixed with apostrophe)', () => {
    expect(formatCsvNumber(-890, 0)).toBe('-890')
    expect(formatCsvNumber(-86.0, 1)).toBe('-86')
    expect(formatCsvNumber(-4.5, 1)).toBe('-4,5')
    expect(formatCsvNumber(0.35, 2)).toBe('0,35')
    expect(formatCsvNumber(110.5, 2)).toBe('110,5')
    expect(formatCsvNumber(null, 0)).toBe('')
    expect(formatCsvNumber(undefined, 2)).toBe('')
    expect(serializeCsvCell({ kind: 'number', value: -890, maxDecimals: 0 })).toBe('-890')
    expect(serializeCsvCell({ kind: 'number', value: -12.5, maxDecimals: 1 })).toBe('-12,5')
    expect(serializeCsvCell({ kind: 'text', value: '=1;2' })).toBe('"\'=1;2"')
  })

  it('builds UTF-8 BOM semicolon CSV with Chinese & Hungarian text intact and empty numeric cells for closed days', () => {
    const Lzh = useL('zh')
    const data = sampleResponse()
    const csv = buildDailySalesCsv(data, { mode: 'summary', lang: 'zh', L: Lzh })

    // UTF-8 BOM at byte 0 & CRLF line endings
    expect(csv.startsWith(UTF8_BOM)).toBe(true)
    expect(csv).toContain('\r\n')
    const lines = csv.slice(1).trim().split('\r\n')

    // Header + 3 day rows + Totals + Daily Avg = 6 lines
    expect(lines).toHaveLength(6)
    expect(lines[0]).toContain(`营业额 (不含税, Ft)${CSV_DELIMITER}`)
    expect(lines[0]).toContain(`折扣总额 (含税, Ft)`)

    // 2026-12-26 mismatch row: negative WoW stays numeric (-86), mismatch note fully resolved (no {total})
    const cols26 = lines[2].split(CSV_DELIMITER)
    expect(cols26[0]).toBe('2026-12-26')
    expect(cols26[5]).toBe('-86')
    expect(cols26[6]).toBe('营业门店不同（1/4 店 vs 上周 4/4 店）')

    // 2026-12-25 closed day: numeric cells are empty (NOT 0!)
    const cols25 = lines[3].split(CSV_DELIMITER)
    expect(cols25[0]).toBe('2026-12-25')
    expect(cols25[3]).toBe('停业')
    expect(cols25[4]).toBe('') // revenue
    expect(cols25[7]).toBe('') // receipts
    expect(cols25[8]).toBe('') // guests

    // Hungarian locale export check
    const Lhu = useL('hu')
    const csvHu = buildDailySalesCsv(data, { mode: 'summary', lang: 'hu', L: Lhu })
    expect(csvHu.startsWith(UTF8_BOM)).toBe(true)
    expect(csvHu).toContain('Üzleti nap;Hét napja;')
    expect(csvHu).toContain('Zárva')
    expect(csvHu).toContain('0,35')
  })

  it('includes store rows with explicit Level column in with_stores mode and protects store names from formula injection', () => {
    const Lzh = useL('zh')
    const data = sampleResponse()
    data.rows[0].stores[0].restaurant_name = '=EVIL_STORE'
    const csv = buildDailySalesCsv(data, { mode: 'with_stores', lang: 'zh', L: Lzh })
    const lines = csv.slice(1).trim().split('\r\n')

    // Header + 3 day rows + 2 store rows under day 0 + Totals + Daily Avg = 8 lines
    expect(lines).toHaveLength(8)
    // Evil store name escaped, negative discount (-890) preserved as number, fractional guests (110.5) rounded to integer (111)!
    expect(lines[2]).toContain("'=EVIL_STORE")
    expect(lines[3]).toContain(';-890;')
    expect(lines[3]).toContain(';-4,5;')
    expect(lines[3]).toContain(';111;')
    // Daily Avg guests retains 1 decimal (573,5)
    expect(lines[7]).toContain(';573,5;')
  })

  it('replaces repeated placeholders and ensures zero { or } characters in any exported CSV cell across zh, hu, en', () => {
    expect(fillTemplate('营业门店不同（{cur}/{total} 店 vs 上周 {prev}/{total} 店）', { cur: 1, prev: 4, total: 4 })).toBe(
      '营业门店不同（1/4 店 vs 上周 4/4 店）',
    )

    const data = sampleResponse()
    // Also add fractional daily guests & an unclosed row to exercise every template path
    data.rows[0].guests = 618.99
    data.rows.push({
      ...data.rows[2],
      business_date: '2026-12-30',
      dow: 3,
      status: 'unclosed',
      open_store_count: 0,
      unclosed_store_count: 1,
      closed_store_count: 3,
    })

    for (const lang of ['zh', 'hu', 'en'] as const) {
      const L = useL(lang)
      for (const mode of ['summary', 'with_stores'] as const) {
        const csv = buildDailySalesCsv(data, { mode, lang, L })
        const lines = csv.slice(1).trim().split('\r\n')
        for (const line of lines) {
          for (const cell of line.split(CSV_DELIMITER)) {
            expect(cell, `Unreplaced placeholder in ${lang}/${mode}: ${cell}`).not.toMatch(/[{}]/)
          }
        }
        // Day row with 618.99 guests must export rounded integer 619 (not 618,99)
        expect(lines[1]).toContain(';619;')
        expect(lines[1]).not.toContain('618,99')
        // Mismatch note must contain 1/4 and 4/4
        expect(csv).toContain('1/4')
        expect(csv).toContain('4/4')
      }
    }
  })

  it('formats dates with weekday & detects multi-year ranges cleanly', () => {
    expect(spansMultipleYears('2026-11-30', '2026-12-29')).toBe(false)
    expect(spansMultipleYears('2025-12-30', '2026-12-29')).toBe(true)
    expect(formatDailyDate('2026-12-29', 2, 'zh', false)).toBe('12-29 周二')
    expect(formatDailyDate('2025-12-29', 1, 'zh', true)).toBe('2025-12-29 周一')
    expect(formatDailyDate('2026-12-29', 2, 'hu', false)).toBe('12-29 Ked')
  })

  it('formats WoW with non-color directional symbols', () => {
    expect(formatWowDisplay(12.3, 'zh')).toEqual({ text: '▲ +12.3%', dir: 'up' })
    expect(formatWowDisplay(-4.5, 'hu')).toEqual({ text: '▼ -4,5%', dir: 'down' })
    expect(formatWowDisplay(0, 'en')).toEqual({ text: '0.0%', dir: 'flat' })
    expect(formatWowDisplay(null, 'zh')).toEqual({ text: '—', dir: 'none' })
  })

  it('builds deterministic CSV filenames', () => {
    const data = sampleResponse()
    expect(buildDailySalesCsvFilename(data, 'summary')).toBe(
      'daily-sales_group_2026-12-24_2026-12-29_net_summary.csv',
    )
    expect(buildDailySalesCsvFilename(data, 'with_stores')).toBe(
      'daily-sales_group_2026-12-24_2026-12-29_net_with_stores.csv',
    )
    const single = sampleResponse({
      net: false,
      meta: { ...data.meta, is_group: false, restaurant_id: 3, restaurant_name: '101 Bistro' },
    })
    expect(buildDailySalesCsvFilename(single, 'summary')).toBe(
      'daily-sales_101-bistro_2026-12-24_2026-12-29_gross.csv',
    )
  })
})
