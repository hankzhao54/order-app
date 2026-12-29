import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ClipboardList, Check, X } from 'lucide-react'
import * as prod from '@/lib/produce'
import { startStocktake, countStocktake, closeStocktake, cancelStocktake } from '@/lib/api'
import { useI18n } from '@/lib/i18n'
import { useAction } from '@/lib/useAction'
import { num } from '@/lib/format'
import { useFeedback } from '@/ui/feedback'
import { Button, Empty, Skeleton } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'

const QK_OPEN = ['kitchen', 'stocktake', 'open']
const QK_LINES = ['kitchen', 'stocktake', 'lines']

/** Adaptive +/- step: ±1 is useless for large (gram-scale) book quantities,
 *  so scale the step to the magnitude of the expected stock. Mirrors the
 *  manager stocktake's quick-step idea; exact values are still typed directly. */
function stepFor(expected: number): number {
  const e = Math.abs(Number(expected)) || 0
  if (e >= 50000) return 1000
  if (e >= 5000) return 100
  if (e >= 500) return 10
  return 1
}

export function StocktakeTab({ centralId }: { centralId: string | null }) {
  const { t } = useI18n()
  const fb = useFeedback()
  const open = useQuery({ queryKey: QK_OPEN, queryFn: prod.openStocktake })
  const st = (open.data ?? [])[0]
  const lines = useQuery({ queryKey: [...QK_LINES, st?.id], enabled: !!st, queryFn: () => prod.stocktakeLines(st!.id) })
  const { run, isBusy } = useAction([QK_OPEN, QK_LINES])
  const [draft, setDraft] = useState<Record<string, string>>({})
  const [showInactive, setShowInactive] = useState(false)

  async function begin() {
    if (!centralId) return
    await run(() => startStocktake(centralId, undefined), { id: 'start', success: t('prod.stTakeStarted') })
  }
  async function save(item: string, value: string) {
    if (!st) return
    const v = value.trim() === '' ? null : Number(value.replace(',', '.'))
    if (v != null && (!Number.isFinite(v) || v < 0)) { fb.toast(t('prod.qtyPositive'), 'bad'); return }
    await run(() => countStocktake(st.id, item, v), { id: item })
  }
  function step(item: string, expected: number, counted: number | null, delta: number) {
    const base = draft[item] != null ? Number(draft[item].replace(',', '.')) || 0 : (counted ?? expected)
    const next = Math.max(0, Math.round((base + delta) * 1000) / 1000)
    setDraft(d => ({ ...d, [item]: String(next) }))
    void save(item, String(next))
  }
  async function finish() {
    if (!st) return
    if (!await fb.confirm({ title: t('prod.stCloseTitle'), body: t('prod.stCloseBody'), confirm: t('prod.stClose') })) return
    await run(() => closeStocktake(st.id, false), { id: 'close', success: t('prod.stClosed') })
    setDraft({})
  }
  async function abort() {
    if (!st) return
    if (!await fb.confirm({ title: t('prod.stCancelTitle'), danger: true, confirm: t('prod.stCancel') })) return
    await run(() => cancelStocktake(st.id), { id: 'cancel' })
    setDraft({})
  }

  if (open.isPending) return <Skeleton rows={5} />
  if (!st) return (
    <div className="count-tab">
      <Empty icon={<ClipboardList size={30} />} title={t('prod.stNone')}>{t('prod.stNoneHint')}</Empty>
      <Button variant="primary" block loading={isBusy('start')} icon={<ClipboardList size={16} />} onClick={begin}>{t('prod.stStart')}</Button>
    </div>
  )

  const allRows = lines.data ?? []
  const countedN = allRows.filter(r => r.counted_qty != null).length
  const inactiveN = allRows.filter(r => r.is_inactive).length
  const inactiveNeg = allRows.filter(r => r.is_inactive && Number(r.expected_qty) < 0).length
  // inactive + uncounted lines hidden by default; a counted line is never hidden
  const rows = allRows.filter(r => showInactive || r.counted_qty != null || !r.is_inactive)

  return (
    <div className="count-tab">
      <div className="toggle-bar">
        <span>{t('prod.stProgress', { done: countedN, total: allRows.length })}</span>
        <div className="row gap-1">
          <Button size="sm" variant="ghost" icon={<X size={14} />} loading={isBusy('cancel')} onClick={abort}>{t('prod.stCancel')}</Button>
          <Button size="sm" variant="primary" icon={<Check size={14} />} loading={isBusy('close')} onClick={finish}>{t('prod.stClose')}</Button>
        </div>
      </div>
      {inactiveN > 0 && (
        <label className="check inactive-toggle" style={{ padding: '6px 2px' }}>
          <input type="checkbox" checked={showInactive} onChange={e => setShowInactive(e.target.checked)} />
          {t('inv.showInactive', { n: inactiveN })}
          {inactiveNeg > 0 && <span className="neg">· {t('inv.inactiveNeg', { n: inactiveNeg })}</span>}
        </label>
      )}
      {lines.isPending ? <Skeleton rows={6} /> : rows.map(r => {
        const val = draft[r.catalog_item_id] ?? (r.counted_qty != null ? String(r.counted_qty) : '')
        return (
          <div key={r.catalog_item_id} className={`inv-row${r.counted_qty != null ? ' counted' : ''}${r.is_inactive ? ' inactive' : ''}`}>
            <div>
              <div className="prod-card-name"><HuName text={r.name_en} entityType="catalog_item" />
                {r.is_inactive && <span className="inactive-badge" style={{ marginLeft: 6 }}>{t('inv.inactiveBadge', { n: r.days_inactive ?? 0 })}</span>}
              </div>
              <div className="prod-card-meta">{t('prod.book')} {num(r.expected_qty)}{r.stock_unit ? ' ' + r.stock_unit : ''}</div>
            </div>
            <div className="qty-box">
              {(() => { const d = stepFor(r.expected_qty); return (<>
                <button type="button" className="qty-btn" aria-label={`-${d}`} onClick={() => step(r.catalog_item_id, r.expected_qty, r.counted_qty, -d)}>−{d}</button>
                <input className="qty-input" inputMode="decimal" value={val}
                  onChange={e => setDraft(dd => ({ ...dd, [r.catalog_item_id]: e.target.value }))}
                  onBlur={e => save(r.catalog_item_id, e.target.value)} />
                <button type="button" className="qty-btn" aria-label={`+${d}`} onClick={() => step(r.catalog_item_id, r.expected_qty, r.counted_qty, d)}>+{d}</button>
              </>) })()}
            </div>
          </div>
        )
      })}
    </div>
  )
}
