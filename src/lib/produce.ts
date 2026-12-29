// Central-kitchen "print-ticket = production" data layer. Every read the workspace does goes
// through a price-free SECURITY DEFINER RPC (kitchen_*), never the raw priced tables.
import { supabase } from './supabase'
import type { Database, Json } from './database.types'
import { fmtDateTime } from './format'
import type { LabelLine } from './labelPrint'
import type { TFn } from './i18n'

type Fns = Database['ordering']['Functions']
export type KitchenTicket = Database['ordering']['Tables']['kitchen_tickets']['Row']
export type QueueRow = Fns['kitchen_production_queue']['Returns'][number]
export type KitchenCatalogRow = Fns['kitchen_catalog']['Returns'][number]
// 018 added the derived-activity columns; the generated types are not regenerated here, so the
// inactive-inventory shape is declared explicitly (and the RPC results are cast to it below).
export interface InactiveFields {
  last_change: string | null; determinable: boolean; days_inactive: number | null; is_inactive: boolean
}
export type KitchenStockRow = Fns['kitchen_stock']['Returns'][number] & InactiveFields
export type KitchenStocktakeLine = Fns['kitchen_stocktake_lines']['Returns'][number] & InactiveFields

class ApiError extends Error { code?: string; constructor(m: string, c?: string) { super(m); this.code = c } }
function fail(e: { message: string; code?: string } | null): void { if (e) throw new ApiError(e.message, e.code) }
async function rpc<K extends keyof Fns>(fn: K, args?: Fns[K]['Args']): Promise<Fns[K]['Returns']> {
  const { data, error } = await (supabase.rpc as unknown as (f: string, a?: unknown) => Promise<{ data: unknown; error: { message: string; code?: string } | null }>)(fn as string, args)
  fail(error)
  return data as Fns[K]['Returns']
}

export const kitchenCatalog = () => rpc('kitchen_catalog')
export const kitchenStock = async () => (await rpc('kitchen_stock')) as unknown as KitchenStockRow[]
export const productionQueue = () => rpc('kitchen_production_queue')
export const openStocktake = () => rpc('kitchen_open_stocktake')
export const stocktakeLines = async (id: string) => (await rpc('kitchen_stocktake_lines', { p_id: id })) as unknown as KitchenStocktakeLine[]

/** Produce (mark done + stock-in + batch code + ticket) in one idempotent call. */
export async function produceTicket(token: string, item: string, qty: number, rows?: { id: string; fulfilled: number }[]): Promise<KitchenTicket> {
  const data = await rpc('kitchen_produce_ticket', {
    p_token: token, p_item: item, p_qty: qty, p_rows: (rows ?? []) as unknown as Json,
  })
  return data as unknown as KitchenTicket
}

export async function recordPrint(ticketId: string, outcome: 'printed' | 'failed'): Promise<KitchenTicket> {
  const data = await rpc('kitchen_ticket_record_print', { p_ticket: ticketId, p_outcome: outcome })
  return data as unknown as KitchenTicket
}

/** Tickets created since the start of today (Budapest), for the completed list + fail banner. */
export async function listTickets(): Promise<KitchenTicket[]> {
  const since = new Date(Date.now() - 36 * 3600_000).toISOString() // last 36h covers "today" across TZ
  const { data, error } = await supabase.from('kitchen_tickets').select('*')
    .gte('created_at', since).order('created_at', { ascending: false }).limit(200)
  fail(error)
  return (data ?? []) as KitchenTicket[]
}

// ---- idempotency tokens ---------------------------------------------------------------------
// A planned production is keyed by its order-line ids, so a retry / double-click / reload reuses
// the SAME token until the server confirms. (Ad-hoc tokens are fresh per submit — repeating the
// same product+qty is a legitimately new batch — and held in a ref across a single submit's retries.)
const TOKEN_KEY = 'kitchen.tokens.v1'
function readMap(): Record<string, string> {
  try { return JSON.parse(localStorage.getItem(TOKEN_KEY) || '{}') } catch { return {} }
}
function writeMap(m: Record<string, string>) { try { localStorage.setItem(TOKEN_KEY, JSON.stringify(m)) } catch { /* ignore */ } }
export const newToken = () => (crypto.randomUUID ? crypto.randomUUID() : 'tok-' + Date.now() + '-' + Math.random().toString(36).slice(2))

export function plannedToken(lineIds: string[]): string {
  const key = 'plan:' + [...lineIds].sort().join(',')
  const m = readMap()
  if (!m[key]) { m[key] = newToken(); writeMap(m) }
  return m[key]
}
export function clearPlannedToken(lineIds: string[]) {
  const key = 'plan:' + [...lineIds].sort().join(',')
  const m = readMap(); delete m[key]; writeMap(m)
}

// ---- label ----------------------------------------------------------------------------------
// 62 mm thermal (Brother QL-810W), the noodle-factory way. No price, ever. Grows for long names /
// Hungarian characters (drawLabel auto-fits, then lengthens the roll rather than going unreadable).
export function ticketLabel(
  tk: Pick<KitchenTicket, 'item_name_snapshot' | 'unit_snapshot' | 'qty' | 'batch_code' | 'created_at' | 'produced_by_name' | 'expires_on'>,
  opts: { reprint: boolean; locationName: string; t: TFn },
): LabelLine[] {
  const { t } = opts
  const lines: LabelLine[] = [
    { text: opts.locationName.toUpperCase(), bold: true },
    { text: `${t('prod.lbl.product')}: ${tk.item_name_snapshot}`, bold: true },
    { text: `${t('prod.lbl.qty')}: ${tk.qty}${tk.unit_snapshot ? ' ' + tk.unit_snapshot : ''}` },
    { text: `${t('prod.lbl.batch')}: #${tk.batch_code}`, bold: true },
    { text: `${t('prod.lbl.made')}: ${fmtDateTime(tk.created_at)}${tk.produced_by_name ? ' · ' + tk.produced_by_name : ''}` },
  ]
  if (tk.expires_on) lines.push({ text: `${t('prod.lbl.expiry')}: ${tk.expires_on}` })
  if (opts.reprint) lines.push({ text: t('prod.lbl.reprint'), bold: true })
  return lines
}
