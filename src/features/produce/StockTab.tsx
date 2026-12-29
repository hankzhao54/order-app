import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { PackagePlus, Trash2, Plus } from 'lucide-react'
import * as prod from '@/lib/produce'
import { postGoodsReceipt } from '@/lib/api'
import { useI18n } from '@/lib/i18n'
import { useLiveQueries } from '@/lib/query'
import { useAction } from '@/lib/useAction'
import { qtyUnit, fmtDateTime, fmtShortDate } from '@/lib/format'
import { useFeedback } from '@/ui/feedback'
import { Button, Empty, Field, Input, Skeleton } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import { SearchSelect } from '@/ui/SearchSelect'
import { Sheet } from '@/ui/Sheet'

const QK_STOCK = ['kitchen', 'stock']
const QK_KCAT = ['kitchen', 'catalog']
interface RLine { key: number; item: string; qty: string }

export function StockTab({ centralId, locationName }: { centralId: string | null; locationName: string }) {
  const { t } = useI18n()
  const fb = useFeedback()
  const stock = useQuery({ queryKey: QK_STOCK, queryFn: prod.kitchenStock })
  const kcat = useQuery({ queryKey: QK_KCAT, queryFn: prod.kitchenCatalog })
  useLiveQueries(['location_stock', 'stock_batches'], [QK_STOCK])
  const { run, isBusy } = useAction([QK_STOCK])
  const [recv, setRecv] = useState<{ supplier: string; lines: RLine[] } | null>(null)
  const [showInactive, setShowInactive] = useState(false)
  const seq = useMemo(() => ({ n: 0 }), [])

  const allItems = stock.data ?? []
  const inactiveN = allItems.filter(r => r.is_inactive).length
  const inactiveNeg = allItems.filter(r => r.is_inactive && Number(r.qty) < 0).length
  const items = showInactive ? allItems : allItems.filter(r => !r.is_inactive)
  const unitOf = useMemo(() => Object.fromEntries((kcat.data ?? []).map(c => [c.id, c.stock_unit || c.order_unit || ''])), [kcat.data])

  async function submitReceipt() {
    if (!recv || !centralId) return
    const lines = recv.lines.filter(l => l.item && Number(l.qty.replace(',', '.')) > 0)
    if (!lines.length) { fb.toast(t('prod.recvNeedLine'), 'bad'); return }
    const r = await run(() => postGoodsReceipt({
      location_id: centralId,
      supplier_name: recv.supplier.trim() || null,
      lines: lines.map(l => ({
        item_id: l.item, unit_name: unitOf[l.item] || 'db', unit_factor: 1,
        qty: Number(l.qty.replace(',', '.')), unit_price_net: 0, vat_rate: 27,   // quantity only — no price
      })),
    }), { id: 'recv', success: t('prod.recvOk') })
    if (r !== undefined) setRecv(null)
  }

  const products = (kcat.data ?? [])

  return (
    <div className="stock-tab">
      <div className="toggle-bar">
        <span>{t('prod.stockScope', { loc: locationName })}</span>
        <Button size="sm" variant="secondary" icon={<PackagePlus size={15} />}
          onClick={() => setRecv({ supplier: '', lines: [{ key: ++seq.n, item: '', qty: '' }] })}>{t('prod.receive')}</Button>
      </div>
      {inactiveN > 0 && (
        <label className="check inactive-toggle" style={{ padding: '6px 2px' }}>
          <input type="checkbox" checked={showInactive} onChange={e => setShowInactive(e.target.checked)} />
          {t('inv.showInactive', { n: inactiveN })}
          {inactiveNeg > 0 && <span className="neg">· {t('inv.inactiveNeg', { n: inactiveNeg })}</span>}
        </label>
      )}

      {stock.isPending ? <Skeleton rows={6} /> : items.length === 0 ? (
        <Empty title={t('prod.stockEmpty')} />
      ) : items.map(r => (
        <div key={r.catalog_item_id} className={`inv-row${r.is_inactive ? ' inactive' : ''}`}>
          <div>
            <div className="prod-card-name"><HuName text={r.name_en} entityType="catalog_item" />
              {r.is_inactive && <span className="inactive-badge" style={{ marginLeft: 6 }}>{t('inv.inactiveBadge', { n: r.days_inactive ?? 0 })}</span>}
            </div>
            <div className="prod-card-meta">
              {t('prod.lastChange')}: {r.last_change ? fmtDateTime(r.last_change) : t('inv.noRecord')}
              {r.earliest_expiry && <> · {t('prod.lbl.expiry')} {fmtShortDate(r.earliest_expiry)}</>}
            </div>
          </div>
          <div className="qty-val">{qtyUnit(r.qty, r.stock_unit)}</div>
        </div>
      ))}

      <Sheet open={!!recv} onClose={() => setRecv(null)} title={t('prod.recvTitle')}
        footer={<><Button variant="ghost" onClick={() => setRecv(null)}>{t('common.cancel')}</Button>
          <Button variant="primary" loading={isBusy('recv')} onClick={submitReceipt}>{t('prod.recvSave')}</Button></>}>
        <p className="muted small">{t('prod.recvNote')}</p>
        <Field label={t('prod.supplier')}><Input value={recv?.supplier ?? ''} onChange={e => setRecv(s => s && { ...s, supplier: e.target.value })} /></Field>
        {recv?.lines.map((l, i) => (
          <div key={l.key} className="recv-line">
            <SearchSelect value={l.item} ariaLabel={t('prod.product')}
              placeholder={t('prod.pickProductPh')} searchPlaceholder={t('prod.searchProduct')} emptyText={t('prod.noMatch')}
              options={products.map(p => ({ value: p.id, label: p.name_en, alt: p.name_hu }))}
              onChange={v => setRecv(s => s && { ...s, lines: s.lines.map(x => x.key === l.key ? { ...x, item: v } : x) })} />
            <div className="qty-edit">
              <Input inputMode="decimal" placeholder={t('prod.qty')} value={l.qty}
                onChange={e => setRecv(s => s && { ...s, lines: s.lines.map(x => x.key === l.key ? { ...x, qty: e.target.value } : x) })} />
              <span className="qty-unit">{unitOf[l.item] || ''}</span>
            </div>
            {recv.lines.length > 1 && <Button size="sm" variant="ghost" aria-label={t('common.remove')} icon={<Trash2 size={14} />}
              onClick={() => setRecv(s => s && { ...s, lines: s.lines.filter(x => x.key !== l.key) })} />}
            {i === recv.lines.length - 1 && <Button size="sm" variant="ghost" aria-label={t('prod.addLine')} icon={<Plus size={14} />}
              onClick={() => setRecv(s => s && { ...s, lines: [...s.lines, { key: ++seq.n, item: '', qty: '' }] })} />}
          </div>
        ))}
      </Sheet>
    </div>
  )
}
