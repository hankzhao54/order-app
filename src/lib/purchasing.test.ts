import { describe, expect, it } from 'vitest'
import { describeQty, packPrice, parseQty, priceChange, receiptTotals, stocktakeSummary, unitsFor } from './purchasing'

const fmt = (n: number) => String(n).replace('.', ',')

describe('unitsFor', () => {
  it('puts the stock unit first and drops duplicates / bad packs', () => {
    expect(unitsFor('g', [{ name: '2,5kg', factor: 2500 }, { name: 'g', factor: 1 }, { name: 'x', factor: 0 }]))
      .toEqual([{ name: 'g', factor: 1 }, { name: '2,5kg', factor: 2500 }])
  })
  it('works without a stock unit', () => {
    expect(unitsFor(null, [{ name: 'db', factor: 1 }])).toEqual([{ name: 'db', factor: 1 }])
  })
})

describe('parseQty', () => {
  it('accepts comma decimals', () => { expect(parseQty('2,5')).toBe(2.5); expect(parseQty(' 12 ')).toBe(12) })
  it('rejects junk', () => { expect(parseQty('')).toBeNull(); expect(parseQty('abc')).toBeNull() })
})

describe('receiptTotals', () => {
  it('adds net and VAT per line', () => {
    expect(receiptTotals([{ qty: 2, unit_price_net: 1000, vat_rate: 27 }, { qty: 500, unit_price_net: 3, vat_rate: 5 }]))
      .toEqual({ net: 3500, vat: 615, gross: 4115 })
  })
})

describe('prices', () => {
  it('converts per-unit price to a pack price', () => { expect(packPrice(0.4, 2500)).toBe(1000); expect(packPrice(null, 5)).toBeNull() })
  it('reports price change in %', () => { expect(priceChange(0.44, 0.4)).toBe(10); expect(priceChange(1, null)).toBeNull() })
})

describe('describeQty', () => {
  const packs = [{ name: '2,5kg', factor: 2500 }, { name: 'kg', factor: 1000 }]
  it('uses the biggest whole pack', () => { expect(describeQty(5000, 'g', packs, fmt)).toBe('2 × 2,5kg') })
  it('falls back to a smaller whole pack', () => { expect(describeQty(3000, 'g', packs, fmt)).toBe('3 × kg') })
  it('falls back to the stock unit', () => { expect(describeQty(1234, 'g', packs, fmt)).toBe('1234 g') })
})

describe('stocktakeSummary', () => {
  it('values counted vs expected and ranks differences by value', () => {
    const s = stocktakeSummary([
      { catalog_item_id: 'a', expected_qty: 1000, counted_qty: 800, unit_price: 0.5 },
      { catalog_item_id: 'b', expected_qty: 10, counted_qty: 12, unit_price: null },
      { catalog_item_id: 'c', expected_qty: 5, counted_qty: null, unit_price: null },
    ], id => (id === 'b' ? 100 : null))
    expect(s.counted).toBe(2)
    expect(s.open).toBe(1)
    expect(s.missingPrice).toBe(1)
    expect(s.expectedValue).toBe(1000 * 0.5 + 10 * 100)
    expect(s.countedValue).toBe(800 * 0.5 + 12 * 100)
    expect(s.diffValue).toBe(-100 + 200)
    expect(s.diffs.map(d => d.id)).toEqual(['b', 'a'])
  })
})
