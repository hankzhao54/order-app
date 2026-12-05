import { describe, expect, it } from 'vitest'
import { buildStops, deliveryDays, deliveryNotesDocument, plannedDate, shipLabelLines, totalsByUnit, type Stop } from './delivery'
import type { CatalogItem, DispatchStatus, OrderWithLines } from './types'

const line = (id: string, order: string, status: DispatchStatus, extra: Partial<OrderWithLines['items'][number]> = {}) => ({
  id, order_id: order, catalog_item_id: 'c-' + id, item_name_snapshot: 'Item ' + id, unit_snapshot: 'bag', quantity: 4,
  fulfillment_type: 'make' as const, dispatch_status: status, fulfilled_qty: null, unavail_reason: null, dispatched_at: null, ...extra,
})
const order = (id: string, no: number, loc: string, items: OrderWithLines['items'], extra: Partial<OrderWithLines> = {}): OrderWithLines => ({
  id, no, location_id: loc, order_type: 'weekly', status: 'in_progress', created_at: '2026-11-23T08:00:00Z', submitted_at: null,
  completed_at: null, parent_order_id: null, production_week: '2026-11-23', event_name: null, event_date: null, note: null,
  packed_at: null, packed_by_name: null, delivered_at: null, received_by: null,
  location: { name_en: loc }, items, ...extra,
})
const loc = (id: string, extra = {}) => ({ id, name_en: id, name_hu: null, address: null, contact_person: null, phone: null, delivery_notes: null, ...extra })
const cat = (id: string, extra: Partial<CatalogItem> = {}) => [id, { id, name_en: 'EN ' + id, name_hu: 'HU ' + id, allergens: [], storage_info: null, ...extra } as unknown as CatalogItem] as const

describe('plannedDate', () => {
  it('weekly orders go out on the delivery weekday of their week', () => {
    expect(plannedDate(order('a', 1, 'NEO', []))).toBe('2026-11-26') // Thursday
    expect(plannedDate(order('a', 1, 'NEO', []), 2)).toBe('2026-11-24')
  })
  it('events go on their own day', () => {
    expect(plannedDate(order('a', 1, 'NEO', [], { order_type: 'event', event_date: '2026-12-05' }))).toBe('2026-12-05')
  })
})

describe('buildStops', () => {
  const orders = [
    order('o2', 12, 'NEO', [line('x', 'o2', 'ready')], { packed_at: '2026-11-26T09:00:00Z', packed_by_name: 'Dani' }),
    order('o1', 9, 'NEO', [line('y', 'o1', 'short', { fulfilled_qty: 3 })]),
    order('o3', 10, 'BUDA', [line('z', 'o3', 'pending')]),
  ]
  const stops = buildStops(orders, [loc('NEO', { name_hu: 'Neo' }), loc('BUDA')])
  it('one stop per store, sorted by name, orders by number', () => {
    expect(stops.map(s => s.location.id)).toEqual(['BUDA', 'NEO'])
    expect(stops[1].nos).toEqual([9, 12])
    expect(stops[1].lines).toHaveLength(2)
  })
  it('packed only when every order of the store is packed', () => {
    expect(stops[1].packed).toBeNull()
    const all = buildStops([orders[0]], [loc('NEO')])
    expect(all[0].packed).toEqual({ at: '2026-11-26T09:00:00Z', by: 'Dani' })
  })
})

describe('weeks never share a stop', () => {
  const old = order('o9', 3, 'NEO', [line('a', 'o9', 'ready')], { production_week: '2026-06-01' })
  const now = order('o10', 40, 'NEO', [line('b', 'o10', 'pending')], { production_week: '2026-11-30' })
  const stops = buildStops([now, old], [loc('NEO')])
  it('one stop per store and delivery day, oldest day first', () => {
    expect(stops.map(s => [s.date, s.nos])).toEqual([['2026-06-04', [3]], ['2026-12-03', [40]]])
  })
  it('defaults to the next day with work, not an old leftover', () => {
    expect(deliveryDays(stops, '2026-11-28')).toEqual({ days: ['2026-06-04', '2026-12-03'], initial: '2026-12-03' })
    expect(deliveryDays(stops, '2026-12-10').initial).toBe('2026-12-03')
  })
})

describe('labels and notes', () => {
  const o1 = order('o1', 9, 'NEO', [line('x', 'o1', 'ready'), line('y', 'o1', 'short', { fulfilled_qty: 3 }), line('n', 'o1', 'unavailable', { unavail_reason: 'out' }), line('p', 'o1', 'pending')])
  const stop: Stop = buildStops([o1], [loc('NEO', { name_hu: '101 Neo', address: '1011 <Fő> u.' })])[0]
  const catalog = new Map([cat('c-x', { allergens: ['gluten'], storage_info: '0–4 °C' }), cat('c-y'), cat('c-n'), cat('c-p')])

  it('ship label: store, number + day, shipped lines with the shipped qty, total', () => {
    const lines = shipLabelLines(stop, catalog)
    expect(lines[0]).toEqual({ text: '101 Neo', bold: true })
    expect(lines[1].text).toMatch(/^#9 · /)
    expect(lines.slice(2, 4).map(l => l.text)).toEqual(['HU c-x: 4 bag', 'HU c-y: 3 bag'])
    expect(lines[4].text).toBe('Összesen: 7 bag')
    expect(lines).toHaveLength(5) // not the unavailable or pending lines
  })

  it('packs add up to what is in them', () => {
    expect(totalsByUnit([
      line('a', 'o', 'ready', { unit_snapshot: 'pack (2.5 kg)', quantity: 2 }),
      line('b', 'o', 'short', { unit_snapshot: 'pack (800 g)', quantity: 4, fulfilled_qty: 3 }),
      line('c', 'o', 'ready', { unit_snapshot: 'pack (16 pcs)', quantity: 3 }),
      line('d', 'o', 'ready', { unit_snapshot: 'pcs', quantity: 5 }),
    ])).toEqual([['kg', 7.4], ['pcs', 53]])
  })
  it('totals per unit', () => {
    expect(totalsByUnit([line('a', 'o', 'ready'), line('b', 'o', 'ready', { unit_snapshot: 'kg', quantity: 1.5 })])).toEqual([['bag', 4], ['kg', 1.5]])
  })

  it('delivery note: Hungarian, escaped, allergens, missing lines, no prices', () => {
    const html = deliveryNotesDocument([stop], { company: { name: 'Acme <Kft>' }, catalog, recipeAllergens: new Map([['c-y', ['egg']]]) })
    expect(html).toContain('Szállítólevél')
    expect(html).toContain('Acme &lt;Kft&gt;')
    expect(html).toContain('1011 &lt;Fő&gt; u.')
    expect(html).not.toContain('<Fő>')
    expect(html).toContain('Allergének: <b>Glutén</b>')
    expect(html).toContain('Tárolás: 0–4 °C')
    expect(html).toContain('Allergének: <b>Tojás</b>') // from the linked recipe
    expect(html).toContain('Nem szállítható')
    expect(html).toContain('rendelve: 4')
    expect(html).not.toContain('HU c-p')
    expect(html).not.toMatch(/Ft\b/)
  })
})

import { fillRate, orderVolume } from './reports'
describe('order volume report', () => {
  const o1 = order('o1', 1, 'NEO', [line('a', 'o1', 'received'), line('b', 'o1', 'short', { fulfilled_qty: 2 }), line('c', 'o1', 'pending')])
  const o2 = order('o2', 2, 'BUDA', [line('a', 'o2', 'unavailable', { catalog_item_id: 'c-a' }), line('d', 'o2', 'ready')])
  const cancelled = order('o3', 3, 'NEO', [line('z', 'o3', 'pending')], { status: 'cancelled' })
  const v = orderVolume([o1, o2, cancelled])
  it('counts live orders and lines, ignores cancelled', () => {
    expect(v.orders).toBe(2)
    expect(v.total).toEqual({ lines: 5, full: 2, short: 1, missing: 1, open: 1 })
    expect(fillRate(v.total)).toBe(0.5)
  })
  it('per store and per item', () => {
    expect(v.stores.map(s => [s.id, s.orders, s.lines])).toEqual([['NEO', 1, 3], ['BUDA', 1, 2]])
    const a = v.items.find(i => i.key === 'c-a')!
    expect([a.lines, a.stores, a.missing, a.qty]).toEqual([2, 2, 1, 8])
  })
})
