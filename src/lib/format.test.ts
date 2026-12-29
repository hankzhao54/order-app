import { describe, expect, it } from 'vitest'
import {
  fmtPct,
  formatNumber,
  formatSupplierName,
  huf,
  hufUnit,
  num,
  numExact,
  qtyUnit,
  setFormatLocale,
} from './format'

describe('format.ts — unified decimal separator by language & NBSP thousand grouping', () => {
  it('uses dot in zh/en and comma in hu, with NBSP thousand separators in all languages', () => {
    expect(formatNumber(20282203.639, { maxDecimals: 2, lang: 'zh' })).toBe('20\u00A0282\u00A0203.64')
    expect(formatNumber(20282203.639, { maxDecimals: 2, lang: 'en' })).toBe('20\u00A0282\u00A0203.64')
    expect(formatNumber(20282203.639, { maxDecimals: 2, lang: 'hu' })).toBe('20\u00A0282\u00A0203,64')

    expect(num(5561.971, 2, 'zh')).toBe('5\u00A0561.97')
    expect(num(5561.971, 2, 'hu')).toBe('5\u00A0561,97')
    expect(numExact(5561.971, 'zh')).toBe('5\u00A0561.971')
    expect(numExact(5561.971, 'hu')).toBe('5\u00A0561,971')
  })

  it('caps list quantities to 2 decimals by default and trims trailing zeros', () => {
    expect(qtyUnit(1246500, 'g', 2, 'zh')).toBe('1\u00A0246\u00A0500\u00A0g')
    expect(qtyUnit(170945.9576, 'g', 2, 'zh')).toBe('170\u00A0945.96\u00A0g')
    expect(qtyUnit(170945.9576, 'g', 2, 'hu')).toBe('170\u00A0945,96\u00A0g')
    expect(qtyUnit(10.0, 'kg', 2, 'en')).toBe('10\u00A0kg')
  })

  it('formats HUF and unit HUF consistently with language decimal separator', () => {
    expect(huf(4986000, 'zh')).toBe('4\u00A0986\u00A0000\u00A0Ft')
    expect(huf(8438, 'en')).toBe('8\u00A0438\u00A0Ft')
    expect(hufUnit(0.34, 'zh')).toBe('0.34\u00A0Ft')
    expect(hufUnit(0.34, 'en')).toBe('0.34\u00A0Ft')
    expect(hufUnit(0.34, 'hu')).toBe('0,34\u00A0Ft')
    expect(hufUnit(26.23, 'zh')).toBe('26.2\u00A0Ft')
    expect(hufUnit(26.23, 'hu')).toBe('26,2\u00A0Ft')
    expect(hufUnit(3828.88, 'zh')).toBe('3\u00A0829\u00A0Ft')
    expect(hufUnit(4, 'zh')).toBe('4\u00A0Ft')
    expect(hufUnit(0.005, 'zh')).toBe('0.005\u00A0Ft')
  })

  it('respects setFormatLocale when lang argument is omitted', () => {
    setFormatLocale('hu')
    expect(hufUnit(0.34)).toBe('0,34\u00A0Ft')
    expect(fmtPct(22.5, 1)).toBe('22,5%')
    setFormatLocale('zh')
    expect(hufUnit(0.34)).toBe('0.34\u00A0Ft')
    expect(fmtPct(22.5, 1)).toBe('22.5%')
    setFormatLocale('en')
    expect(hufUnit(0.34)).toBe('0.34\u00A0Ft')
    expect(fmtPct(22.5, 1)).toBe('22.5%')
  })

  it('normalizes missing or placeholder supplier names in zh/hu/en', () => {
    for (const empty of [null, undefined, '', '   ', '—', '-', '–']) {
      expect(formatSupplierName(empty, 'zh')).toBe('未填供应商')
      expect(formatSupplierName(empty, 'hu')).toBe('Beszállító nincs megadva')
      expect(formatSupplierName(empty, 'en')).toBe('Supplier not specified')
    }
    expect(formatSupplierName('Yoda-Jonny Kft.', 'zh')).toBe('Yoda-Jonny Kft.')
  })
})
