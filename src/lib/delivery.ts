// Delivery the noodle-factory way: one stop per store, a printed delivery note (A4, always Hungarian)
// and a shipping label per store. The paper note is the record — stores do not confirm in the app.
import { hu } from './i18n/hu'
import type { MessageKey } from './i18n/en'
import { addDays } from './dates'
import type { LabelLine } from './labelPrint'
import type { CatalogItem, Location, OrderLine, OrderWithLines } from './types'

export interface CompanyInfo {
  name?: string; address?: string; tax_no?: string; reg_no?: string; phone?: string; email?: string
  /** ISO weekday the central kitchen delivers on (1 = Monday … 7 = Sunday). */
  delivery_weekday?: number
}
export const DEFAULT_DELIVERY_WEEKDAY = 4 // Thursday

export interface Stop {
  location: Pick<Location, 'id' | 'name_en' | 'name_hu' | 'address' | 'contact_person' | 'phone' | 'delivery_notes'>
  orders: OrderWithLines[]
  lines: OrderLine[]
  /** order numbers, oldest first */
  nos: number[]
  /** the day this stop is delivered (planned, or when it actually was) */
  date: string
  packed: { at: string; by: string | null } | null
  delivered: { at: string; by: string | null } | null
}

const SHIPPABLE = new Set(['ready', 'short', 'dispatched', 'received'])
const DELIVERABLE = new Set(['ready', 'short', 'dispatched'])
export const isShippable = (l: Pick<OrderLine, 'dispatch_status'>) => SHIPPABLE.has(l.dispatch_status)
export const isDeliverable = (l: Pick<OrderLine, 'dispatch_status'>) => DELIVERABLE.has(l.dispatch_status)
export const isWaiting = (l: Pick<OrderLine, 'dispatch_status'>) => l.dispatch_status === 'pending' || l.dispatch_status === 'procuring'
/** What actually goes to the store: the kitchen's count for short lines, else what was ordered. */
export const shipQty = (l: Pick<OrderLine, 'fulfilled_qty' | 'quantity'>) => Number(l.fulfilled_qty ?? l.quantity) || 0

/** Planned delivery day of an order: events on their day, everything else on the week's delivery weekday. */
export function plannedDate(o: Pick<OrderWithLines, 'production_week' | 'event_date' | 'order_type' | 'created_at'>, weekday = DEFAULT_DELIVERY_WEEKDAY): string {
  if (o.order_type === 'event' && o.event_date) return o.event_date
  if (o.production_week) return addDays(o.production_week, Math.min(7, Math.max(1, weekday)) - 1)
  return o.created_at.slice(0, 10)
}

/**
 * Group open orders into one stop per store and delivery day (sorted by day, then store name).
 * Orders of different weeks never share a stop, so a delivery note never mixes weeks.
 */
export function buildStops(orders: OrderWithLines[], locations: Stop['location'][], weekday = DEFAULT_DELIVERY_WEEKDAY): Stop[] {
  const byKey = new Map<string, OrderWithLines[]>()
  for (const o of orders) {
    const k = `${plannedDate(o, weekday)}|${o.location_id}`
    byKey.set(k, [...(byKey.get(k) ?? []), o])
  }
  const stops: Stop[] = []
  for (const [key, os] of byKey) {
    const locId = key.split('|')[1]
    const location = locations.find(l => l.id === locId)
      ?? { id: locId, name_en: os[0].location?.name_en ?? '—', name_hu: null, address: null, contact_person: null, phone: null, delivery_notes: null }
    os.sort((a, b) => (a.no ?? 0) - (b.no ?? 0))
    const allPacked = os.every(o => o.packed_at)
    const lastPacked = allPacked ? os.reduce((a, o) => (o.packed_at! > a.packed_at! ? o : a)) : null
    const delivered = os.filter(o => o.delivered_at).sort((a, b) => b.delivered_at!.localeCompare(a.delivered_at!))[0]
    const lines = os.flatMap(o => o.items)
    const planned = os.map(o => plannedDate(o, weekday)).sort()[0]
    stops.push({
      location, orders: os, lines,
      nos: os.map(o => o.no).filter((n): n is number => n != null),
      date: planned,
      packed: lastPacked ? { at: lastPacked.packed_at!, by: lastPacked.packed_by_name ?? null } : null,
      delivered: delivered ? { at: delivered.delivered_at!, by: delivered.received_by ?? null } : null,
    })
  }
  return stops.sort((a, b) => a.date.localeCompare(b.date) || storeName(a.location).localeCompare(storeName(b.location)))
}

/** Delivery days that have stops, oldest first, and the one to show by default:
 *  the first day from today on that still has something to deliver, else the last one. */
export function deliveryDays(stops: Stop[], today: string): { days: string[]; initial: string | null } {
  const days = [...new Set(stops.map(s => s.date))].sort()
  const open = (d: string) => stops.some(s => s.date === d && s.lines.some(l => isDeliverable(l) || isWaiting(l)))
  const initial = days.find(d => d >= today && open(d)) ?? days.find(d => d >= today) ?? [...days].reverse().find(open) ?? days[days.length - 1] ?? null
  return { days, initial }
}

export const storeName = (l: Pick<Location, 'name_en' | 'name_hu'>) => l.name_hu || l.name_en
const huName = (l: OrderLine, cat: Map<string, CatalogItem>) => {
  const c = l.catalog_item_id ? cat.get(l.catalog_item_id) : undefined
  return c?.name_hu || c?.name_en || l.item_name_snapshot
}
const huT = (k: MessageKey) => hu[k] ?? k
const huNum = (v: number) => v.toLocaleString('hu-HU', { maximumFractionDigits: 2 })
export const huDate = (iso: string, style: 'long' | 'short' = 'long') => new Date(iso + 'T00:00:00').toLocaleDateString('hu-HU',
  style === 'long' ? { year: 'numeric', month: 'long', day: 'numeric', weekday: 'long' } : { month: '2-digit', day: '2-digit', weekday: 'short' })
export const noLabel = (nos: number[]) => nos.map(n => `#${n}`).join(' + ')

/** "pack (2.5 kg)" → 2.5 kg per pack; "pack (16 pcs)" → 16 pcs; anything else counts as itself. */
export function packContent(unit: string | null | undefined): { per: number; base: string } | null {
  const m = /^pack \(([\d.,]+)\s*(kg|g|pcs|l|ml)\)$/i.exec((unit ?? '').trim())
  if (!m) return null
  const n = Number(m[1].replace(',', '.'))
  const u = m[2].toLowerCase()
  if (u === 'g') return { per: n / 1000, base: 'kg' }
  if (u === 'ml') return { per: n / 1000, base: 'l' }
  return { per: n, base: u }
}

/** Sum per unit, with packs turned into what is in them: "12 kg + 48 pcs + 3 bottle". */
export function totalsByUnit(lines: OrderLine[]): [string, number][] {
  const t = new Map<string, number>()
  for (const l of lines) {
    const pack = packContent(l.unit_snapshot)
    const unit = pack ? pack.base : (l.unit_snapshot || '')
    const qty = shipQty(l) * (pack ? pack.per : 1)
    t.set(unit, Math.round(((t.get(unit) ?? 0) + qty) * 1000) / 1000)
  }
  return [...t.entries()]
}

/** Shipping label text (Hungarian, like the note): who, which orders / day, what. */
export function shipLabelLines(stop: Stop, cat: Map<string, CatalogItem>): LabelLine[] {
  const lines = stop.lines.filter(isShippable)
  const out: LabelLine[] = [
    { text: storeName(stop.location), bold: true },
    { text: [noLabel(stop.nos), huDate(stop.date, 'short')].filter(Boolean).join(' · ') },
  ]
  for (const l of lines) out.push({ text: `${huName(l, cat)}: ${huNum(shipQty(l))} ${l.unit_snapshot || ''}`.trim(), bold: true })
  if (lines.length > 1) out.push({ text: 'Összesen: ' + totalsByUnit(lines).map(([u, v]) => `${huNum(v)} ${u}`.trim()).join(' + ') })
  return out
}

// ---------------------------------------------------------------------------------------------
// A4 delivery note
// ---------------------------------------------------------------------------------------------
const esc = (v: unknown) =>
  String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!))

export interface NoteContext {
  company: CompanyInfo
  catalog: Map<string, CatalogItem>
  /** allergens from the linked recipe, by catalog item id (used when the item has none of its own) */
  recipeAllergens: Map<string, string[]>
}

function foodInfo(l: OrderLine, ctx: NoteContext): string {
  const c = l.catalog_item_id ? ctx.catalog.get(l.catalog_item_id) : undefined
  if (!c) return ''
  const own = (c.allergens ?? []).filter(Boolean)
  const allergens = own.length ? own : (ctx.recipeAllergens.get(c.id) ?? [])
  const parts: string[] = []
  if (allergens.length) parts.push(`Allergének: <b>${esc(allergens.map(a => huT(`allergen.${a}` as MessageKey)).join(', '))}</b>`)
  if (c.storage_info) parts.push(`Tárolás: ${esc(c.storage_info)}`)
  return parts.length ? `<p class="ingr">${parts.join(' · ')}</p>` : ''
}

function noteHtml(stop: Stop, ctx: NoteContext): string {
  const co = ctx.company
  const lines = stop.lines.filter(isShippable)
  const missing = stop.lines.filter(l => l.dispatch_status === 'unavailable')
  const multi = stop.orders.length > 1
  const orderNo = new Map(stop.orders.map(o => [o.id, o.no]))
  const loc = stop.location
  const contact = [co.phone, co.email].filter(Boolean).join(' · ')
  const rows = lines.map((l, i) => `<tr>
      <td class="i">${i + 1}</td>
      <td><span class="prod">${esc(huName(l, ctx.catalog))}</span>${multi ? `<span class="code"> · #${esc(orderNo.get(l.order_id))}</span>` : ''}
        ${l.dispatch_status === 'short' ? `<span class="code"> · rendelve: ${esc(huNum(Number(l.quantity)))}</span>` : ''}${foodInfo(l, ctx)}</td>
      <td class="qty"><b>${esc(huNum(shipQty(l)))}</b> <span>${esc(l.unit_snapshot || '')}</span></td></tr>`).join('')
  const totals = totalsByUnit(lines).map(([u, v]) => `<div><b>${esc(huNum(v))}</b> <span>${esc(u)}</span></div>`).join('')
  return `<article class="dnote">
    <header class="head">
      <div class="from">
        <p class="company">${esc(co.name || 'Központi konyha')}</p>
        ${co.address ? `<p>${esc(co.address)}</p>` : ''}
        ${co.tax_no || co.reg_no ? `<p>${[co.tax_no && `Adószám: ${esc(co.tax_no)}`, co.reg_no && `Cg.: ${esc(co.reg_no)}`].filter(Boolean).join(' · ')}</p>` : ''}
        ${contact ? `<p>${esc(contact)}</p>` : ''}
      </div>
      <div class="title">
        <h1>Szállítólevél</h1>
        <p class="no">${esc(noLabel(stop.nos))}</p>
        <p>${esc(huDate(stop.date))}</p>
      </div>
    </header>
    <section class="to">
      <p class="label">Címzett</p>
      <p class="cust">${esc(storeName(loc))}</p>
      ${loc.address ? `<p>${esc(loc.address)}</p>` : ''}
      ${loc.contact_person || loc.phone ? `<p>${esc([loc.contact_person, loc.phone].filter(Boolean).join(' · '))}</p>` : ''}
    </section>
    <table class="lines">
      <colgroup><col class="c-no"><col><col class="c-qty"></colgroup>
      <thead><tr><th>#</th><th>Termék</th><th class="r">Mennyiség</th></tr></thead>
      <tbody>${rows || '<tr><td></td><td class="muted">—</td><td></td></tr>'}</tbody>
      ${lines.length ? `<tfoot><tr><td></td><td class="r">Összesen</td><td class="qty">${totals}</td></tr></tfoot>` : ''}
    </table>
    ${missing.length ? `<p class="missing"><b>Nem szállítható:</b> ${missing.map(l => esc(huName(l, ctx.catalog)) + (l.unavail_reason ? ` (${esc(l.unavail_reason)})` : '')).join(', ')}</p>` : ''}
    ${loc.delivery_notes || stop.orders.some(o => o.note) ? `<p class="notes">${esc([loc.delivery_notes, ...stop.orders.map(o => o.note)].filter(Boolean).join(' · '))}</p>` : ''}
    <div class="sign">
      <div><span>Kiállította</span></div>
      <div><span>Átvevő aláírása${stop.delivered?.by ? `: ${esc(stop.delivered.by)}` : ''}</span></div>
    </div>
  </article>`
}

const NOTE_CSS = `
  @page { size: A4; margin: 0 }
  * { box-sizing: border-box }
  body { margin: 0; font: 10.5pt/1.4 "Helvetica Neue", Arial, sans-serif; color: #000 }
  p { margin: 0 }
  .dnote { padding: 14mm 15mm; page-break-after: always; break-after: page }
  .dnote:last-child { page-break-after: auto; break-after: auto }
  .head { display: flex; justify-content: space-between; align-items: flex-start; gap: 12mm; padding-bottom: 5mm; margin-bottom: 6mm; border-bottom: 2px solid #000 }
  .from { font-size: 9.5pt; color: #222 }
  .company { font-size: 13pt; font-weight: 800; color: #000; margin-bottom: 1mm }
  .title { text-align: right; white-space: nowrap }
  .title h1 { font-size: 18pt; font-weight: 800; margin: 0 0 1mm }
  .no { font-size: 15pt; font-weight: 700; font-variant-numeric: tabular-nums }
  .to { border: 1px solid #000; border-radius: 1.5mm; padding: 3mm 4mm; margin-bottom: 7mm; width: 60% }
  .label { font-size: 8pt; text-transform: uppercase; letter-spacing: .06em; color: #555; margin-bottom: 1mm }
  .cust { font-size: 12pt; font-weight: 700 }
  .lines { width: 100%; border-collapse: collapse; table-layout: fixed; margin-bottom: 8mm }
  .c-no { width: 9mm } .c-qty { width: 34mm }
  .lines th { text-align: left; font-size: 8.5pt; text-transform: uppercase; letter-spacing: .05em; color: #444; border-bottom: 2px solid #000; padding: 2mm }
  .lines td { border-bottom: 1px solid #bbb; padding: 3mm 2mm; vertical-align: top }
  .r { text-align: right !important }
  .i { color: #666; font-variant-numeric: tabular-nums }
  .prod { font-weight: 700; font-size: 11pt }
  .code, .muted { color: #666; font-size: 9pt }
  .ingr { font-size: 8.5pt; margin-top: 1mm; color: #333 }
  .qty { text-align: right; white-space: nowrap; font-variant-numeric: tabular-nums }
  .qty b { font-size: 14pt; font-weight: 800 } .qty span { font-size: 10pt; color: #333 }
  .lines tfoot td { border-top: 2px solid #000; border-bottom: 0; font-weight: 700; padding-top: 2.5mm }
  .missing, .notes { border: 1px solid #999; padding: 2.5mm 3mm; margin-bottom: 4mm }
  .sign { display: grid; grid-template-columns: 1fr 1fr; gap: 24mm; margin-top: 22mm }
  .sign div { border-top: 1px solid #000; padding-top: 1.5mm; font-size: 9pt }
`

/** Full printable document for one or more stops (one A4 page each). All values are escaped. */
export function deliveryNotesDocument(stops: Stop[], ctx: NoteContext): string {
  const title = stops.length === 1 ? `Szállítólevél ${noLabel(stops[0].nos)} — ${storeName(stops[0].location)}` : `Szállítólevelek (${stops.length})`
  return `<!doctype html><html lang="hu"><head><meta charset="utf-8"><title>${esc(title)}</title><style>${NOTE_CSS}</style></head>
<body>${stops.map(s => noteHtml(s, ctx)).join('')}<script>window.onload=function(){setTimeout(function(){window.print()},150)}</script></body></html>`
}

/** Open the notes in a new window and print them. Returns false when the pop-up was blocked. */
export function printDeliveryNotes(stops: Stop[], ctx: NoteContext): boolean {
  const w = window.open('', '_blank')
  if (!w) return false
  w.document.write(deliveryNotesDocument(stops, ctx))
  w.document.close()
  return true
}
