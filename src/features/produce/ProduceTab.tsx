import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { Check, Plus, Printer, AlertTriangle } from 'lucide-react'
import * as prod from '@/lib/produce'
import { printLabels } from '@/lib/labelPrint'
import { useI18n } from '@/lib/i18n'
import { useLiveQueries } from '@/lib/query'
import { useAction } from '@/lib/useAction'
import { qtyUnit, fmtDateTime, num } from '@/lib/format'
import { useFeedback } from '@/ui/feedback'
import { Badge, Button, Card, Empty, Field, Input, Skeleton } from '@/ui/primitives'
import { SearchSelect } from '@/ui/SearchSelect'
import { Sheet } from '@/ui/Sheet'
import type { KitchenTicket, QueueRow } from '@/lib/produce'

const QK_QUEUE = ['kitchen', 'queue']
const QK_TICKETS = ['kitchen', 'tickets']
const QK_KCAT = ['kitchen', 'catalog']

interface Group { key: string; catalogItemId: string; name: string; unit: string; total: number; lines: QueueRow[]; stores: string[] }

/** Split a produced total across pending lines, in proportion to each line's planned qty. */
function splitQty(total: number, lines: QueueRow[]): { id: string; fulfilled: number }[] {
  const sum = lines.reduce((n, l) => n + Number(l.planned_qty || 0), 0) || 1
  let left = total
  return lines.map((l, i) => {
    const share = i === lines.length - 1 ? left : Math.round((total * Number(l.planned_qty) / sum) * 1000) / 1000
    left = Math.round((left - share) * 1000) / 1000
    return { id: l.order_item_id, fulfilled: Math.max(0, share) }
  })
}

export function ProduceTab({ locationName }: { locationName: string }) {
  const { t } = useI18n()
  const fb = useFeedback()
  const queue = useQuery({ queryKey: QK_QUEUE, queryFn: prod.productionQueue })
  const tickets = useQuery({ queryKey: QK_TICKETS, queryFn: prod.listTickets })
  const kcat = useQuery({ queryKey: QK_KCAT, queryFn: prod.kitchenCatalog })
  useLiveQueries(['order_items', 'stock_batches', 'kitchen_tickets'], [QK_QUEUE, QK_TICKETS])
  const { run, isBusy } = useAction([QK_QUEUE, QK_TICKETS])

  const [qty, setQty] = useState<Record<string, string>>({})
  const [adhoc, setAdhoc] = useState<{ item: string; qty: string; token: string } | null>(null)
  const [ask, setAsk] = useState<{ ticket: KitchenTicket; reprint: boolean } | null>(null)

  const groups = useMemo<Group[]>(() => {
    const byItem = new Map<string, Group>()
    for (const r of queue.data ?? []) {
      if (!r.catalog_item_id) continue
      let g = byItem.get(r.catalog_item_id)
      if (!g) { g = { key: r.catalog_item_id, catalogItemId: r.catalog_item_id, name: r.name_en, unit: r.unit || '', total: 0, lines: [], stores: [] }; byItem.set(r.catalog_item_id, g) }
      g.total += Number(r.planned_qty) || 0
      g.lines.push(r)
      if (!g.stores.includes(r.order_location)) g.stores.push(r.order_location)
    }
    return [...byItem.values()].sort((a, b) => a.name.localeCompare(b.name))
  }, [queue.data])

  const today = tickets.data ?? []
  const failed = today.filter(t => t.print_status === 'failed')
  const pendingPrint = today.filter(t => t.print_status === 'pending')

  async function printTicket(ticket: KitchenTicket, reprint: boolean) {
    const lines = prod.ticketLabel(ticket, { reprint, locationName, t })
    try { await printLabels([lines], `CK-${ticket.batch_code}`) } catch { /* user cancelled share */ }
    setAsk({ ticket, reprint })      // the browser can't confirm the printer — ask the human
  }

  async function produceGroup(g: Group) {
    const total = Number((qty[g.key] ?? String(g.total)).replace(',', '.'))
    if (!(total > 0)) { fb.toast(t('prod.qtyPositive'), 'bad'); return }
    // Over-production: the surplus is booked into central stock as an extra batch on this ticket.
    if (total > g.total) {
      const ok = await fb.confirm({
        title: t('prod.overTitle'),
        body: t('prod.overBody', { planned: num(g.total), made: num(total), surplus: num(total - g.total), unit: g.unit }),
        confirm: t('prod.overConfirm'),
      })
      if (!ok) return
    } else if (total < g.total) {
      // Under-production: completing with less than planned closes the queue line short.
      const ok = await fb.confirm({
        title: t('prod.underTitle'),
        body: t('prod.underBody', { made: num(total), planned: num(g.total), short: num(g.total - total), unit: g.unit }),
        confirm: t('prod.underConfirm'),
      })
      if (!ok) return
    }
    const ids = g.lines.map(l => l.order_item_id)
    const token = prod.plannedToken(ids)
    // No success toast here — the "did it print?" sheet is the confirmation, and a toast would cover it.
    const tk = await run(() => prod.produceTicket(token, g.catalogItemId, total, splitQty(total, g.lines)),
      { id: g.key })
    if (tk) { prod.clearPlannedToken(ids); setQty(q => { const n = { ...q }; delete n[g.key]; return n }); await printTicket(tk as KitchenTicket, false) }
  }

  async function produceAdhoc() {
    if (!adhoc) return
    const total = Number(adhoc.qty.replace(',', '.'))
    if (!adhoc.item) { fb.toast(t('prod.pickProduct'), 'bad'); return }
    if (!(total > 0)) { fb.toast(t('prod.qtyPositive'), 'bad'); return }
    const tk = await run(() => prod.produceTicket(adhoc.token, adhoc.item, total), { id: 'adhoc' })
    if (tk) { const t2 = tk as KitchenTicket; setAdhoc(null); await printTicket(t2, false) }
  }

  async function reprintAllFailed() {
    for (const tk of failed) { await printTicket(tk, true); break } // print one at a time so each gets its own confirm
  }

  async function answerPrint(outcome: 'printed' | 'failed') {
    if (!ask) return
    await run(() => prod.recordPrint(ask.ticket.id, outcome), { id: 'print' })
    setAsk(null)
  }

  const products = (kcat.data ?? []).filter(c => c.default_fulfillment !== 'purchase')

  return (
    <div className="prod-tab">
      {failed.length > 0 && (
        <div className="fail-banner">
          <div>
            <strong><AlertTriangle size={15} /> {t('prod.failBanner', { n: failed.length })}</strong>
            <small>{t('prod.failHint')}</small>
          </div>
          <Button variant="danger" size="sm" loading={isBusy('print')} onClick={reprintAllFailed}>{t('prod.reprintAll')}</Button>
        </div>
      )}

      {/* to-make queue, grouped by product */}
      {queue.isPending ? <Skeleton variant="cards" rows={3} /> : groups.length === 0 ? (
        <Empty icon={<Check size={32} />} title={t('prod.queueEmpty')}>{t('prod.queueEmptyHint')}</Empty>
      ) : groups.map(g => (
        <Card key={g.key} className="prod-card">
          <div className="prod-card-top">
            <div>
              <div className="prod-card-name">{g.name}</div>
              <div className="prod-card-meta">{t('prod.planned')}: {qtyUnit(g.total, g.unit)}{g.stores.length ? ` · ${g.stores.join(' / ')}` : ''}</div>
            </div>
            <Badge tone="info">{t('prod.toMake')}</Badge>
          </div>
          <div className="prod-card-act">
            <div className="qty-edit">
              <Input inputMode="decimal" aria-label={t('prod.qty')} value={qty[g.key] ?? String(g.total)} onChange={e => setQty(q => ({ ...q, [g.key]: e.target.value }))} />
              <span className="qty-unit">{g.unit}</span>
            </div>
            <Button variant="ok" className="btn-go" size="lg" block loading={isBusy(g.key)} icon={<Check size={18} />} onClick={() => produceGroup(g)}>
              {t('prod.makeAndPrint')}
            </Button>
          </div>
        </Card>
      ))}

      <Button variant="secondary" block className="mt-2" icon={<Plus size={16} />}
        onClick={() => setAdhoc({ item: '', qty: '', token: prod.newToken() })}>{t('prod.adhoc')}</Button>

      {/* completed today (reprintable) */}
      {today.length > 0 && (
        <div className="prod-done">
          <h3 className="prod-done-head">{t('prod.doneToday')}</h3>
          {today.map(tk => (
            <Card key={tk.id} className={`prod-done-row${tk.print_status === 'failed' ? ' is-fail' : ''}`}>
              <div className="prod-card-top">
                <div>
                  <div className="prod-card-name">{tk.item_name_snapshot}</div>
                  <div className="prod-card-meta">{qtyUnit(tk.qty, tk.unit_snapshot)} · #{tk.batch_code} · {fmtDateTime(tk.created_at)}</div>
                </div>
                <Badge tone={tk.print_status === 'printed' ? 'ok' : tk.print_status === 'failed' ? 'bad' : 'warn'}>
                  {t(tk.print_status === 'printed' ? 'prod.stPrinted' : tk.print_status === 'failed' ? 'prod.stFailed' : 'prod.stPending')}
                </Badge>
              </div>
              <Button variant={tk.print_status === 'failed' ? 'danger' : 'ghost'} size="sm" block icon={<Printer size={15} />}
                loading={isBusy('print')} onClick={() => printTicket(tk, true)}>{t('prod.reprint')}</Button>
            </Card>
          ))}
          {pendingPrint.length > 0 && <p className="muted small mt-1">{t('prod.pendingHint', { n: pendingPrint.length })}</p>}
        </div>
      )}

      {/* ad-hoc production */}
      <Sheet open={!!adhoc} onClose={() => setAdhoc(null)} size="sm" title={t('prod.adhocTitle')}
        footer={<><Button variant="ghost" onClick={() => setAdhoc(null)}>{t('common.cancel')}</Button>
          <Button variant="ok" className="btn-go" loading={isBusy('adhoc')} onClick={produceAdhoc}>{t('prod.makeAndPrint')}</Button></>}>
        <Field label={t('prod.product')} group>
          <SearchSelect value={adhoc?.item ?? ''} ariaLabel={t('prod.product')}
            placeholder={t('prod.pickProductPh')} searchPlaceholder={t('prod.searchProduct')} emptyText={t('prod.noMatch')}
            options={products.map(p => ({ value: p.id, label: p.name_en, alt: p.name_hu }))}
            onChange={v => setAdhoc(a => a && { ...a, item: v })} />
        </Field>
        <Field label={t('prod.qty')}><Input inputMode="decimal" value={adhoc?.qty ?? ''} onChange={e => setAdhoc(a => a && { ...a, qty: e.target.value })} /></Field>
      </Sheet>

      {/* "did it print?" — the browser never gets a printer receipt */}
      <Sheet open={!!ask} onClose={() => setAsk(null)} size="sm" title={t('prod.askTitle')}
        footer={<><Button variant="ghost" loading={isBusy('print')} onClick={() => answerPrint('failed')}>{t('prod.askNo')}</Button>
          <Button variant="ok" loading={isBusy('print')} onClick={() => answerPrint('printed')}>{t('prod.askYes')}</Button></>}>
        <p>{t('prod.askBody', { code: ask ? '#' + ask.ticket.batch_code : '' })}</p>
        <p className="muted small">{t('prod.askNote')}</p>
      </Sheet>
    </div>
  )
}
