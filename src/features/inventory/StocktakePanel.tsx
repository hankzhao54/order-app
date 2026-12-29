import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { Check, ChevronDown, ChevronRight, ClipboardCheck, ClipboardList, History, Search, X } from 'lucide-react'
import * as api from '@/lib/api'
import { useI18n, itemName } from '@/lib/i18n'
import { useCatalog, useCategories, useItemUnits } from '@/lib/refdata'
import { useLiveQueries } from '@/lib/query'
import { QK, useAction } from '@/lib/useAction'
import { fmtDateTime, huf, num } from '@/lib/format'
import { matchesWithZh, useTranslations } from '@/lib/translations'
import { describeQty, parseQty, round, stocktakeSummary, unitsFor, type PackUnit } from '@/lib/purchasing'
import { useStockActivity } from '@/lib/activity'
import { downloadCSV } from '@/lib/csv'
import { useFeedback } from '@/ui/feedback'
import { Badge, Button, Card, Empty, Input, Segmented, Select, Skeleton, Stat } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import { Sheet } from '@/ui/Sheet'
import type { CatalogItem } from '@/lib/types'

/** Start bar + history shown above the normal stock list when no count is running. */
export function StocktakeStart({ locId, locName, storage }: { locId: string; locName: string; storage: Map<string, string | null> }) {
  const { t } = useI18n()
  const fb = useFeedback()
  const { run, isBusy } = useAction([QK.stocktake])
  const past = useQuery({ queryKey: [...QK.stocktake, 'past', locId], enabled: !!locId, queryFn: () => api.listStocktakes(locId, 12) })
  const [show, setShow] = useState<api.Stocktake | null>(null)
  const [showPast, setShowPast] = useState(false)
  const last = (past.data ?? []).find(s => s.status === 'closed')

  async function start() {
    if (!await fb.confirm({ title: t('st.startTitle', { loc: locName }), body: t('st.startBody'), confirm: t('st.start') })) return
    await run(() => api.startStocktake(locId), { id: 'start' })
  }

  return (
    <Card className="mb-3 st-start">
      <div className="row gap-2 wrap">
        <ClipboardList size={20} />
        <div className="grow">
          <b>{t('st.title')}</b>
          <div className="muted small">{last ? t('st.last', { at: fmtDateTime(last.closed_at), v: huf(last.value_counted ?? 0) }) : t('st.never')}</div>
        </div>
        {(past.data ?? []).length > 0 && <Button size="sm" variant="ghost" icon={<History size={16} />} onClick={() => setShowPast(s => !s)}>{t('st.history')}</Button>}
        <Button variant="primary" icon={<ClipboardCheck size={16} />} loading={isBusy('start')} onClick={start}>{t('st.start')}</Button>
      </div>
      {showPast && (
        <div className="mt-2">
          {(past.data ?? []).map(s => (
            <button key={s.id} type="button" className="task-row as-button" onClick={() => setShow(s)}>
              <div className="grow">
                <div>#{s.no} · {fmtDateTime(s.closed_at || s.started_at)} {s.status === 'cancelled' && <Badge>{t('st.cancelled')}</Badge>}</div>
                <div className="muted small">{s.closed_by_name || s.started_by_name || ''}{s.note ? ` · ${s.note}` : ''}</div>
              </div>
              {s.status === 'closed' && (
                <div className="num"><b>{huf(s.value_counted ?? 0)}</b>
                  <div className={`small ${(s.value_counted ?? 0) - (s.value_expected ?? 0) < 0 ? 'text-bad' : 'muted'}`}>{signedHuf((s.value_counted ?? 0) - (s.value_expected ?? 0))}</div>
                </div>
              )}
            </button>
          ))}
        </div>
      )}
      {show && <StocktakeDetail st={show} locName={locName} storage={storage} onClose={() => setShow(null)} />}
    </Card>
  )
}

const signedHuf = (v: number) => `${v > 0 ? '+' : ''}${huf(v)}`

/** The running count: every item on the site's list, tap to enter what is on the shelf. */
export function StocktakeSession({ st, locName, storage }: { st: api.Stocktake; locName: string; storage: Map<string, string | null> }) {
  const { t, lang } = useI18n()
  const trans = useTranslations()
  const fb = useFeedback()
  const catalog = useCatalog()
  const cats = useCategories()
  const units = useItemUnits()
  const key = [...QK.stocktake, 'lines', st.id]
  const lines = useQuery({ queryKey: key, queryFn: () => api.listStocktakeLines(st.id) })
  const [editing, setEditing] = useState<string | null>(null)
  useLiveQueries(['stocktake_lines', 'stocktakes'], [key, QK.stocktake], !!editing)
  const { run, isBusy } = useAction([QK.stocktake, QK.stock])
  const [q, setQ] = useState('')
  const [onlyOpen, setOnlyOpen] = useState(true)
  const [groupBy, setGroupBy] = useState<'storage' | 'category'>('storage')
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const [adding, setAdding] = useState(false)
  const [showInactive, setShowInactive] = useState(false)
  const act = useStockActivity(st.location_id)

  const byId = useMemo(() => new Map((catalog.data ?? []).map(c => [c.id, c])), [catalog.data])
  const catName = useMemo(() => new Map((cats.data ?? []).map(c => [c.id, lang === 'hu' && c.name_hu ? c.name_hu : c.name_en])), [cats.data, lang])
  const packsBy = usePacks(units.data)
  const all = lines.data ?? []
  const sum = stocktakeSummary(all, id => byId.get(id)?.last_price ?? null)

  // inactive uncounted lines are hidden by default; a line that already has a count is NEVER hidden
  const inactOf = (id: string) => act.map.get(id)?.is_inactive ?? false
  const inactiveN = all.filter(l => inactOf(l.catalog_item_id)).length
  const inactiveNeg = all.filter(l => inactOf(l.catalog_item_id) && l.expected_qty < 0).length
  const rows = all.flatMap(l => {
    const item = byId.get(l.catalog_item_id)
    return item ? [{ l, item }] : []
  }).filter(r => matchesWithZh([r.item.name_en, r.item.name_hu], q, trans.index, 'catalog_item') && (!onlyOpen || r.l.counted_qty == null || !!q)
      && (showInactive || !!q || r.l.counted_qty != null || !inactOf(r.l.catalog_item_id)))
    .sort((a, b) => itemName(lang, a.item).localeCompare(itemName(lang, b.item)))
  const groups = useMemo(() => {
    const m = new Map<string, typeof rows>()
    for (const r of rows) {
      const k = (groupBy === 'storage' ? storage.get(r.item.id) || r.item.storage_location : (r.item.category_id && catName.get(r.item.category_id))) || t('inv.unassigned')
      if (!m.has(k)) m.set(k, [])
      m.get(k)!.push(r)
    }
    return [...m.entries()].sort((a, b) => a[0].localeCompare(b[0]))
  }, [rows, groupBy, storage, catName, t])

  const inList = new Set(all.map(l => l.catalog_item_id))
  const addable = adding && q.trim().length >= 2 ? (catalog.data ?? []).filter(c => !inList.has(c.id) && matchesWithZh([c.name_en, c.name_hu], q, trans.index, 'catalog_item')).slice(0, 30) : []
  const current = editing ? all.find(l => l.catalog_item_id === editing) : null

  async function finish() {
    const keep = t('st.keepUncounted'), zero = t('st.zeroUncounted')
    let zeroOpen = false
    // server-decided counts so the dialog is accurate (inactive uncounted lines are protected from 0)
    const pv = await api.stocktakeUncountedPreview(st.id).catch(() => null)
    const open = pv ? pv.uncounted : sum.open
    if (open > 0) {
      const protect = pv && pv.inactive_protected > 0 ? ' ' + t('st.zeroProtect', { z: pv.would_zero, p: pv.inactive_protected }) : ''
      const pick = await fb.prompt({ title: t('st.finishTitle', { n: open }), body: t('st.finishOpenBody') + protect, choices: [keep, zero], confirm: t('st.finish') })
      if (pick == null) return
      zeroOpen = pick === zero
    } else if (!await fb.confirm({ title: t('st.finishAllTitle'), body: t('st.finishBody', { v: huf(sum.countedValue) }) })) return
    await run(() => api.closeStocktake(st.id, zeroOpen), { id: 'close', success: t('st.closed', { v: huf(sum.countedValue) }) })
  }
  async function cancel() {
    if (!await fb.confirm({ title: t('st.cancelTitle'), body: t('st.cancelBody'), danger: true, confirm: t('st.cancelCount') })) return
    await run(() => api.cancelStocktake(st.id), { id: 'cancel' })
  }

  return (
    <>
      <Card className="mb-3 st-bar">
        <div className="row gap-2 wrap">
          <div className="grow">
            <b>{t('st.running', { no: st.no, loc: locName })}</b>
            <div className="muted small">{t('st.startedBy', { who: st.started_by_name || '', at: fmtDateTime(st.started_at) })}{st.note ? ` · ${st.note}` : ''}</div>
          </div>
          <Button size="sm" variant="ghost" icon={<X size={16} />} loading={isBusy('cancel')} onClick={cancel}>{t('st.cancelCount')}</Button>
          <Button variant="primary" icon={<Check size={16} />} loading={isBusy('close')} onClick={finish}>{t('st.finish')}</Button>
        </div>
        <div className="stats mt-2">
          <Stat value={`${sum.counted}/${sum.total}`} label={t('st.countedLabel')} tone={sum.open ? 'neutral' : 'ok'} />
          <Stat value={huf(sum.countedValue)} label={t('st.valueLabel')} />
          <Stat value={signedHuf(sum.diffValue)} label={t('st.diffLabel')} tone={sum.diffValue < 0 ? 'bad' : 'neutral'} />
        </div>
        <div className="progress mt-2"><span style={{ width: `${sum.total ? (sum.counted / sum.total) * 100 : 0}%` }} /></div>
      </Card>

      <div className="toolbar wrap">
        <div className="search grow">
          <Search size={18} aria-hidden />
          <Input type="search" placeholder={adding ? t('st.searchAdd') : t('inv.search')} value={q} onChange={e => setQ(e.target.value)} />
        </div>
        <Segmented size="sm" value={groupBy} onChange={setGroupBy} options={[{ value: 'storage', label: t('inv.byStorage') }, { value: 'category', label: t('inv.byCategory') }]} />
        <label className="check"><input type="checkbox" checked={onlyOpen} onChange={e => setOnlyOpen(e.target.checked)} /> {t('inv.onlyUncounted')}</label>
        {inactiveN > 0 && (
          <label className="check inactive-toggle">
            <input type="checkbox" checked={showInactive} onChange={e => setShowInactive(e.target.checked)} />
            {t('inv.showInactive', { n: inactiveN })}
            {inactiveNeg > 0 && <span className="neg">· {t('inv.inactiveNeg', { n: inactiveNeg })}</span>}
          </label>
        )}
        <Button size="sm" variant={adding ? 'primary' : 'secondary'} onClick={() => setAdding(a => !a)}>{adding ? t('common.done') : t('inv.addItems')}</Button>
      </div>
      {addable.length > 0 && (
        <div className="chips mb-2">
          {addable.map(c => <button key={c.id} type="button" className="tally-chip add-chip" onClick={() => { setEditing(c.id); setQ('') }}>+ <HuName text={itemName(lang, c)} sourceHu={c.name_hu} entityType="catalog_item" editable={false} /></button>)}
        </div>
      )}

      {lines.isPending || catalog.isPending ? <Skeleton rows={8} /> : !rows.length ? (
        <Empty title={sum.open ? t('st.noMatch') : t('st.allCounted')}>{sum.open ? null : t('st.allCountedHint')}</Empty>
      ) : (
        <div className="stack">
          {groups.map(([g, list]) => (
            <Card key={g} className="inv-group">
              <button type="button" className="group-head" onClick={() => setCollapsed(c => ({ ...c, [g]: !c[g] }))}>
                {collapsed[g] ? <ChevronRight size={18} /> : <ChevronDown size={18} />}
                <b>{g}</b>
                <span className="muted small">{list.filter(r => r.l.counted_qty != null).length}/{list.length}</span>
              </button>
              {!collapsed[g] && list.map(({ l, item }) => {
                const packs = packsBy.get(item.id) ?? []
                const done = l.counted_qty != null
                const diff = done ? round(l.counted_qty! - l.expected_qty) : 0
                const a = act.map.get(l.catalog_item_id)
                return (
                  <button type="button" key={item.id} className={`inv-row${done ? ' counted' : ''}${a?.is_inactive ? ' inactive' : ''}`} onClick={() => setEditing(item.id)}>
                    <span className="inv-check">{done && <Check size={16} />}</span>
                    <span className="grow">
                      <span className="inv-name"><HuName text={itemName(lang, item)} sourceHu={item.name_hu} entityType="catalog_item" /></span>
                      <span className="muted small">{t('st.expected', { q: describeQty(l.expected_qty, item.stock_unit, packs, num) })}</span>
                      {a?.is_inactive && <span className="inactive-badge" style={{ marginLeft: 6 }}>{t('inv.inactiveBadge', { n: a.days_inactive ?? 0 })}</span>}
                    </span>
                    <span className="inv-qty">{done ? describeQty(l.counted_qty!, item.stock_unit, packs, num) : '—'}</span>
                    {done && diff !== 0 && <Badge tone={diff < 0 ? 'bad' : 'warn'}>{diff > 0 ? '+' : ''}{num(diff)}</Badge>}
                  </button>
                )
              })}
            </Card>
          ))}
        </div>
      )}

      {editing && (
        <CountLineSheet
          stId={st.id}
          item={byId.get(editing)!}
          line={current ?? null}
          packs={packsBy.get(editing) ?? []}
          onClose={() => setEditing(null)}
          onSaved={() => { setEditing(null); setQ('') }}
          run={run}
          busy={isBusy}
        />
      )}
    </>
  )
}

function usePacks(units: api.ItemUnit[] | undefined) {
  return useMemo(() => {
    const m = new Map<string, PackUnit[]>()
    for (const u of [...(units ?? [])].sort((a, b) => a.sort - b.sort)) {
      if (u.factor === 1) continue
      if (!m.has(u.catalog_item_id)) m.set(u.catalog_item_id, [])
      m.get(u.catalog_item_id)!.push({ name: u.name, factor: u.factor })
    }
    return m
  }, [units])
}

/** Count one item: several rows (e.g. "3 bags" + "250 g open") add up to the counted quantity. */
function CountLineSheet({ stId, item, line, packs, onClose, onSaved, run, busy }: {
  stId: string; item: CatalogItem; line: api.StocktakeLine | null; packs: PackUnit[]
  onClose: () => void; onSaved: () => void
  run: ReturnType<typeof useAction>['run']; busy: (id: string) => boolean
}) {
  const { t, lang } = useI18n()
  const opts = unitsFor(item.stock_unit || item.order_unit, packs)
  const firstPack = packs[0]?.name ?? opts[0]?.name ?? ''
  const [parts, setParts] = useState<{ qty: string; unit: string }[]>(() =>
    line?.counted_qty != null ? [{ qty: String(line.counted_qty), unit: opts[0]?.name ?? '' }] : [{ qty: '', unit: firstPack }])
  const factor = (u: string) => opts.find(o => o.name === u)?.factor ?? 1
  const total = round(parts.reduce((a, p) => a + (parseQty(p.qty) ?? 0) * factor(p.unit), 0))
  const valid = parts.some(p => parseQty(p.qty) != null) && parts.every(p => p.qty.trim() === '' || (parseQty(p.qty) ?? -1) >= 0)
  const unit = item.stock_unit || ''
  const expected = line?.expected_qty ?? 0

  async function save(qty: number | null) {
    const r = await run(() => api.countStocktake(stId, item.id, qty), { id: 'count' })
    if (r !== undefined) onSaved()
  }

  return (
    <Sheet open onClose={onClose}
      title={<div><div><HuName text={itemName(lang, item)} sourceHu={item.name_hu} entityType="catalog_item" /></div><div className="muted small">{t('st.expected', { q: `${num(expected)} ${unit}` })}{line?.counted_by_name ? ` · ${t('st.countedBy', { who: line.counted_by_name })}` : ''}</div></div>}
      footer={<>
        {line?.counted_qty != null && <Button variant="ghost" onClick={() => save(null)}>{t('st.clear')}</Button>}
        <span className="grow" />
        <Button variant="primary" size="lg" disabled={!valid} loading={busy('count')} onClick={() => save(total)}>{t('st.save', { q: `${num(total)} ${unit}` })}</Button>
      </>}>
      {parts.map((p, i) => (
        <div key={i} className="row gap-1 mb-1">
          <Input className="w-qty" inputMode="decimal" autoFocus={i === parts.length - 1} placeholder={t('common.qty')} value={p.qty}
            onChange={e => setParts(ps => ps.map((x, j) => (j === i ? { ...x, qty: e.target.value } : x)))} />
          <Select value={p.unit} onChange={e => setParts(ps => ps.map((x, j) => (j === i ? { ...x, unit: e.target.value } : x)))}>
            {opts.map(o => <option key={o.name} value={o.name}>{o.name}{o.factor !== 1 ? ` (${num(o.factor)} ${unit})` : ''}</option>)}
          </Select>
          {parts.length > 1 && <button type="button" className="icon-btn" aria-label={t('common.remove')} onClick={() => setParts(ps => ps.filter((_, j) => j !== i))}><X size={16} /></button>}
        </div>
      ))}
      <button type="button" className="link-btn" onClick={() => setParts(ps => [...ps, { qty: '', unit: opts[0]?.name ?? '' }])}>+ {t('st.addPart')}</button>
      <p className="muted small mt-2">{t('st.partsHint')}</p>
      {valid && total !== expected && <p className="small">{t('inv.diff', { d: `${total > expected ? '+' : ''}${num(round(total - expected))} ${unit}` })}</p>}
    </Sheet>
  )
}

/** A finished count: value, biggest differences, CSV. */
function StocktakeDetail({ st, locName, storage, onClose }: { st: api.Stocktake; locName: string; storage: Map<string, string | null>; onClose: () => void }) {
  const { t, lang } = useI18n()
  const catalog = useCatalog()
  const lines = useQuery({ queryKey: [...QK.stocktake, 'lines', st.id], queryFn: () => api.listStocktakeLines(st.id) })
  const byId = useMemo(() => new Map((catalog.data ?? []).map(c => [c.id, c])), [catalog.data])
  const [view, setView] = useState<'diff' | 'all'>('diff')
  const sum = stocktakeSummary(lines.data ?? [], () => null)
  const rows = (lines.data ?? []).map(l => ({ l, item: byId.get(l.catalog_item_id) }))
    .filter(r => view === 'all' || (r.l.counted_qty ?? r.l.expected_qty) !== r.l.expected_qty)
    .sort((a, b) => Math.abs(((b.l.counted_qty ?? 0) - b.l.expected_qty) * (b.l.unit_price ?? 0)) - Math.abs(((a.l.counted_qty ?? 0) - a.l.expected_qty) * (a.l.unit_price ?? 0)))

  function csv() {
    downloadCSV(`stocktake-${st.no}`, [
      { label: 'Item', value: r => itemName(lang, r.item) }, { label: 'Storage', value: r => (r.item && storage.get(r.item.id)) || '' },
      { label: 'Unit', value: r => r.item?.stock_unit || '' }, { label: 'Expected', value: r => r.l.expected_qty },
      { label: 'Counted', value: r => r.l.counted_qty ?? '' }, { label: 'Unit price (net)', value: r => r.l.unit_price ?? '' },
      { label: 'Value', value: r => round((r.l.counted_qty ?? r.l.expected_qty) * (r.l.unit_price ?? 0), 0) },
    ], (lines.data ?? []).map(l => ({ l, item: byId.get(l.catalog_item_id) })))
  }

  return (
    <Sheet open onClose={onClose} size="lg"
      title={<div><div>{t('st.detailTitle', { no: st.no, loc: locName })}</div><div className="muted small">{fmtDateTime(st.closed_at)} · {st.closed_by_name || ''}</div></div>}
      footer={<><Button variant="ghost" onClick={csv}>{t('common.exportCsv')}</Button><span className="grow" /></>}>
      <div className="stats">
        <Stat value={huf(st.value_counted ?? sum.countedValue)} label={t('st.valueLabel')} />
        <Stat value={signedHuf((st.value_counted ?? 0) - (st.value_expected ?? 0))} label={t('st.diffLabel')} tone={(st.value_counted ?? 0) < (st.value_expected ?? 0) ? 'bad' : 'neutral'} />
        <Stat value={sum.total} label={t('st.itemsLabel')} />
      </div>
      <Segmented size="sm" value={view} onChange={setView} options={[{ value: 'diff', label: t('st.onlyDiffs') }, { value: 'all', label: t('st.allItems') }]} />
      {lines.isPending ? <Skeleton rows={6} /> : (
        <div className="table-wrap mt-2">
          <table className="table">
            <thead><tr><th>{t('common.item')}</th><th className="num">{t('st.expectedCol')}</th><th className="num">{t('st.countedCol')}</th><th className="num">{t('st.diffCol')}</th></tr></thead>
            <tbody>
              {rows.map(({ l, item }) => {
                const d = (l.counted_qty ?? l.expected_qty) - l.expected_qty
                return (
                  <tr key={l.catalog_item_id}>
                    <td><HuName text={itemName(lang, item)} sourceHu={item?.name_hu} entityType="catalog_item" /> <span className="muted small">{item?.stock_unit}</span></td>
                    <td className="num">{num(l.expected_qty)}</td>
                    <td className="num">{l.counted_qty == null ? '—' : num(l.counted_qty)}</td>
                    <td className={`num${d < 0 ? ' text-bad' : ''}`}>{d ? `${d > 0 ? '+' : ''}${num(round(d))}` : ''}{l.unit_price && d ? <div className="muted small">{signedHuf(d * l.unit_price)}</div> : null}</td>
                  </tr>
                )
              })}
            </tbody>
          </table>
        </div>
      )}
    </Sheet>
  )
}
