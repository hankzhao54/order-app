import { useMemo, useState } from 'react'
import { useSearchParams } from 'react-router'
import { useQuery } from '@tanstack/react-query'
import { Calendar, Info } from 'lucide-react'
import { useI18n, type Lang } from '@/lib/i18n'
import { huf, hufUnit, num, qtyUnit, fmtShortDate, fmtDate, formatNumber, formatSupplierName } from '@/lib/format'
import { Button, Card, Empty, PageHeader, Segmented, Select, Skeleton, Stat } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import * as an from '@/lib/analytics'
import { useL, movementLabel } from './labels'
import { issueText, severityText } from './dqText'
import { formatAuditDetail } from './auditText'
import { AreaChart, Columns } from './Charts'
import { ValuationGuardrailsPanel } from './ValuationGuardrailsPanel'
import { PriceSurgeSection } from './PriceSurgeSection'
import { StaffRiskSalesSection } from './StaffRiskSalesSection'
import { WeekdayHourHeatmapSection } from './WeekdayHourHeatmapSection'
import { DailySalesTableSection } from './DailySalesTableSection'
import { MenuMatrixAttachSection } from './MenuMatrixAttachSection'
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
const PAGE = 50   // problem-items shown per page (keeps long lists cheap on mobile)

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
          <Segmented className="an-tabs-seg" value={tab} onChange={setTab} options={[
            { value: 'overview', label: L('tabOverview') }, { value: 'sales', label: L('tabSales') },
            { value: 'purchasing', label: L('tabPurchasing') }, { value: 'inventory', label: L('tabInventory') },
          ]} />
        }
      />
      {scope.isPending ? <Skeleton rows={6} /> :
        tab === 'overview' ? <Overview L={L} scope={scope.data!} /> :
        tab === 'sales' ? <Sales L={L} scope={scope.data!} /> :
        tab === 'purchasing' ? <Purchasing L={L} lang={lang} scope={scope.data!} /> :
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
  const { lang } = useI18n()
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
  const ownStoreName = !multiStore
    ? (o.stores[0]?.store ?? scope.restaurants[0]?.restaurant_name ?? scope.warehouses[0]?.warehouse_name ?? null)
    : null
  const activeStoreName = single ? single.store : ownStoreName
  const useSingleFc = Boolean(single && single.food_cost_light !== undefined)
  const effPurchases = useSingleFc && single!.purchases !== undefined ? single!.purchases : k.purchases
  const effFcKpis = useSingleFc
    ? {
        food_cost_pct: single!.food_cost_pct ?? null,
        food_cost_light: single!.food_cost_light!,
        food_cost_complete: single!.food_cost_complete,
        food_cost_single_day: single!.food_cost_single_day,
        food_cost_na_reason: single!.food_cost_na_reason,
        food_cost_dq: single!.food_cost_dq,
      }
    : k
  const fc = getFoodCostDisplay(effFcKpis, { from: o.from, to: o.to })
  const deltaPct = single && single.revenue_delta_pct !== undefined ? single.revenue_delta_pct : k.revenue_delta_pct
  const effPrevFrom = o.prev_from ?? prevFrom
  const effPrevTo = o.prev_to ?? prevTo
  const prevRangeText = effPrevFrom && effPrevTo ? formatDateRange(effPrevFrom, effPrevTo) : null
  const scopeNote = activeStoreName
    ? L('storeNote').replace('{s}', activeStoreName)
    : L('consolidatedNote').replace('{n}', String(scope.restaurants.length))
  const periodLabel = L(presetLabelKey(range))
  // Bind each segment's internal spaces with a no-break space so the label only ever
  // wraps at the " · " separators — never splitting "90 天" / "90 nap" and dropping the
  // trailing unit onto a line of its own inside the narrow KPI card.
  const bind = (s: string) => s.replace(/ /g, '\u00A0')
  const revLabel = `${L('revenue')} · ${bind(activeStoreName ?? L('groupTotal'))} · ${bind(periodLabel)}`
  const vsPrevLabel = prevRangeText ? `${L('vsPrev')} · ${bind(prevRangeText)}` : L('vsPrev')
  const sep = lang === 'zh' ? '：' : ': '
  const fcNaText = fc.naReason === 'central_kitchen' ? L('foodCostNaCk') : L('foodCostNaNeutral')
  const foodCostLabel = fc.isNotApplicable ? (
    <span>{L('foodCost')} · {fcNaText}</span>
  ) : fc.isSingleDay ? (
    <span>{L('foodCost')} · {bind(L('foodCostSingleDayShort'))} · <span className="ps-nowrap">{L('foodCostNetBasis')}</span></span>
  ) : (
    <span>{L('foodCost')} · <span className="ps-nowrap">{L('foodCostNetBasis')}</span></span>
  )
  // Unified site-wide storno rate: storno_events ÷ (all_valid_receipts_incl_internal + storno_events),
  // 2 decimal places so Group KPI, single-store KPI, per-store table, and detail module match identically.
  const stornoPct = (s: an.OverviewStore) => {
    const denom = s.receipts + s.storno
    return denom > 0
      ? `${formatNumber((s.storno / denom) * 100, { maxDecimals: 2, minDecimals: 2, lang })}% (${num(s.storno, 0, lang)})`
      : '—'
  }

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
          value={deltaPct == null ? '—' : `${deltaPct > 0 ? '+' : ''}${formatNumber(deltaPct, { maxDecimals: 1, minDecimals: 1, lang })}%`} label={vsPrevLabel} />
        <Stat value={num(single ? single.receipts : k.receipts, 0, lang)} label={L('receipts')} />
        <Stat value={(single ? single.avg_check : k.avg_check) != null ? huf(single ? single.avg_check! : k.avg_check!, lang) : '—'} label={L('avgCheck')} />
        <Stat value={num(single ? single.guests : k.guests, 0, lang)} label={L('guests')} />
        <Stat tone={(single ? single.storno : k.storno_rate) ? 'warn' : 'neutral'}
          value={single ? stornoPct(single) : k.storno_rate != null ? `${formatNumber(k.storno_rate, { maxDecimals: 2, minDecimals: 2, lang })}%` : '—'} label={L('stornoRate')} />
        <Stat value={huf(effPurchases, lang)} label={L('purchases')} />
        {/* Food cost %: always computed on net revenue; non-regular stores suppress ratio & light,
            while single-day ("Yesterday") and incomplete goods-in windows suppress the traffic light. */}
        <Stat tone={fc.tone}
          value={<span>{fc.showLight && <span className={`an-light ${fc.light}`} />}{!fc.isNotApplicable && effFcKpis.food_cost_pct != null ? `${formatNumber(effFcKpis.food_cost_pct, { maxDecimals: 1, minDecimals: 1, lang })}%` : '—'}</span>}
          label={foodCostLabel} />
      </div>
      {fc.isNotApplicable && (
        <p className="note note-info gap-1" style={{ marginBottom: 8 }}>
          <span className="dot" />
          <span><b>{L('foodCost')}</b>{sep}{fcNaText}</span>
        </p>
      )}
      {!fc.isNotApplicable && (fc.isSingleDay || fc.isDataIncomplete) && (
        <p className="note note-info gap-1" style={{ marginBottom: 8 }}>
          <span className="dot" />
          <span>
            <b>{fc.isSingleDay ? L('foodCostSingleDay') : L('foodCostIncomplete')}</b>
            {fc.isSingleDay && <>{sep}{L('foodCostSingleDayHint')}</>}
            {fc.stores.length > 0 && (
              <>
                {fc.isSingleDay ? ' ' : sep}
                {fc.stores.map(s =>
                  `${s.warehouse_name ?? s.warehouse_id} · ${L('lastPurchaseDoc')} ${s.last_doc ? fmtDate(s.last_doc) : '—'}`
                ).join(lang === 'zh' ? '；' : '; ')}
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
                <td className="num">{stornoPct(s)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </Card>
      <p className="muted small" style={{ marginTop: 6, marginBottom: 0 }}>{L('stornoFormulaNote')}</p>

      {/* stornos, discounts, comps & staff / POS-account ranking (reuses date, store, net/gross switchers) */}
      <StaffRiskSalesSection
        L={L}
        lang={lang}
        scope={scope}
        from={o.from}
        to={o.to}
        days={days}
        net={net}
        restaurantId={single ? single.restaurant_id : null}
      />
    </>
  )
}

// ---- 2. Sales ------------------------------------------------------------------------------------
function Sales({ L, scope }: Props) {
  const { lang } = useI18n()
  const [range, setRange] = useState<DatePreset>('90')
  const [net, setNet] = useState(true)
  const [bucket, setBucket] = useState<'day' | 'week' | 'month'>('week')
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
      <WeekdayHourHeatmapSection
        L={L}
        lang={lang}
        scope={scope}
        from={from}
        to={to}
        days={days}
        net={net}
      />
      <DailySalesTableSection
        L={L}
        lang={lang}
        scope={scope}
        from={from}
        to={to}
        days={days}
        net={net}
      />
      <MenuMatrixAttachSection
        L={L}
        lang={lang}
        scope={scope}
        from={from}
        to={to}
        days={days}
        net={net}
      />
      <Card style={{ marginTop: 14 }}>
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
                  <tr key={i.item}><td><HuName text={i.item} entityType="product" /></td><td className="num">{num(i.qty)}</td><td className="num"><b>{huf(i.gross)}</b></td>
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
function Purchasing({ L, lang, scope }: Props & { lang: Lang }) {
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
      {p.purchase_scope_note && (
        <p className="note note-info gap-1" style={{ marginBottom: 12 }}>
          <Info size={16} />
          <span>{L(p.purchase_scope_note === 'central_kitchen' ? 'purchScopeCk' : 'purchScopeNeutral')}</span>
        </p>
      )}
      <div className="an-grid cols2">
        <Card>
          <b>{L('purchTrend')}</b>
          <div className="an-chart">{trend.length ? <AreaChart points={trend} fmt={huf} /> : <Empty title={L('empty')} />}</div>
          <p className="note note-info gap-1" style={{ marginTop: 8 }}><Info size={16} /><span className="small">{L('purchTrendNote')}</span></p>
        </Card>
        <Card>
          <b>{L('suppliers')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('suppliers')}</th><th className="num">{L('purchases')}</th><th className="w-bar" /></tr></thead>
            <tbody>{p.suppliers.map(s => (
              <tr key={s.supplier_name}><td>{formatSupplierName(s.supplier_name, lang)}</td><td className="num"><b>{huf(s.net, lang)}</b></td>
                <td><div className="bar"><div style={{ width: `${(s.net / maxSup) * 100}%` }} /></div></td></tr>
            ))}</tbody>
          </table>
        </Card>
      </div>

      <PriceSurgeSection
        L={L}
        lang={lang}
        alerts={p.alerts ?? []}
        outliers={p.outliers ?? []}
        meta={p.alert_meta}
      />
    </>
  )
}

// ---- 4. Inventory reconciliation & data health --------------------------------------------------
function Inventory({ L, scope }: Props) {
  const { lang } = useI18n()
  const [all, setAll] = useState(false)
  const [sev, setSev] = useState<string>('')
  const [showInactive, setShowInactive] = useState(false)
  const [limit, setLimit] = useState(100)
  const [shown, setShown] = useState(PAGE)
  const inv = useQuery({ queryKey: ['an', 'inv', all], queryFn: () => an.getInventory({ all }) })
  const vg = useQuery({ queryKey: ['an', 'vg', all], queryFn: () => an.getValuationGuardrails({ all }) })
  const inactive = useQuery({
    queryKey: ['an', 'inv-inactive', all, limit],
    enabled: showInactive,
    queryFn: () => an.getInventoryInactive({ all, limit }),
  })
  const dq = useQuery({ queryKey: ['an', 'dqItems', sev], queryFn: () => an.getDqItems({ severity: sev || null }) })
  const audit = useQuery({ queryKey: ['an', 'audit'], queryFn: () => an.getAudit({}) })

  if (inv.isPending || vg.isPending) return <Skeleton rows={6} />
  const i = inv.data!
  const g = vg.data
  const maxWh = Math.max(1, ...i.by_warehouse.map(w => w.value))
  const maxGrp = Math.max(1, ...i.by_group.map(grp => grp.value))
  const counts = dq.data?.counts ?? {}
  const rows = dq.data?.rows ?? []
  const ia = i.inactive
  // scope changed (core/all) => reset the detail paging
  const toggleInactive = () => { setShowInactive(s => !s); setLimit(100) }
  const handleSetAll = (next: boolean) => { setAll(next); setLimit(100) }

  return (
    <>
      {g ? (
        <ValuationGuardrailsPanel L={L} scope={scope} all={all} setAll={handleSetAll} guardrails={g} />
      ) : (
        <div className="toolbar wrap" style={{ marginBottom: 12 }}>
          <Stat value={huf(i.total_value)} label={`${L('stockValue')} · ${L('asOf')} ${fmtShortDate(i.snapshot_date)}`} />
          <span className="grow" />
          {scope.is_admin && <Segmented size="sm" value={all ? 'all' : 'core'} onChange={v => handleSetAll(v === 'all')}
            options={[{ value: 'core', label: L('core5') }, { value: 'all', label: L('all11') }]} />}
        </div>
      )}

      {/* inactive accounting (018): preserved intact below the valuation guardrails */}
      <p className="note note-info gap-1" style={{ marginTop: 12, marginBottom: 12 }}>
        <span className="dot" />
        <span>
          <b>{L('ofWhichInactive')}: {huf(ia.inactive_value)}</b>
          {' · '}{L('inactiveItems').replace('{n}', num(ia.inactive_lines))}
          {ia.inactive_negative_lines > 0 && <> · <span className="text-warn">{L('negLines').replace('{n}', num(ia.inactive_negative_lines))}</span></>}
          {'  '}
          <button type="button" className="link-btn" onClick={toggleInactive} style={{ marginLeft: 8 }}>
            {showInactive ? L('hideInactive') : L('showInactive').replace('{n}', num(ia.inactive_lines))}
          </button>
        </span>
      </p>

      {showInactive && (
        <Card className="table-wrap" style={{ marginBottom: 14 }}>
          {inactive.isPending ? <Skeleton rows={6} /> : !((inactive.data?.rows ?? []).length) ? <Empty title={L('inactiveNone')} /> : (
            <>
              <table className="table">
                <thead><tr><th>{L('ingredient')}</th><th>{L('byWarehouse')}</th><th className="num">{L('colQty')}</th><th className="num">{L('colValue')}</th><th className="num">{L('colDays')}</th></tr></thead>
                <tbody>
                  {(inactive.data?.rows ?? []).map((r, idx) => (
                    <tr key={r.warehouse_id + ':' + r.ingredient_name + idx} className={r.negative ? 'row-inactive' : undefined}>
                      <td><HuName text={r.ingredient_name} entityType="ingredient" /> {r.negative && <span className="sev-P1">●</span>} {r.group_name && <span className="muted small"><HuName text={r.group_name} entityType="ingredient_group" /></span>}</td>
                      <td>{r.warehouse_name ?? r.warehouse_id}</td>
                      <td className={`num${r.negative ? ' text-bad' : ''}`}>{num(r.qty)} <span className="muted small">{r.unit}</span></td>
                      <td className="num"><b>{huf(r.value)}</b></td>
                      <td className="num">{L('daysNoChange').replace('{n}', num(r.days_inactive))}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
              {(inactive.data?.total ?? 0) > (inactive.data?.rows ?? []).length &&
                <div className="center" style={{ marginTop: 10 }}>
                  <Button size="sm" variant="secondary" onClick={() => setLimit(n => n + 100)}>{L('loadMore')} ({(inactive.data?.rows ?? []).length}/{inactive.data?.total})</Button>
                </div>}
            </>
          )}
        </Card>
      )}
      <p className="note note-info small" style={{ marginBottom: 12 }}>
        {L('coverageNote').replace('{t}', String(i.threshold_days)).replace('{d}', String(i.snapshot_days))}
      </p>

      <div className="an-grid cols2">
        {!g && (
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
        )}
        <Card>
          <b>{L('byGroup')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('byGroup')}</th><th className="num">{L('stockValue')}</th><th className="w-bar" /></tr></thead>
            <tbody>{i.by_group.map(grp => (
              <tr key={grp.group_name}><td><HuName text={grp.group_name} entityType="ingredient_group" /></td><td className="num"><b>{huf(grp.value)}</b></td>
                <td><div className="bar"><div style={{ width: `${(grp.value / maxGrp) * 100}%` }} /></div></td></tr>
            ))}</tbody>
          </table>
        </Card>
        <Card>
          <b>{L('movements')}</b>
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('kind')}</th><th className="num">{L('value')}</th><th className="num">{L('docs')}</th></tr></thead>
            <tbody>{i.movements.map(m => (
              <tr key={m.type}><td>{movementLabel(lang, m.type)}</td><td className="num">{huf(m.value_net)}</td><td className="num">{num(m.docs)}</td></tr>
            ))}</tbody>
          </table>
        </Card>
      </div>

      {/* problem items — de-duplicated per warehouse+material, written in plain language */}
      <Card style={{ marginTop: 14 }}>
        <div className="row between wrap gap-1">
          <b>{L('problems')}</b>
          <Segmented size="sm" value={sev} onChange={v => { setSev(v); setShown(PAGE) }} options={[
            { value: '', label: `${L('all')} (${(counts.P0 ?? 0) + (counts.P1 ?? 0) + (counts.P2 ?? 0)})` },
            { value: 'P0', label: `${severityText('P0', lang)} (${counts.P0 ?? 0})` },
            { value: 'P1', label: `${severityText('P1', lang)} (${counts.P1 ?? 0})` },
            { value: 'P2', label: `${severityText('P2', lang)} (${counts.P2 ?? 0})` },
          ]} />
        </div>
        {dq.data && (
          <p className="muted small" style={{ marginTop: 4 }}>
            {L('dedupNote').replace('{d}', num(dq.data.dedup_count)).replace('{r}', num(dq.data.raw_count))}
            {dq.data.unidentified_count > 0 && ` · ${L('unidentNote').replace('{u}', num(dq.data.unidentified_count))}`}
          </p>
        )}
        <p className="muted small" style={{ marginTop: 2 }}>{L('problemsHint')}</p>
        {dq.isPending ? <Skeleton rows={5} /> : !rows.length ? <Empty title={L('noProblems')} /> : (
          <>
            <div className="dq-list" style={{ marginTop: 10 }}>
              {rows.slice(0, shown).map((r, idx) => <DqCard key={idx} r={r} L={L} lang={lang} />)}
            </div>
            {shown < rows.length && (
              <div className="row center" style={{ marginTop: 10 }}>
                <button className="chip-btn" onClick={() => setShown(s => s + PAGE)}>
                  {L('showMore')} ({rows.length - shown})
                </button>
              </div>
            )}
          </>
        )}
      </Card>

      {/* daily audit R1-R4 */}
      <Card style={{ marginTop: 14 }}>
        <b>{L('audit')}</b>
        {audit.isPending ? <Skeleton rows={4} /> : (
          <table className="table" style={{ marginTop: 8 }}>
            <thead><tr><th>{L('rule')}</th><th>{L('subject')}</th><th>{L('detail')}</th><th>{L('severity')}</th></tr></thead>
            <tbody>{(audit.data?.checks ?? []).filter(c => c.severity !== 'ok').slice(0, 100).map((c, idx) => (
              <tr key={idx}><td><b>{c.rule}</b> <span className="muted small">{L('aud' + c.rule) !== 'aud' + c.rule ? L('aud' + c.rule) : c.title}</span></td><td>{c.rule === 'R2' ? <HuName text={c.subject} entityType="ingredient" /> : c.subject}</td><td className="muted small">{formatAuditDetail(c.rule, c.detail, lang)}</td>
                <td><span className={c.severity.startsWith('P') ? `sev-${c.severity}` : 'muted'}>
                  {(c.severity === 'P0' || c.severity === 'P1' || c.severity === 'P2') ? severityText(c.severity, lang) : c.severity}
                </span></td></tr>
            ))}</tbody>
          </table>
        )}
      </Card>
    </>
  )
}

// One problem material as a card: readable on 360/390 — warehouse, material, every problem it hit,
// its book qty/unit/price, and the book-value amount, with no raw code or English log line.
function DqCard({ r, L, lang }: { r: an.DqItem; L: (k: string) => string; lang: Lang }) {
  const name = r.identified ? (r.subject ?? '—') : `${L('unidentified')} · ${r.ref ?? '?'}`
  const canTranslate = r.identified && !!r.subject && (r.subject_type === 'material' || r.subject_type === 'product')
  return (
    <div className="dq-card">
      <div className="dq-top">
        <span className={`dq-sev sev-${r.severity}`}>{severityText(r.severity, lang)}</span>
        {r.warehouse_name && <span className="chip-loc">{r.warehouse_name}</span>}
        <span className="grow" />
        {r.book_value != null && <b className="dq-amt">{huf(r.book_value)}</b>}
      </div>
      <div className="dq-name">
        {canTranslate
          ? <HuName text={r.subject!} entityType={r.subject_type === 'product' ? 'product' : 'ingredient'} />
          : name}
      </div>
      <ul className="dq-issues">
        {r.issues.map((is, k) => (
          <li key={k}><span className={`dot sev-${is.severity}`} />{issueText(is, lang)}</li>
        ))}
      </ul>
      {(r.qty != null || r.unit_price != null) && (
        <div className="dq-meta muted small">
          {r.qty != null && <span>{L('bookQtyCol')}: {qtyUnit(r.qty, r.unit, 2, lang)}</span>}
          {r.qty != null && r.qty <= 0
            ? <span>{L('unitPriceCol')}: {L('unitPriceNaQty')}</span>
            : r.unit_price != null && <span>{L('unitPriceCol')}: {hufUnit(r.unit_price, lang)}{r.unit ? `/${r.unit}` : ''}</span>}
        </div>
      )}
    </div>
  )
}
