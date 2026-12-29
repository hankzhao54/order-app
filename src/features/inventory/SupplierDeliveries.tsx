import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { Ban, Plus, Search, Trash2, Truck } from 'lucide-react'
import * as api from '@/lib/api'
import { useAuth } from '@/lib/auth'
import { useI18n, itemName } from '@/lib/i18n'
import { useCatalog, useItemUnits, useSuppliers } from '@/lib/refdata'
import { useLiveQueries } from '@/lib/query'
import { QK, useAction } from '@/lib/useAction'
import { fmtDate, fmtDateTime, huf, num } from '@/lib/format'
import { matchesWithZh, useTranslations } from '@/lib/translations'
import { todayISO } from '@/lib/dates'
import { packPrice, parseQty, priceChange, receiptTotals, unitsFor, type PackUnit } from '@/lib/purchasing'
import { useFeedback } from '@/ui/feedback'
import { Badge, Button, Card, Empty, Field, Input, Select, Skeleton } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import { Sheet } from '@/ui/Sheet'
import type { CatalogItem } from '@/lib/types'

const VAT = [27, 18, 5, 0]

/** Supplier deliveries for one site: the list, and the form to book a new one (replaces Fruitsys "Bevételezés"). */
export function SupplierDeliveries({ locId, locName }: { locId: string; locName: string }) {
  const { t, lang } = useI18n()
  const key = [...QK.receipts, locId]
  const receipts = useQuery({ queryKey: key, enabled: !!locId, queryFn: () => api.listGoodsReceipts({ locationId: locId, limit: 60 }) })
  useLiveQueries(['goods_receipts'], [key])
  const catalog = useCatalog()
  const [adding, setAdding] = useState(false)
  const [open, setOpen] = useState<api.GoodsReceipt | null>(null)
  const byId = useMemo(() => new Map((catalog.data ?? []).map(c => [c.id, c])), [catalog.data])
  const list = receipts.data ?? []
  const month = list.filter(r => !r.voided_at && r.received_on >= todayISO().slice(0, 8) + '01')

  return (
    <div className="stack">
      <div className="toolbar wrap">
        <span className="grow muted small">{t('gr.monthTotal', { n: month.length, sum: huf(month.reduce((a, r) => a + r.total_net, 0)) })}</span>
        <Button variant="primary" icon={<Plus size={16} />} onClick={() => setAdding(true)}>{t('gr.new')}</Button>
      </div>

      {receipts.isPending ? <Skeleton rows={5} /> : !list.length ? (
        <Empty icon={<Truck size={36} />} title={t('gr.none')}>{t('gr.noneHint', { loc: locName })}</Empty>
      ) : (
        <Card>
          {list.map(r => (
            <button key={r.id} type="button" className={`task-row as-button${r.voided_at ? ' voided' : ''}`} onClick={() => setOpen(r)}>
              <div className="grow">
                <div className="task-name">{r.supplier_name || t('gr.noSupplier')} {r.voided_at && <Badge tone="bad">{t('gr.voided')}</Badge>}</div>
                <div className="muted small">
                  {fmtDate(r.received_on)}{r.invoice_no ? ` · ${r.invoice_no}` : ''} · {t('gr.lines', { n: r.lines.length })}
                  {r.lines[0] ? ` · ${r.lines.slice(0, 3).map(l => itemName(lang, byId.get(l.catalog_item_id))).join(', ')}${r.lines.length > 3 ? '…' : ''}` : ''}
                </div>
              </div>
              <div className="num"><b>{huf(r.total_net)}</b><div className="muted small">{t('gr.gross', { v: huf(r.total_gross) })}</div></div>
            </button>
          ))}
        </Card>
      )}

      {adding && <NewReceiptSheet locId={locId} locName={locName} recent={list} onClose={() => setAdding(false)} />}
      {open && <ReceiptSheet receipt={open} byId={byId} onClose={() => setOpen(null)} />}
    </div>
  )
}

interface DraftLine { key: number; item: CatalogItem; units: PackUnit[]; unit: string; qty: string; price: string; vat: number }

function NewReceiptSheet({ locId, locName, recent, onClose }: { locId: string; locName: string; recent: api.GoodsReceipt[]; onClose: () => void }) {
  const { t, lang } = useI18n()
  const trans = useTranslations()
  const fb = useFeedback()
  const catalog = useCatalog()
  const suppliers = useSuppliers()
  const units = useItemUnits()
  const { run, isBusy } = useAction([QK.receipts, QK.stock, QK.catalog, QK.units])
  const [supplierId, setSupplierId] = useState('')
  const [invoice, setInvoice] = useState('')
  const [day, setDay] = useState(todayISO())
  const [note, setNote] = useState('')
  const [q, setQ] = useState('')
  const [lines, setLines] = useState<DraftLine[]>([])
  const [seq, setSeq] = useState(1)

  const packsBy = useMemo(() => {
    const m = new Map<string, PackUnit[]>()
    for (const u of [...(units.data ?? [])].sort((a, b) => a.sort - b.sort)) {
      if (!m.has(u.catalog_item_id)) m.set(u.catalog_item_id, [])
      m.get(u.catalog_item_id)!.push({ name: u.name, factor: u.factor })
    }
    return m
  }, [units.data])

  const sups = useMemo(() => [...(suppliers.data ?? [])].filter(s => s.name !== 'test')
    .sort((a, b) => Number(b.is_active) - Number(a.is_active) || a.name.localeCompare(b.name)), [suppliers.data])
  const hits = q.trim().length < 2 ? [] : (catalog.data ?? []).filter(c => matchesWithZh([c.name_en, c.name_hu], q, trans.index, 'catalog_item')).slice(0, 12)

  function add(item: CatalogItem) {
    const packs = packsBy.get(item.id) ?? []
    const opts = unitsFor(item.stock_unit || item.order_unit, packs)
    // default: the pack used most often on deliveries (first non-base entry), else the stock unit
    const def = packs.find(p => p.factor !== 1) ?? opts[0] ?? { name: item.stock_unit || '', factor: 1 }
    const price = packPrice(item.last_price, def.factor)
    setLines(ls => [...ls, { key: seq, item, units: opts.length ? opts : [def], unit: def.name, qty: '', price: price != null ? String(price) : '', vat: Number(item.vat_rate ?? 27) }])
    setSeq(s => s + 1)
    setQ('')
  }
  const upd = (key: number, patch: Partial<DraftLine>) => setLines(ls => ls.map(l => (l.key === key ? { ...l, ...patch } : l)))

  const parsed = lines.map(l => {
    const u = l.units.find(x => x.name === l.unit) ?? { name: l.unit, factor: 1 }
    return { l, u, qty: parseQty(l.qty), price: parseQty(l.price) ?? 0 }
  })
  const totals = receiptTotals(parsed.map(p => ({ qty: p.qty ?? 0, unit_price_net: p.price, vat_rate: p.l.vat })))
  const ready = parsed.length > 0 && parsed.every(p => p.qty != null && p.qty > 0 && p.price >= 0)

  async function post() {
    if (!ready) { fb.toast(t('gr.fixLines')); return }
    const sup = sups.find(s => s.id === supplierId)
    const inv = invoice.trim().toLowerCase()
    const dup = inv && recent.find(r => !r.voided_at && (r.invoice_no || '').trim().toLowerCase() === inv && (r.supplier_id || '') === supplierId)
    if (dup && !await fb.confirm({ title: t('gr.dupTitle', { inv: invoice.trim() }), body: t('gr.dupBody', { d: fmtDate(dup.received_on), sum: huf(dup.total_net) }), danger: true, confirm: t('gr.post') })) return
    if (!await fb.confirm({ title: t('gr.postTitle', { n: parsed.length, sum: huf(totals.net) }), body: t('gr.postBody', { loc: locName, sup: sup?.name || t('gr.noSupplier') }) })) return
    const r = await run(() => api.postGoodsReceipt({
      location_id: locId, supplier_id: supplierId || null, invoice_no: invoice, received_on: day, note,
      lines: parsed.map(p => ({ item_id: p.l.item.id, unit_name: p.u.name, unit_factor: p.u.factor, qty: p.qty!, unit_price_net: p.price, vat_rate: p.l.vat })),
    }), { id: 'post', success: t('gr.posted') })
    if (r !== undefined) onClose()
  }

  return (
    <Sheet open onClose={onClose} size="lg" title={<div><div>{t('gr.new')}</div><div className="muted small">{locName}</div></div>}
      footer={<>
        <span className="grow"><b>{huf(totals.net)}</b> <span className="muted small">{t('gr.netGross', { v: huf(totals.gross) })}</span></span>
        <Button variant="primary" size="lg" disabled={!ready} loading={isBusy('post')} onClick={post}>{t('gr.post')}</Button>
      </>}>
      <div className="grid-3">
        <Field label={t('gr.supplier')}>
          <Select value={supplierId} onChange={e => setSupplierId(e.target.value)}>
            <option value="">{t('gr.pickSupplier')}</option>
            {sups.map(s => <option key={s.id} value={s.id}>{s.name}{s.is_active ? '' : ' ·'}</option>)}
          </Select>
        </Field>
        <Field label={t('gr.invoiceNo')}><Input value={invoice} onChange={e => setInvoice(e.target.value)} placeholder="A-123/2026" /></Field>
        <Field label={t('gr.date')}><Input type="date" value={day} max={todayISO()} onChange={e => setDay(e.target.value)} /></Field>
      </div>

      <div className="search mt-2">
        <Search size={18} aria-hidden />
        <Input type="search" placeholder={t('gr.addItem')} value={q} onChange={e => setQ(e.target.value)} autoFocus />
      </div>
      {hits.length > 0 && (
        <div className="chips mt-1">
          {hits.map(c => <button key={c.id} type="button" className="tally-chip add-chip" onClick={() => add(c)}>+ <HuName text={itemName(lang, c)} sourceHu={c.name_hu} entityType="catalog_item" editable={false} /></button>)}
        </div>
      )}

      {!lines.length ? <p className="muted small mt-2">{t('gr.emptyHint')}</p> : (
        <div className="gr-lines mt-2">
          {parsed.map(({ l, u, qty, price }) => {
            const perStock = u.factor > 0 ? price / u.factor : 0
            const change = price > 0 ? priceChange(perStock, l.item.last_price) : null
            return (
              <div key={l.key} className="gr-line">
                <div className="gr-line-head">
                  <b className="grow"><HuName text={itemName(lang, l.item)} sourceHu={l.item.name_hu} entityType="catalog_item" /></b>
                  <button type="button" className="icon-btn" aria-label={t('common.remove')} onClick={() => setLines(ls => ls.filter(x => x.key !== l.key))}><Trash2 size={16} /></button>
                </div>
                <div className="gr-line-fields">
                  <Input className="w-qty" inputMode="decimal" placeholder={t('common.qty')} value={l.qty} onChange={e => upd(l.key, { qty: e.target.value })} />
                  <Select value={l.unit} onChange={e => {
                    const nu = l.units.find(x => x.name === e.target.value)
                    const p = nu ? packPrice(perStock || l.item.last_price, nu.factor) : null
                    upd(l.key, { unit: e.target.value, price: p != null && p > 0 ? String(p) : l.price })
                  }}>
                    {l.units.map(x => <option key={x.name} value={x.name}>{x.name}{x.factor !== 1 ? ` (${num(x.factor)} ${l.item.stock_unit || ''})` : ''}</option>)}
                  </Select>
                  <Input className="w-price" inputMode="decimal" placeholder={t('gr.netPrice')} value={l.price} onChange={e => upd(l.key, { price: e.target.value })} />
                  <Select className="w-vat" value={l.vat} onChange={e => upd(l.key, { vat: Number(e.target.value) })}>
                    {VAT.map(v => <option key={v} value={v}>{v}%</option>)}
                  </Select>
                </div>
                <div className="muted small row gap-1 wrap">
                  <span>{qty ? huf(qty * price) : '—'}</span>
                  {change != null && Math.abs(change) >= 5 && <Badge tone={change > 0 ? 'warn' : 'ok'}>{t('gr.priceChange', { p: `${change > 0 ? '+' : ''}${num(change)}` })}</Badge>}
                  {qty != null && qty <= 0 && <Badge tone="bad">{t('inv.enterQty')}</Badge>}
                </div>
              </div>
            )
          })}
        </div>
      )}

      <Field label={t('gr.note')} className="mt-2"><Input value={note} onChange={e => setNote(e.target.value)} /></Field>
    </Sheet>
  )
}

function ReceiptSheet({ receipt: r, byId, onClose }: { receipt: api.GoodsReceipt; byId: Map<string, CatalogItem>; onClose: () => void }) {
  const { t, lang } = useI18n()
  const { can } = useAuth()
  const fb = useFeedback()
  const { run, isBusy } = useAction([QK.receipts, QK.stock])
  const fresh = Date.now() - new Date(r.created_at).getTime() < 48 * 3600_000
  const mayVoid = !r.voided_at && (can('inventory.anyLocation') || fresh)

  async function doVoid() {
    const reason = await fb.prompt({ title: t('gr.voidTitle'), body: t('gr.voidBody'), placeholder: t('gr.voidReason'), confirm: t('gr.void') })
    if (reason == null) return
    const res = await run(() => api.voidGoodsReceipt(r.id, reason), { id: 'void', success: t('gr.voidedOk') })
    if (res !== undefined) onClose()
  }

  return (
    <Sheet open onClose={onClose} size="lg"
      title={<div><div>{r.supplier_name || t('gr.noSupplier')} {r.voided_at && <Badge tone="bad">{t('gr.voided')}</Badge>}</div>
        <div className="muted small">#{r.no} · {fmtDate(r.received_on)}{r.invoice_no ? ` · ${r.invoice_no}` : ''} · {r.created_by_name || ''} {fmtDateTime(r.created_at)}</div></div>}
      footer={<>
        {mayVoid && <Button variant="ghost" className="text-bad" icon={<Ban size={16} />} loading={isBusy('void')} onClick={doVoid}>{t('gr.void')}</Button>}
        <span className="grow" />
        <span><b>{huf(r.total_net)}</b> <span className="muted small">{t('gr.netGross', { v: huf(r.total_gross) })}</span></span>
      </>}>
      <div className="table-wrap">
        <table className="table">
          <thead><tr><th>{t('common.item')}</th><th className="num">{t('common.qty')}</th><th className="num">{t('gr.netPrice')}</th><th className="num">{t('common.total')}</th></tr></thead>
          <tbody>
            {r.lines.map(l => (
              <tr key={l.id}>
                <td><HuName text={itemName(lang, byId.get(l.catalog_item_id))} sourceHu={byId.get(l.catalog_item_id)?.name_hu} entityType="catalog_item" /></td>
                <td className="num">{num(l.qty)} {l.unit_name}</td>
                <td className="num">{huf(l.unit_price_net)} <span className="muted small">{l.vat_rate}%</span></td>
                <td className="num">{huf(l.qty * l.unit_price_net)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {r.note && <p className="muted small mt-2">{r.note}</p>}
      {r.voided_at && <p className="text-bad small mt-2">{t('gr.voidedAt', { at: fmtDateTime(r.voided_at), why: r.void_reason || '—' })}</p>}
    </Sheet>
  )
}
