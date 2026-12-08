// Pure helpers for supplier deliveries and stocktakes (no React, no network) — unit-tested.

export interface PackUnit { name: string; factor: number }

/** Pack sizes offered for an item: its stock unit first, then the known packs (largest use first). */
export function unitsFor(stockUnit: string | null | undefined, packs: PackUnit[]): PackUnit[] {
  const base = (stockUnit || '').trim()
  const out: PackUnit[] = base ? [{ name: base, factor: 1 }] : []
  for (const p of packs) {
    if (!p.name || !(p.factor > 0)) continue
    if (out.some(o => o.name === p.name)) continue
    out.push({ name: p.name, factor: p.factor })
  }
  return out
}

/** Parse a number the way people type it on a phone: "2,5" or "2.5"; empty/invalid -> null. */
export function parseQty(s: string): number | null {
  const t = s.trim().replace(/\s/g, '').replace(',', '.')
  if (!t) return null
  const n = Number(t)
  return Number.isFinite(n) ? n : null
}

export const round = (n: number, d = 3) => Math.round(n * 10 ** d) / 10 ** d

export interface ReceiptLineLike { qty: number; unit_price_net: number; vat_rate: number }

export function receiptTotals(lines: ReceiptLineLike[]) {
  let net = 0, gross = 0
  for (const l of lines) {
    const n = (l.qty || 0) * (l.unit_price_net || 0)
    net += n
    gross += n * (1 + (l.vat_rate || 0) / 100)
  }
  return { net: round(net, 2), vat: round(gross - net, 2), gross: round(gross, 2) }
}

/** Price per stock unit -> price per pack, and back. */
export const packPrice = (perStockUnit: number | null | undefined, factor: number) =>
  perStockUnit == null ? null : round(perStockUnit * factor, 2)

/** % change of a new pack price against the last known one (null when unknown). */
export function priceChange(newPerStock: number, lastPerStock: number | null | undefined): number | null {
  if (!lastPerStock || !(newPerStock > 0)) return null
  return round(((newPerStock - lastPerStock) / lastPerStock) * 100, 1)
}

/** Show a stock quantity in the biggest pack that fits: 5000 g with a 2500 g bag -> "2 × 2,5kg". */
export function describeQty(qty: number, stockUnit: string | null | undefined, packs: PackUnit[], fmt: (n: number) => string): string {
  const unit = stockUnit || ''
  if (!(qty > 0)) return `${fmt(qty)} ${unit}`.trim()
  const fits = packs.filter(p => p.factor > 1 && qty >= p.factor).sort((a, b) => b.factor - a.factor)
  for (const p of fits) {
    const n = qty / p.factor
    if (Math.abs(n - Math.round(n)) < 1e-6) return `${fmt(Math.round(n))} × ${p.name}`
  }
  return `${fmt(qty)} ${unit}`.trim()
}

export interface CountLine { catalog_item_id: string; expected_qty: number; counted_qty: number | null; unit_price: number | null }

/** Totals for a stocktake; `price` falls back to the item's current last price while the count is open. */
export function stocktakeSummary(lines: CountLine[], price: (itemId: string) => number | null | undefined) {
  let counted = 0, expectedValue = 0, countedValue = 0, missingPrice = 0
  const diffs: { id: string; diff: number; value: number }[] = []
  for (const l of lines) {
    const p = l.unit_price ?? price(l.catalog_item_id) ?? null
    if (p == null) missingPrice++
    expectedValue += l.expected_qty * (p ?? 0)
    if (l.counted_qty == null) { countedValue += l.expected_qty * (p ?? 0); continue }
    counted++
    countedValue += l.counted_qty * (p ?? 0)
    const diff = l.counted_qty - l.expected_qty
    if (diff !== 0) diffs.push({ id: l.catalog_item_id, diff, value: diff * (p ?? 0) })
  }
  diffs.sort((a, b) => Math.abs(b.value) - Math.abs(a.value))
  return {
    total: lines.length, counted, open: lines.length - counted, missingPrice,
    expectedValue: round(expectedValue, 0), countedValue: round(countedValue, 0),
    diffValue: round(countedValue - expectedValue, 0), diffs,
  }
}
