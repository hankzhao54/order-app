import { useMemo, useState } from 'react'
import { useSearchParams } from 'react-router'
import { useQuery } from '@tanstack/react-query'
import { Calendar, Info } from 'lucide-react'
import { useI18n } from '@/lib/i18n'
import { huf, num, fmtShortDate, fmtDate } from '@/lib/format'
import { Card, Empty, PageHeader, Segmented, Select, Skeleton, Stat } from '@/ui/primitives'
import * as an from '@/lib/analytics'
import { useL } from './labels'
import { AreaChart, Columns } from './Charts'
import {
  DATE_PRESETS,
  type DatePreset,
  computeDateWindow,
  defaultSalesBucket,
  formatDateRange,
  getFoodCostDisplay,
  presetLabelKey,
} from './datePresets'

type Tab = 'overview' | 'sales' | 'purchasing' | 'inventory'

function useRange(scope: an.ScopeInfo | undefined, range: DatePreset) {
  return useMemo(() => {
    if (!scope) {
      return { from: undefined, to: undefined, days: null as number | null, prevFrom: undefined, prevTo: undefined }
    }
    return computeDateWindow(scope, range)
  }, [scope, range])
}

export default function AnalyticsPage() {
  const { lang } = useI18n()
  const L = useL(lang)
  // Tab lives in the URL (?tab=) so the four Business-decision nav links open the matching
  // dashboard and the choice survives a refresh.
  const [params, setParams] = useSearchParams()
  const raw = params.get('tab') ?? ''
  const tab: Tab = (['overview', 'sales', 'purchasing', 'inventory'].includes(raw) ? raw : 'overview') as Tab
  const setTab = (t: Tab) => setParams(prev => { prev.set('tab', t); return prev }, { replace: true })
  const scope = useQuery({ queryKey: ['an', 'scope'], queryFn: an.getScopeInfo })

  return (
    <div className="page">
      <PageHeader
        title={L('title')}
        actions={
          <Segmented value={tab} onChange={setTab} options={[
            { value: 'overview', label: L('tabOverview') }, { value: 'sales', label: L('tabSales') },
            { value: 'purchasing', label: L('tabPurchasing') }, { value: 'inventory', label: L('tabInventory') },
          ]} />
        }
      />
      {scope.isPending ? <Skeleton rows={6} /> :
        tab === 'overview' ? <Overview L={L} scope={scope.data!} /> :
        tab === 'sales' ? <Sales L={L} scope={scope.data!} /> :
        tab === 'purchasing' ? <Purchasing L={L} scope={scope.data!} /> :
        <Inventory L={L} scope={scope.data!} />}
    </div>
  )
}

type Props = { L: (k: string) => string; scope: an.ScopeInfo }

function RangeBar({ L, range, setRange, from, to, net, setNet }: {
  L: (k: string) => string; range: DatePreset; setRange: (r: DatePreset) => void
  from?: string; to?: string; net?: boolean; setNet?: (b: boolean) => void
}) {
  const rangeText = formatDateRange(from, to)
  const fullTitle = from && to ? (from === to ? from : `${from} ~ ${to}`) : undefined
  return (
    <div className="an-range-bar">
      <Segmented
        className="an-range-seg"
        size="sm"
        value={range}
        onChange={setRange}
        options={DATE_PRESETS.map(p => ({ value: p, label: L(presetLabelKey(p)) }))}
      />
      {from && to && (
        <span className="an-date-range" title={fullTitle}>
          <Calendar size={13} aria-hidden />
          <span>{rangeText}</span>
        </span>
      )}
      <span className="grow" />
      {setNet && <Segmented size="sm" value={net ? 'net' : 'gross'} onChange={v => setNet(v === 'net')}
        options={[{ value: 'net', label: L('net') }, { value: 'gross', label: L('gross') }]} />}
    </div>
  )
}

// ---- 1. Overview & store margin ------------------------------------------------------------------
function Overview({ L, scope }: Props) {
  const [range, setRange] = useState<DatePreset>('90')
  const [net, setNet] = useState(true)
  const [storeId, setStoreId] = useState<'group' | number>('group')
  const { from, to, days, prevFrom, prevTo } = useRange(scope, range)
  const q = useQuery({
    queryKey: ['an', 'ov', from, to, net, days],
    queryFn: () => an.getOverview({ from, to, net, days }),
    enabled: !!from,
  })
  const extPos = new Set(scope.warehouses.filter(w => w.is_external_pos).map(w => w.warehouse_name))

  // Single-store roles (e.g. store_manager) are pinned to their own store: no group/other-store
  // switch is offered, and the server only ever returns their one store anyway.
  const multiStore = scope.is_admin || scope.restaurants.length > 1

  if (q.isPending) return <Skeleton rows={6} />
  const o = q.data!
  const k = o.kpis
  const single = multiStore && storeId !== 'group' ? o.stores.find(s => s.restaurant_id === storeId) : null
  const fc = getFoodCostDisplay(k, { from: o.from, to: o.to })
  const deltaPct = single && single.revenue_delta_pct !== undefined ? single.revenue_delta_pct : k.revenue_delta_pct
  const effPrevFrom = o.prev_from ?? prevFrom
  const effPrevTo = o.prev_to ?? prevTo
  const prevRangeText = effPrevFrom && effPrevTo ? formatDateRange(effPrevFrom, effPrevTo) : null
  const scopeNote = single
    ? L('storeNote').replace('{s}', single.store)
    : L('consolidatedNote').replace('{n}', String(scope.restaurants.length))
  const periodLabel = L(presetLabelKey(range))
  // Bind each segment's internal spaces with a no-break space so the label only ever
  // wraps at the " · " separators — never splitting "90 天" / "90 nap" and dropping the
  // trailing unit onto a line of its own inside the narrow KPI card.
  const bind = (s: string) => s.replace(/ /g, '\u00A0')
  const revLabel = `${L('revenue')} · ${bind(single ? single.store : L('groupTotal'))} · ${bind(periodLabel)}`
  const vsPrevLabel = prevRangeText ? `${L('vsPrev')} · ${bind(prevRangeText)}` : L('vsPrev')
  const foodCostLabel = fc.isSingleDay ? `${L('foodCost')} · ${bind(L('foodCostSingleDayShort'))}` : L('foodCost')

  return (
    <>
      <RangeBar L={L} range={range} setRange={setRange} from={o.from} to={o.to} net={net} setNet={setNet} />
      {multiStore && (
        <div className="toolbar" style={{ marginBottom: 12 }}>
          <Segmented size="sm" value={storeId === 'group' ? 'group' : 'store'} onChange={v => setStoreId(v === 'group' ? 'group' : (o.stores[0]?.restaurant_id ?? 'group'))}
            options={[{ value: 'group', label: L('group') }, { value: 'store', label: L('byStore') }]} />
          {storeId !== 'group' && (
            <Select value={String(storeId)} onChange={e => setStoreId(Number(e.target.value))}>
              {o.stores.map(s => <option key={s.restaurant_id} value={s.restaurant_id}>{s.store}</option>)}
            </Select>
          )}
        </div>
      )}
      <p className={`note ${single ? 'note-accent' : 'note-info'} gap-1`} style={{ marginBottom: 12 }}>
        <span className="dot" /><b>{scopeNote}</b>
      </p>

      {/* 8 morning KPIs */}
      <div className="stats">
        <Stat value={huf(single ? single.revenue : k.revenue)} label={revLabel} />
        <Stat tone={deltaPct == null ? 'neutral' : deltaPct >= 0 ? 'ok' : 'bad'}
          value={deltaPct == null ? '—' : `${deltaPct > 0 ? '+' : ''}${deltaPct}%`} label={vsPrevLabel} />
        <Stat value={num(single ? single.receipts : k.receipts)} label={L('receipts')} />
        <Stat value={(single ? single.avg_check : k.avg_check) != null ? huf(single ? single.avg_check! : k.avg_check!) : '—'} label={L('avgCheck')} />
        <Stat value={num(single ? single.guests : k.guests)} label={L('guests')} />
        <Stat tone={(single ? single.storno : k.storno_rate) ? 'warn' : 'neutral'}
          value={single ? `${single.storno}` : k.storno_rate != null ? `${k.storno_rate}%` : '—'} label={L('stornoRate')} />
        <Stat value={huf(k.purchases)} label={L('purchases')} />
        {/* Food cost %: single-day ("Yesterday") and incomplete goods-in windows suppress the
            traffic light and use neutral styling so missing daily deliveries never mislead. */}
        <Stat tone={fc.tone}
          value={<span>{fc.showLight && <span className={`an-light ${fc.light}`} />}{k.food_cost_pct != null ? `${k.food_cost_pct}%` : '—'}</span>}
          label={foodCostLabel} />
      </div>
      {(fc.isSingleDay || fc.isDataIncomplete) && (
        <p className="note note-info gap-1" style={{ marginBottom: 8 }}>
          <span className="dot" />
          <span>
            <b>{fc.isSingleDay ? L('foodCostSingleDay') : L('foodCostIncomplete')}</b>
            {fc.isSingleDay && <>：{L('foodCostSingleDayHint')}</>}
            {fc.stores.length > 0 && (
              <>
                {fc.isSingleDay ? ' ' : '：'}
                {fc.stores.map(s =>
                  `${s.warehouse_name ?? s.warehouse_id} · ${L('lastPurchaseDoc')} ${s.last_doc ? fmtDate(s.last_doc) : '—'}`
                ).join('；')}
              </>
            )}
          </span>
        </p>
      )}
      <p className="note note-info gap-1"><Info size={16} />
        <span>{L('foodCostHint')}<br /><span className="muted small">{L('foodCostExplain1')} {L('foodCostExplain2')}</span></span>
      </p>

      {/* per-store margin table */}
      <Card className="table-wrap">
        <table className="table">
          <thead><tr><th>{L('store')}</th><th className="num">{L('revenue')}</th><th className="num">{L('receipts')}</th><th className="num">{L('avgCheck')}</th><th className="num">{L('guests')}</th><th className="num">{L('stornoRate')}</th></tr></thead>
          <tbody>
            {o.stores.map(s => (
              <tr key={s.restaurant_id}>
                <td>{s.store} {extPos.has(s.store) && <span className="an-badge-ext">{L('externalPos')}</span>}</td>
                <td className="num"><b>{huf(s.revenue)}</b></td>
                <td className="num">{num(s.receipts)}</td>
                <td className="num">{s.avg_check != null ? huf(s.avg_check) : '—'}</td>
                <td className="num">{num(s.guests)}</td>
                <td className="num">{s.storno}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </Card>
    </>
  )
}

// ---- 2. Sales ------------------------------------------------------------------------------------
function Sales({ L, scope }: Props) {
  const [range, setRange] = useState<DatePreset>('12m')
  const [net, setNet] = useState(true)
  const [bucket, setBucket] = useState<'day' | 'week' | 'month'>('month')
  const onRangeChange = (next: DatePreset) => {
    setRange(next)
    setBucket(defaultSalesBucket(next))
  }
  const { from, to, days } = useRange(scope, range)
  const trend = useQuery({ queryKey: ['an', 'trend', from, to, bucket, net, days], queryFn: () => an.getSalesTrend({ from, to, bucket, net, days }), enabled: !!from })
  const top = useQuery({ queryKey: ['an', 'top', from, to, days], queryFn: () => an.getTopItems({ from, to, limit: 15, days }), enabled: !!from })
  const hourly = useQuery({ queryKey: ['an', 'hourly', from, to, days], queryFn: () => an.getHourly({ from, to, days }), enabled: !!from })

  const series = trend.data?.series ?? []
  const points = series.map(p => ({ label: fmtShortDate(p.bucket), value: p.revenue }))
  const topItems = top.data?.items ?? []
  const maxTop = Math.max(1, ...topItems.map(i => i.gross))
  const hours = hourly.data?.hours ?? []

  return (
    <>
      <RangeBar L={L} range={range} setRange={onRangeChange} from={trend.data?.from ?? from} to={trend.data?.to ?? to} net={net} setNet={setNet} />
      <Card>
        <div className="row between"><b>{L('salesTrend')}</b>
          <Segmented size="sm" value={bucket} onChange={setBucket} options={[
            { value: 'day', label: L('byDay') }, { value: 'week', label: L('byWeek') }, { value: 'month', label: L('byMonth') }]} />
        </div>
        <div className="an-chart">{trend.isPending ? <Skeleton rows={4} /> : points.length ? <AreaChart points={points} fmt={huf} /> : <Empty title={L('empty')} />}</div>
      </Card>

      <div className="an-grid cols2" style={{ marginTop: 14 }}>
        <Card>
          <b>{L('topItems')}</b>
          {top.isPending ? <Skeleton rows={6} /> : !topItems.length ? <Empty title={L('empty')} /> : (
            <table className="table" style={{ marginTop: 8 }}>
              <thead><tr><th>{L('topItems')}</th><th className="num">{L('qty')}</th><th className="num">{L('revenue')}</th><th className="w-bar" /></tr></thead>
              <tbody>
                {topItems.map(i => (
                  <tr key={i.item}><td>{i.item}</td><td className="num">{num(i.qty)}</td><td className="num"><b>{huf(i.gross)}</b></td>
                    <td><div className="bar"><div style={{ width: `${(i.gross / maxTop) * 100}%` }} /></div></td></tr>
                ))}
              </tbody>
            </table>
          )}
        </Card>
        <Card>
          <b>{L('hourly')}</b>
          <div className="an-chart" style={{ marginTop: 8 }}>
            {hourly.isPending ? <Skeleton rows={4} /> : hours.length
              ? <Columns points={hours.map(h => ({ label: String(h.hour), value: h.receipts }))} fmt={num} />
              : <Empty title={L('empty')} />}
          </div>
        </Card>
      </div>
    </>
  )
}

// ---- 3. Purchasing & cost ------------------------------------------------------------------------
function Purchasing({ L, scope }: Props) {
  const [range, setRange] = useState<DatePreset>('12m')
  const { from, to, days } = useRange(scope, range)
  const q = useQuery({ queryKey: ['an', 'purch', from, to, days], queryFn: () => an.getPurchasing({ from, to, days }), enabled: !!from })
  if (q.isPending) return <Skeleton rows={6} />
  const p = q.data!
  const trend = p.trend.map(t => ({ label: fmtShortDate(t.business_month), value: t.net }))
  const maxSup = Math.max(1, ...p.suppliers.map(s => s.net))

  return (
    <>
      <RangeBar L={L} range={range} setRange={setRange} from={p.from} to={p.to} />
      <Card>
        <b>{L('purchTrend')}</b>
        <div className="an-chart">{trend.length ? <AreaChart points={trend} fmt={huf} /> : <Empty title={L('empty')} />}</div>
        <p className="note note-info gap-1" style={{ marginTop: 8 }}><Info size={16} /><span className="small">{L('purchTrendNote')}</span></p>
      </Card>

      <div className="an-grid cols2" style={{ marginTop: 14 }}>
        <Card>
          <b>{L('suppliers')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('suppliers')}</th><th className="num">{L('purchases')}</th><th className="w-bar" /></tr></thead>
            <tbody>{p.suppliers.map(s => (
              <tr key={s.supplier_name}><td>{s.supplier_name}</td><td className="num"><b>{huf(s.net)}</b></td>
                <td><div className="bar"><div style={{ width: `${(s.net / maxSup) * 100}%` }} /></div></td></tr>
            ))}</tbody>
          </table>
        </Card>
        <Card>
          <b>{L('priceAlerts')}</b>
          {!p.alerts.length ? <Empty title={L('noAlerts')} /> : (
            <table className="table" style={{ marginTop: 8 }}>
              <thead><tr><th>{L('ingredient')}</th><th className="num">{L('lastPrice')}</th><th className="num">{L('chg')}</th><th className="num">{L('vs90')}</th></tr></thead>
              <tbody>{p.alerts.map((a, i) => (
                <tr key={a.ingredient_name + i}>
                  <td><span className={`sev-${a.severity}`}>●</span> {a.ingredient_name} <span className="muted small">{a.unit_name}</span></td>
                  <td className="num">{huf(a.last_price)}</td>
                  <td className={`num ${(a.pct_change ?? 0) >= 20 ? 'text-bad' : (a.pct_change ?? 0) >= 10 ? 'text-warn' : 'muted'}`}>{a.pct_change != null ? `${a.pct_change}%` : '—'}</td>
                  <td className={`num ${(a.pct_vs_avg90 ?? 0) >= 20 ? 'text-bad' : 'muted'}`}>{a.pct_vs_avg90 != null ? `${a.pct_vs_avg90}%` : '—'}</td>
                </tr>
              ))}</tbody>
            </table>
          )}
        </Card>
      </div>
    </>
  )
}

// ---- 4. Inventory reconciliation & data health --------------------------------------------------
function Inventory({ L, scope }: Props) {
  const [all, setAll] = useState(false)
  const [sev, setSev] = useState<string>('')
  const inv = useQuery({ queryKey: ['an', 'inv', all], queryFn: () => an.getInventory({ all }) })
  const dq = useQuery({ queryKey: ['an', 'dq', sev], queryFn: () => an.getDqList({ severity: sev || null }) })
  const audit = useQuery({ queryKey: ['an', 'audit'], queryFn: () => an.getAudit({}) })

  if (inv.isPending) return <Skeleton rows={6} />
  const i = inv.data!
  const maxWh = Math.max(1, ...i.by_warehouse.map(w => w.value))
  const maxGrp = Math.max(1, ...i.by_group.map(g => g.value))
  const counts = dq.data?.counts ?? {}
  const rows = dq.data?.rows ?? []

  return (
    <>
      <div className="toolbar wrap" style={{ marginBottom: 12 }}>
        <Stat value={huf(i.total_value)} label={`${L('stockValue')} · ${L('asOf')} ${fmtShortDate(i.snapshot_date)}`} />
        <span className="grow" />
        {scope.is_admin && <Segmented size="sm" value={all ? 'all' : 'core'} onChange={v => setAll(v === 'all')}
          options={[{ value: 'core', label: L('core5') }, { value: 'all', label: L('all11') }]} />}
      </div>

      <div className="an-grid cols2">
        <Card>
          <b>{L('byWarehouse')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('byWarehouse')}</th><th className="num">{L('stockValue')}</th><th className="num">{L('negative')}</th><th className="w-bar" /></tr></thead>
            <tbody>{i.by_warehouse.map(w => (
              <tr key={w.warehouse_id}><td>{w.warehouse_name ?? w.warehouse_id}</td><td className="num"><b>{huf(w.value)}</b></td>
                <td className={`num ${w.negative_lines ? 'text-warn' : 'muted'}`}>{w.negative_lines || '—'}</td>
                <td><div className="bar"><div style={{ width: `${(w.value / maxWh) * 100}%` }} /></div></td></tr>
            ))}</tbody>
          </table>
        </Card>
        <Card>
          <b>{L('byGroup')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('byGroup')}</th><th className="num">{L('stockValue')}</th><th className="w-bar" /></tr></thead>
            <tbody>{i.by_group.map(g => (
              <tr key={g.group_name}><td>{g.group_name}</td><td className="num"><b>{huf(g.value)}</b></td>
                <td><div className="bar"><div style={{ width: `${(g.value / maxGrp) * 100}%` }} /></div></td></tr>
            ))}</tbody>
          </table>
        </Card>
      </div>

      <Card style={{ marginTop: 14 }}>
        <b>{L('movements')}</b>
        <table className="table" style={{ marginTop: 8 }}>
          <thead><tr><th>{L('kind')}</th><th className="num">{L('value')}</th><th className="num">docs</th></tr></thead>
          <tbody>{i.movements.map(m => (
            <tr key={m.type}><td>{m.type}</td><td className="num">{huf(m.value_net)}</td><td className="num">{num(m.docs)}</td></tr>
          ))}</tbody>
        </table>
      </Card>

      {/* problem items P0/P1/P2 */}
      <Card style={{ marginTop: 14 }}>
        <div className="row between">
          <b>{L('problems')}</b>
          <Segmented size="sm" value={sev} onChange={setSev} options={[
            { value: '', label: `${L('all')} (${(counts.P0 ?? 0) + (counts.P1 ?? 0) + (counts.P2 ?? 0)})` },
            { value: 'P0', label: `P0 (${counts.P0 ?? 0})` }, { value: 'P1', label: `P1 (${counts.P1 ?? 0})` }, { value: 'P2', label: `P2 (${counts.P2 ?? 0})` },
          ]} />
        </div>
        {dq.isPending ? <Skeleton rows={5} /> : !rows.length ? <Empty title={L('noProblems')} /> : (
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('severity')}</th><th>{L('kind')}</th><th>{L('subject')}</th><th className="num">{L('value')}</th></tr></thead>
            <tbody>{rows.slice(0, 200).map((r, idx) => (
              <tr key={idx}>
                <td><span className={`sev-${r.severity}`}>{r.severity}</span></td>
                <td>{L(r.kind)}</td>
                <td>{r.label}</td>
                <td className="num">{r.value != null ? (r.kind === 'negative_stock' ? num(r.value) : huf(r.value)) : '—'}</td>
              </tr>
            ))}</tbody>
          </table>
        )}
      </Card>

      {/* daily audit R1-R4 */}
      <Card style={{ marginTop: 14 }}>
        <b>{L('audit')}</b>
        {audit.isPending ? <Skeleton rows={4} /> : (
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('rule')}</th><th>{L('subject')}</th><th>{L('detail')}</th><th>{L('severity')}</th></tr></thead>
            <tbody>{(audit.data?.checks ?? []).filter(c => c.severity !== 'ok').slice(0, 100).map((c, idx) => (
              <tr key={idx}><td><b>{c.rule}</b> <span className="muted small">{c.title}</span></td><td>{c.subject}</td><td className="muted small">{c.detail}</td>
                <td><span className={c.severity.startsWith('P') ? `sev-${c.severity}` : 'muted'}>{c.severity}</span></td></tr>
            ))}</tbody>
          </table>
        )}
      </Card>
    </>
  )
}
