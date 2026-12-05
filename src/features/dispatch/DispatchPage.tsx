import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { Archive, Check, FileText, MapPin, PackageCheck, Phone, Tag, Truck, Undo2, X } from 'lucide-react'
import * as api from '@/lib/api'
import { useAuth } from '@/lib/auth'
import { useI18n } from '@/lib/i18n'
import type { MessageKey } from '@/lib/i18n/en'
import { useLiveQueries } from '@/lib/query'
import { QK, useAction } from '@/lib/useAction'
import { useCatalog, useCompanyInfo, useLocations } from '@/lib/refdata'
import { useRecipes } from '@/features/recipes/hooks'
import { isWeekCloseTerminal, LINE_TONE } from '@/lib/status'
import { todayISO } from '@/lib/dates'
import { fmtDate, fmtDateTime, num } from '@/lib/format'
import {
  buildStops, deliveryDays, huDate, isDeliverable, isShippable, isWaiting, noLabel, printDeliveryNotes, shipLabelLines, shipQty, storeName,
  type NoteContext, type Stop,
} from '@/lib/delivery'
import { printLabels } from '@/lib/labelPrint'
import { useFeedback } from '@/ui/feedback'
import { Sheet } from '@/ui/Sheet'
import { Badge, Button, Card, Empty, Field, Input, PageHeader, Segmented, Skeleton } from '@/ui/primitives'
import type { OrderLine } from '@/lib/types'

/**
 * Delivery, the noodle-factory way: one card per store, "Packed" mark, a printed delivery note
 * (A4, Hungarian) and a shipping label. "Delivered" books everything into the store's stock —
 * the signed paper note is the record, stores do not confirm in the app.
 */
export default function DispatchPage() {
  const { t } = useI18n()
  const { can } = useAuth()
  const fb = useFeedback()
  const [view, setView] = useState<'active' | 'done'>('active')
  const [delivering, setDelivering] = useState<Stop | null>(null)
  const [pickedDay, setPickedDay] = useState<string | null>(null)
  const key = [...QK.orders, 'dispatch']
  const q = useQuery({
    queryKey: key,
    queryFn: () => api.listOrders({ statuses: ['in_progress', 'completed'], excludeTypes: ['procurement'], ascending: true, limit: 500 }),
  })
  useLiveQueries(['orders', 'order_items'], [QK.orders])
  const { run, isBusy } = useAction([QK.orders, QK.central, QK.buy])
  const locations = useLocations()
  const catalog = useCatalog()
  const company = useCompanyInfo()
  const recipes = useRecipes()

  const stops = useMemo(
    () => buildStops(q.data ?? [], locations.data ?? [], company.data?.delivery_weekday),
    [q.data, locations.data, company.data?.delivery_weekday],
  )
  const ctx: NoteContext = useMemo(() => {
    const cat = new Map((catalog.data ?? []).map(c => [c.id, c]))
    const rec = new Map((recipes.data ?? []).map(r => [r.id, r.allergens ?? []]))
    const recipeAllergens = new Map<string, string[]>()
    for (const c of catalog.data ?? []) if (c.recipe_ref && rec.get(c.recipe_ref)?.length) recipeAllergens.set(c.id, rec.get(c.recipe_ref)!)
    return { company: company.data ?? {}, catalog: cat, recipeAllergens }
  }, [catalog.data, recipes.data, company.data])

  const today = todayISO()
  const { days, initial } = useMemo(() => deliveryDays(stops, today), [stops, today])
  const day = pickedDay && days.includes(pickedDay) ? pickedDay : initial
  const dayStops = stops.filter(s => s.date === day)
  const openOn = (d: string) => stops.some(s => s.date === d && s.lines.some(l => isDeliverable(l) || isWaiting(l)))
  const visible = dayStops.filter(s => view === 'active'
    ? s.lines.some(l => l.dispatch_status !== 'received')
    : s.lines.some(l => l.dispatch_status === 'received'))
  const unfinished = stops.reduce((n, s) => n + s.lines.filter(l => !isWeekCloseTerminal(l.dispatch_status)).length, 0)
  const packedN = dayStops.filter(s => s.packed).length
  const doneN = dayStops.filter(s => !s.lines.some(l => l.dispatch_status !== 'received' && l.dispatch_status !== 'unavailable')).length

  async function closeWeek() {
    const orders = q.data ?? []
    if (unfinished > 0) { fb.toast(t('dispatch.closeBlocked', { n: unfinished }), 'bad'); return }
    if (!orders.length) { fb.toast(t('dispatch.nothingToClose')); return }
    if (!await fb.confirm({ title: t('dispatch.closeTitle', { n: orders.length }), body: t('dispatch.closeBody') })) return
    await run(() => api.setOrdersStatus(orders.map(o => o.id), 'archive'), { id: 'close', success: t('dispatch.closed', { n: orders.length }) })
  }

  async function printNotes(list: Stop[]) {
    if (!list.length) return
    const waiting = list.reduce((n, s) => n + s.lines.filter(isWaiting).length, 0)
    if (waiting > 0 && !await fb.confirm({ title: t('deliv.waitingTitle', { n: waiting }), body: t('deliv.waitingBody'), confirm: t('deliv.printAnyway') })) return
    if (!printDeliveryNotes(list, ctx)) fb.toast(t('deliv.popupBlocked'), 'bad')
  }
  async function printShipLabels(list: Stop[]) {
    const withGoods = list.filter(s => s.lines.some(isShippable))
    if (!withGoods.length) { fb.toast(t('deliv.nothingShippable')); return }
    try { await printLabels(withGoods.map(s => shipLabelLines(s, ctx.catalog)), list.length === 1 ? `ship-${list[0].nos.join('-')}` : 'ship') }
    catch (e) { if ((e as Error)?.name !== 'AbortError') fb.error(e) }
  }
  async function none(line: OrderLine) {
    const reason = await fb.prompt({
      title: t('kitchen.noneTitle', { name: line.item_name_snapshot }),
      choices: [t('reason.outOfStock'), t('reason.notFound')],
      placeholder: t('buy.otherReason'),
      confirm: t('kitchen.markNone'),
    })
    if (reason) await run(() => api.markUnavailable(line.id, reason), { id: line.id })
  }

  return (
    <div className="page">
      <PageHeader
        title={t('dispatch.title')}
        subtitle={day ? t('deliv.summary', { stores: dayStops.length, packed: packedN, done: doneN }) : undefined}
        actions={<>
          <Segmented value={view} onChange={setView} options={[{ value: 'active', label: t('dispatch.active') }, { value: 'done', label: t('deliv.delivered') }]} />
          {dayStops.length > 0 && <>
            <Button variant="ghost" icon={<FileText size={16} />} onClick={() => printNotes(dayStops.filter(s => s.lines.some(isShippable)))}>{t('deliv.allNotes')}</Button>
            <Button variant="ghost" icon={<Tag size={16} />} onClick={() => printShipLabels(dayStops)}>{t('deliv.allLabels')}</Button>
          </>}
          {can('dispatch.bulk') && (
            <Button icon={<Archive size={16} />} loading={isBusy('close')} onClick={closeWeek} title={unfinished ? t('dispatch.closeBlocked', { n: unfinished }) : undefined}>
              {t('dispatch.closeWeek')}{unfinished > 0 ? ` (${unfinished})` : ''}
            </Button>
          )}
        </>}
      />

      {days.length > 1 && (
        <div className="day-picker" role="tablist" aria-label={t('deliv.day')}>
          {days.map(d => {
            const overdue = d < today && openOn(d)
            return (
              <button key={d} type="button" role="tab" aria-selected={d === day}
                className={`day-chip${d === day ? ' on' : ''}${overdue ? ' overdue' : ''}`} onClick={() => setPickedDay(d)}>
                <span>{fmtDate(d)}</span>
                <small>{overdue ? t('deliv.overdue') : d === today ? t('deliv.today') : t('deliv.nStores', { n: stops.filter(s => s.date === d).length })}</small>
              </button>
            )
          })}
        </div>
      )}

      {q.isPending ? <Skeleton variant="cards" rows={3} /> : !visible.length ? (
        <Empty icon={<Truck size={36} />} title={view === 'active' ? t('dispatch.empty') : t('deliv.noneDelivered')}>{view === 'active' ? t('dispatch.emptyHint') : null}</Empty>
      ) : (
        <div className="stack">
          {visible.map(s => (
            <StopCard key={s.location.id} stop={s} view={view} busy={isBusy}
              onPacked={p => run(() => api.setOrdersPacked(s.orders.filter(o => !o.delivered_at || s.lines.some(l => l.order_id === o.id && l.dispatch_status !== 'received')).map(o => o.id), p),
                { id: 'pack' + s.location.id, success: p ? t('deliv.packedToast', { store: storeName(s.location) }) : undefined })}
              onNote={() => printNotes([s])}
              onLabel={() => printShipLabels([s])}
              onDeliver={() => setDelivering(s)}
              onBought={l => run(() => api.markBought(l.id), { id: l.id })}
              onNone={none}
            />
          ))}
        </div>
      )}

      <DeliverSheet stop={delivering} onClose={() => setDelivering(null)}
        onDone={async (stop, name, print) => {
          const ids = stop.lines.filter(isDeliverable).map(l => l.id)
          const ok = await run(() => api.deliverItems(ids, name), { id: 'deliver', success: t('deliv.deliveredToast', { n: ids.length, store: storeName(stop.location) }) })
          if (ok !== undefined) {
            setDelivering(null)
            if (print) printDeliveryNotes([{ ...stop, delivered: { at: new Date().toISOString(), by: name || null } }], ctx)
          }
        }}
        busy={isBusy('deliver')} />
    </div>
  )
}

const RANK: Record<string, number> = { ready: 0, short: 0, dispatched: 1, pending: 2, procuring: 3, unavailable: 4, received: 5 }
const rank = (l: OrderLine) => RANK[l.dispatch_status] ?? 9

function StopCard({ stop: s, view, busy, onPacked, onNote, onLabel, onDeliver, onBought, onNone }: {
  stop: Stop; view: 'active' | 'done'; busy: (id: string) => boolean
  onPacked: (p: boolean) => void; onNote: () => void; onLabel: () => void; onDeliver: () => void
  onBought: (l: OrderLine) => void; onNone: (l: OrderLine) => void
}) {
  const { t } = useI18n()
  const deliverable = s.lines.filter(isDeliverable)
  const waiting = s.lines.filter(isWaiting).length
  const missing = s.lines.filter(l => l.dispatch_status === 'unavailable').length
  const lines = s.lines
    .filter(l => view === 'done' ? l.dispatch_status === 'received' : l.dispatch_status !== 'received')
    .sort((a, b) => rank(a) - rank(b) || a.item_name_snapshot.localeCompare(b.item_name_snapshot))
  const loc = s.location
  const open = deliverable.length > 0 || waiting > 0
  return (
    <Card className={`store-card stop${s.packed && open ? ' is-packed' : ''}`}>
      <div className="stop-head">
        <div className="grow stop-who">
          <div className="row gap-1 wrap">
            <b className="store-name">{storeName(loc)}</b>
            {s.nos.length > 0 && <span className="stop-no mono">{noLabel(s.nos)}</span>}
          </div>
          {(loc.address || loc.phone || loc.contact_person) && (
            <div className="muted small stop-addr">
              {loc.address && <span><MapPin size={13} /> {loc.address}</span>}
              {(loc.contact_person || loc.phone) && <span><Phone size={13} /> {[loc.contact_person, loc.phone].filter(Boolean).join(' · ')}</span>}
            </div>
          )}
          {loc.delivery_notes && <div className="small stop-note">{loc.delivery_notes}</div>}
        </div>
        <div className="counts">
          {deliverable.length > 0 && <Badge tone="ok">{t('dispatch.nReady', { n: deliverable.length })}</Badge>}
          {waiting > 0 && <Badge>{t('deliv.nWaiting', { n: waiting })}</Badge>}
          {missing > 0 && <Badge tone="bad">{t('dispatch.nNone', { n: missing })}</Badge>}
          {s.delivered && !open && <Badge tone="info">{t('deliv.deliveredAt', { time: fmtDateTime(s.delivered.at) })}</Badge>}
        </div>
      </div>

      {s.packed && open && (
        <div className="packed-bar">
          <PackageCheck size={16} />
          <span className="grow">{t('deliv.packedBy', { time: fmtDateTime(s.packed.at), name: s.packed.by || '—' })}</span>
          <Button size="sm" variant="ghost" icon={<Undo2 size={14} />} loading={busy('pack' + loc.id)} onClick={() => onPacked(false)}>{t('deliv.undo')}</Button>
        </div>
      )}
      {s.delivered?.by && !open && <div className="muted small pad-x">{t('deliv.signedBy', { name: s.delivered.by })}</div>}

      <div className="stop-actions">
        <Button size="sm" variant="ghost" icon={<FileText size={16} />} onClick={onNote} disabled={!s.lines.some(isShippable)}>{t('deliv.note')}</Button>
        <Button size="sm" variant="ghost" icon={<Tag size={16} />} onClick={onLabel} disabled={!s.lines.some(isShippable)}>{t('deliv.label')}</Button>
        <span className="grow" />
        {view === 'active' && open && !s.packed && (
          <Button size="sm" icon={<PackageCheck size={16} />} loading={busy('pack' + loc.id)} onClick={() => onPacked(true)}>{t('deliv.packed')}</Button>
        )}
        {view === 'active' && (
          <Button size="sm" variant="primary" icon={<Truck size={16} />} disabled={!deliverable.length} onClick={onDeliver}>
            {t('deliv.deliver', { n: deliverable.length })}
          </Button>
        )}
      </div>

      {!lines.length ? <p className="muted small pad">{t('dispatch.allSent')}</p> : lines.map(l => {
        const isBuy = l.fulfillment_type === 'purchase'
        const b = busy(l.id)
        return (
          <div key={l.id} className={`dline st-${l.dispatch_status}`}>
            <div className="grow">
              <div className="dline-name">{l.item_name_snapshot}{isBuy && <span className="muted"> · 🛒</span>}</div>
              <div className="muted small mono">
                {l.dispatch_status === 'short' ? `${num(l.fulfilled_qty)} / ${num(l.quantity)}` : num(isShippable(l) ? shipQty(l) : l.quantity)} {l.unit_snapshot}
                {l.unavail_reason && ` · ${l.unavail_reason}`}
              </div>
            </div>
            <div className="row gap-1 wrap end">
              {l.dispatch_status === 'pending' && isBuy ? (
                <>
                  <Button size="sm" variant="ok" icon={<Check size={16} />} loading={b} onClick={() => onBought(l)}>{t('buy.bought')}</Button>
                  <Button size="sm" variant="ghost" className="text-bad" icon={<X size={16} />} onClick={() => onNone(l)}>{t('kitchen.none')}</Button>
                </>
              ) : l.dispatch_status === 'procuring' ? (
                <>
                  <Badge tone="buy">{t('lstatus.procuring')}</Badge>
                  <Button size="sm" variant="ok" icon={<Check size={16} />} loading={b} onClick={() => onBought(l)}>{t('buy.bought')}</Button>
                </>
              ) : (
                <Badge tone={LINE_TONE[l.dispatch_status]}>{l.dispatch_status === 'pending' ? t('dispatch.inKitchen') : t(`lstatus.${l.dispatch_status}` as MessageKey)}</Badge>
              )}
            </div>
          </div>
        )
      })}
    </Card>
  )
}

function DeliverSheet({ stop, onClose, onDone, busy }: {
  stop: Stop | null; onClose: () => void; busy: boolean
  onDone: (s: Stop, receivedBy: string, print: boolean) => void
}) {
  const { t } = useI18n()
  const [name, setName] = useState('')
  const [print, setPrint] = useState(false)
  if (!stop) return null
  const lines = stop.lines.filter(isDeliverable)
  const waiting = stop.lines.filter(isWaiting)
  return (
    <Sheet open onClose={onClose} title={t('deliv.sheetTitle', { store: storeName(stop.location) })}
      footer={<>
        <Button variant="ghost" onClick={onClose}>{t('common.cancel')}</Button>
        <span className="grow" />
        <Button variant="primary" size="lg" icon={<Truck size={18} />} loading={busy} disabled={!lines.length}
          onClick={() => onDone(stop, name, print)}>{t('deliv.confirm', { n: lines.length })}</Button>
      </>}>
      <div className="stack">
        <p className="muted small">{t('deliv.sheetHint', { date: huDate(stop.date) })}</p>
        <div className="deliver-list">
          {lines.map(l => (
            <div key={l.id} className="deliver-row">
              <span className="grow">{l.item_name_snapshot}</span>
              <b className="mono">{num(shipQty(l))}</b> <span className="muted">{l.unit_snapshot}</span>
            </div>
          ))}
        </div>
        {waiting.length > 0 && <p className="note-warn small">{t('deliv.waitingStay', { n: waiting.length })}</p>}
        <Field label={t('deliv.receivedBy')} hint={t('deliv.receivedByHint')}>
          <Input value={name} onChange={e => setName(e.target.value)} placeholder={stop.location.contact_person ?? ''} autoComplete="off" />
        </Field>
        <label className="check-row">
          <input type="checkbox" checked={print} onChange={e => setPrint(e.target.checked)} />
          <span>{t('deliv.printAfter')}</span>
        </label>
      </div>
    </Sheet>
  )
}
