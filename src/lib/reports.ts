// Order volume and delivery reliability — useful from day one, no prices needed.
import type { OrderLine, OrderWithLines } from './types'

export interface FillStats { lines: number; full: number; short: number; missing: number; open: number }
export interface StoreRow extends FillStats { id: string; name: string; orders: number }
export interface ItemRow extends FillStats { key: string; name: string; unit: string; qty: number; stores: number }

const DONE = new Set(['ready', 'dispatched', 'received'])
const emptyFill = (): FillStats => ({ lines: 0, full: 0, short: 0, missing: 0, open: 0 })

function addLine(s: FillStats, l: OrderLine) {
  s.lines++
  if (l.dispatch_status === 'short') s.short++
  else if (l.dispatch_status === 'unavailable') s.missing++
  else if (DONE.has(l.dispatch_status)) s.full++
  else s.open++
}

/** Share of handled lines that went out in full (open lines are not counted either way). */
export const fillRate = (s: FillStats) => {
  const handled = s.full + s.short + s.missing
  return handled ? s.full / handled : null
}

export function orderVolume(orders: OrderWithLines[]) {
  const live = orders.filter(o => o.status !== 'cancelled' && o.order_type !== 'procurement')
  const total = emptyFill()
  const stores = new Map<string, StoreRow>()
  const items = new Map<string, ItemRow & { storeSet: Set<string> }>()
  for (const o of live) {
    const st = stores.get(o.location_id) ?? { id: o.location_id, name: o.location?.name_en ?? '—', orders: 0, ...emptyFill() }
    st.orders++
    stores.set(o.location_id, st)
    for (const l of o.items) {
      addLine(total, l); addLine(st, l)
      const key = l.catalog_item_id ?? `adhoc:${l.item_name_snapshot}`
      const it = items.get(key) ?? { key, name: l.item_name_snapshot, unit: l.unit_snapshot ?? '', qty: 0, stores: 0, storeSet: new Set<string>(), ...emptyFill() }
      it.qty += Number(l.quantity) || 0
      it.storeSet.add(o.location_id)
      addLine(it, l)
      items.set(key, it)
    }
  }
  return {
    orders: live.length,
    total,
    stores: [...stores.values()].sort((a, b) => b.lines - a.lines || a.name.localeCompare(b.name)),
    items: [...items.values()].map(({ storeSet, ...i }) => ({ ...i, stores: storeSet.size }))
      .sort((a, b) => b.lines - a.lines || b.qty - a.qty || a.name.localeCompare(b.name)),
  }
}
