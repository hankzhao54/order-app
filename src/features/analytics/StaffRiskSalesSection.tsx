import { useEffect, useMemo, useRef, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ArrowDown, ArrowUp, ChevronDown, ChevronUp, Clock, Info, MoveHorizontal, ShieldAlert } from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtDate, fmtPct, huf, num } from '@/lib/format'
import * as an from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented, Skeleton, Stat } from '@/ui/primitives'
import type { L } from './labels'
import {
  analyzeHourlyRisk,
  computeReconciliation,
  DEFAULT_MIN_DISCOUNT_FT,
  DEFAULT_MIN_SAMPLE_RECEIPTS,
  DISCOUNT_THRESHOLD_PRESETS,
  formatBudapestDateTime,
  formatHourLabel,
  internalCategoryLabelKey,
  sortStaffRows,
  type SortDir,
  type StaffSortKey,
} from './staffRisk'

const DETAILS_PAGE_SIZE = 30

export function StaffRiskSalesSection({
  L,
  lang,
  scope,
  from,
  to,
  days,
  net,
  restaurantId,
}: {
  L: L
  lang: Lang
  scope: an.ScopeInfo
  from?: string
  to?: string
  days: number | null
  net: boolean
  restaurantId: number | null
}) {
  const [sortKey, setSortKey] = useState<StaffSortKey>('revenue')
  const [sortDir, setSortDir] = useState<SortDir>('desc')
  const [minDiscount, setMinDiscount] = useState<number>(DEFAULT_MIN_DISCOUNT_FT)
  const [showDetails, setShowDetails] = useState<boolean>(true)
  const [detailKind, setDetailKind] = useState<an.StaffRiskDetailKind>('all')
  const [detailLimit, setDetailLimit] = useState<number>(DETAILS_PAGE_SIZE)
  const [hourlyMetric, setHourlyMetric] = useState<'storno' | 'discount'>('storno')
  const [tableOverflow, setTableOverflow] = useState<boolean>(false)
  const tableScrollRef = useRef<HTMLDivElement | null>(null)

  const multiStore = scope.is_admin || scope.restaurants.length > 1
  const showStoreCol = multiStore && restaurantId == null

  const summaryQ = useQuery({
    queryKey: ['an', 'staff-risk', from, to, net, days, restaurantId, minDiscount],
    queryFn: () =>
      an.getStaffRiskSummary({
        from,
        to,
        net,
        days,
        restaurantId,
        minDiscount,
        minSample: DEFAULT_MIN_SAMPLE_RECEIPTS,
      }),
    enabled: !!from,
  })

  const detailsQ = useQuery({
    queryKey: ['an', 'staff-risk-details', from, to, net, days, restaurantId, detailKind, minDiscount, detailLimit],
    queryFn: () =>
      an.getStaffRiskDetails({
        from,
        to,
        net,
        days,
        restaurantId,
        kind: detailKind,
        minDiscount,
        includeInternal: false,
        limit: detailLimit,
        offset: 0,
      }),
    enabled: !!from && showDetails,
  })

  const data = summaryQ.data
  const hasIndividualStaff = (data?.meta.individual_staff_count ?? 0) > 0
  const sectionTitle = hasIndividualStaff ? L('srTitleWithStaff') : L('srTitle')
  const rankingTitle = hasIndividualStaff ? L('srRankingTitleWithStaff') : L('srRankingTitle')

  const sortedRows = useMemo(
    () => sortStaffRows(data?.staff_rows ?? [], sortKey, sortDir),
    [data?.staff_rows, sortKey, sortDir],
  )
  const hourlyDiag = useMemo(
    () => analyzeHourlyRisk(data?.hourly ?? []),
    [data?.hourly],
  )
  const reconcile = useMemo(
    () => computeReconciliation(data?.staff_rows ?? [], data?.internal_buckets ?? []),
    [data?.staff_rows, data?.internal_buckets],
  )

  useEffect(() => {
    const el = tableScrollRef.current
    if (!el) return
    const check = () => setTableOverflow(el.scrollWidth - el.clientWidth > 4)
    check()
    if (typeof ResizeObserver === 'undefined') return
    const ro = new ResizeObserver(check)
    ro.observe(el)
    return () => ro.disconnect()
  }, [sortedRows, showStoreCol, lang])

  const sep = lang === 'zh' ? '：' : ': '
  const freshnessDate = data?.latest_complete_date ?? scope.latest_complete_date ?? scope.max_date
  const taxBasisLabel = net ? L('srBasisNet') : L('srBasisGross')

  const toggleSort = (k: StaffSortKey) => {
    if (sortKey === k) {
      setSortDir(d => (d === 'desc' ? 'asc' : 'desc'))
    } else {
      setSortKey(k)
      setSortDir('desc')
    }
  }

  const handleKindChange = (k: an.StaffRiskDetailKind) => {
    setDetailKind(k)
    setDetailLimit(DETAILS_PAGE_SIZE)
  }

  const handleThresholdChange = (v: number) => {
    setMinDiscount(v)
    setDetailLimit(DETAILS_PAGE_SIZE)
  }

  const SortTh = ({ k, label, className = 'num' }: { k: StaffSortKey; label: string; className?: string }) => {
    const active = sortKey === k
    return (
      <th scope="col" className={className}>
        <button
          type="button"
          className={`sr-sort-btn${active ? ' is-active' : ''}`}
          onClick={() => toggleSort(k)}
          aria-pressed={active}
        >
          <span>{label}</span>
          {active && (sortDir === 'desc' ? <ArrowDown size={12} aria-hidden /> : <ArrowUp size={12} aria-hidden />)}
        </button>
      </th>
    )
  }

  const DualSortTh = ({
    primaryKey,
    primaryLabel,
    rateKey,
    rateLabel,
  }: {
    primaryKey: StaffSortKey
    primaryLabel: string
    rateKey: StaffSortKey
    rateLabel: string
  }) => {
    const pActive = sortKey === primaryKey
    const rActive = sortKey === rateKey
    return (
      <th scope="col" className="num">
        <div className="sr-dual-th">
          <button
            type="button"
            className={`sr-sort-btn${pActive ? ' is-active' : ''}`}
            onClick={() => toggleSort(primaryKey)}
            aria-pressed={pActive}
          >
            <span>{primaryLabel}</span>
            {pActive && (sortDir === 'desc' ? <ArrowDown size={11} aria-hidden /> : <ArrowUp size={11} aria-hidden />)}
          </button>
          <span className="muted">/</span>
          <button
            type="button"
            className={`sr-sort-btn sr-sort-sub${rActive ? ' is-active' : ''}`}
            onClick={() => toggleSort(rateKey)}
            aria-pressed={rActive}
          >
            <span>{rateLabel}</span>
            {rActive && (sortDir === 'desc' ? <ArrowDown size={11} aria-hidden /> : <ArrowUp size={11} aria-hidden />)}
          </button>
        </div>
      </th>
    )
  }

  const bucketByCat = useMemo(() => {
    const m = new Map<an.InternalTabCategory, an.StaffRiskInternalBucket>()
    for (const b of data?.internal_buckets ?? []) m.set(b.category, b)
    return m
  }, [data?.internal_buckets])

  const compBucket = bucketByCat.get('comp_repi')
  const pointsBucket = bucketByCat.get('points_pont')
  const staffMealBucket = bucketByCat.get('staff_meal')

  return (
    <section className="sr-section" aria-label={sectionTitle}>
      {/* 1. Module Header, Disclaimers & KPI Summary */}
      <Card>
        <div className="sr-head">
          <div className="sr-title-block">
            <div className="sr-title-row">
              <b>{sectionTitle}</b>
              {freshnessDate && (
                <Badge tone="neutral" className="sr-fresh-badge">
                  <Clock size={12} aria-hidden />
                  <span>{L('srAsOf').replace('{d}', fmtDate(freshnessDate))}</span>
                </Badge>
              )}
            </div>
            <p className="muted small sr-sub">{L('srSubtitle')}</p>
          </div>
        </div>

        {/* Neutral review framing + POS operator attribution disclaimer (always visible) */}
        <p className="note note-info gap-1 sr-banner">
          <Info size={15} />
          <span>
            <b>{L('srNeutralLead')}</b>{sep}{L('srNeutralBody')}
            {' · '}
            {L('srOperatorNote')}
          </span>
        </p>

        {summaryQ.isPending ? (
          <Skeleton rows={5} />
        ) : !data || data.totals.receipts === 0 ? (
          <Empty title={L('empty')} />
        ) : (
          <>
            {data.meta.all_shared_accounts && (
              <p className="note note-warn gap-1 sr-banner">
                <ShieldAlert size={15} />
                <span>
                  <b>{L('srSharedOnlyTitle')}</b>{sep}{L('srSharedOnlyBody')}
                </span>
              </p>
            )}

            {data.meta.tip_low_coverage && (
              <p className="note note-info gap-1 sr-banner">
                <Info size={15} />
                <span>
                  <b>{L('srTipNoticeTitle')}</b>{sep}
                  {L('srTipNoticeBody')
                    .replace('{p}', fmtPct(data.meta.tip_recorded_pct, 1, lang))
                    .replace('{sf}', huf(data.meta.service_fee_amount, lang))}
                </span>
              </p>
            )}

            {/* 4 executive review KPIs (explicit tax basis on every monetary KPI) */}
            <div className="stats sr-stats">
              <Stat
                tone={data.totals.storno_events > 0 ? 'warn' : 'neutral'}
                value={
                  <span className="sr-nowrap">
                    {data.totals.storno_rate != null ? fmtPct(data.totals.storno_rate, 2, lang) : '—'}
                    {' · '}
                    {num(data.totals.storno_events, 0, lang)}
                  </span>
                }
                label={
                  `${L('srKpiStorno')} · ${huf(data.totals.storno_amount, lang)} (${taxBasisLabel})`
                  + (data.totals.storno_unpaired > 0
                    ? ` · ${L('srUnpairedCount').replace('{n}', num(data.totals.storno_unpaired, 0, lang))}`
                    : '')
                }
              />
              <Stat
                tone={data.totals.large_discount_count > 0 ? 'warn' : 'neutral'}
                value={
                  <span className="sr-nowrap">
                    {huf(data.totals.discount_amount, lang)}
                    {data.totals.discount_rate != null ? ` (${fmtPct(data.totals.discount_rate, 2, lang)})` : ''}
                  </span>
                }
                label={
                  `${L('srKpiDiscount')} · ${L('srLargeCount').replace('{n}', num(data.totals.large_discount_count, 0, lang))}`
                  + (data.totals.full_comp_regular_count > 0
                    ? ` · ${L('srFullCompCount').replace('{n}', num(data.totals.full_comp_regular_count, 0, lang))}`
                    : '')
                }
              />
              <Stat
                value={
                  <span className="sr-nowrap">
                    {huf(data.totals.internal_discount, lang)}
                    {' · '}
                    {num(data.totals.internal_receipts, 0, lang)}
                  </span>
                }
                label={
                  `${L('srKpiInternal')} · ${L('srCatComp')} ${num(compBucket?.receipts ?? 0, 0, lang)} / `
                  + `${L('srCatPoints')} ${num(pointsBucket?.receipts ?? 0, 0, lang)} / `
                  + `${L('srCatStaffMeal')} ${num(staffMealBucket?.receipts ?? 0, 0, lang)}`
                }
              />
              <Stat
                value={
                  <span className="sr-nowrap">
                    {huf(data.totals.tip_amount, lang)}
                    {data.totals.tip_rate != null ? ` (${fmtPct(data.totals.tip_rate, 2, lang)})` : ''}
                  </span>
                }
                label={
                  `${L('srKpiTip')} · ${L('srTipCoverage').replace('{p}', fmtPct(data.meta.tip_recorded_pct, 1, lang))}`
                  + (data.totals.service_fee_amount > 0
                    ? ` · ${L('srServiceFee')} ${huf(data.totals.service_fee_amount, lang)}`
                    : '')
                }
              />
            </div>

            {/* Internal house-tab mutually exclusive breakdown pills */}
            <div className="sr-internal-strip">
              <span className="muted small sr-internal-label">{L('srInternalBreakdown')}{sep}</span>
              <div className="sr-internal-pills">
                {(data.internal_buckets ?? []).map(b => (
                  <span key={b.category} className="sr-pill">
                    <span className="sr-pill-name">{L(internalCategoryLabelKey(b.category))}</span>
                    <b className="sr-nowrap">{num(b.receipts, 0, lang)}</b>
                    <span className="muted sr-nowrap">({huf(b.discount_amount, lang)})</span>
                  </span>
                ))}
              </div>
            </div>

            <p className="muted small sr-footnotes">
              {L('stornoFormulaNote')}
              {' · '}
              {L('srDiscountBasisFootnote').replace('{t}', huf(minDiscount, lang))}
            </p>
          </>
        )}
      </Card>

      {/* 2. POS Account / Staff Ranking */}
      {data && data.totals.receipts > 0 && (
        <Card>
          <div className="sr-card-head">
            <div>
              <b>{rankingTitle}</b>
              <p className="muted small sr-sub">
                {L('srRankingSub').replace('{m}', String(data.meta.min_sample_receipts))}
              </p>
            </div>
            <div className="sr-mobile-sort">
              <span className="muted small">{L('srSortBy')}</span>
              <select
                className="input select"
                aria-label={L('srSortBy')}
                value={sortKey}
                onChange={e => { setSortKey(e.target.value as StaffSortKey); setSortDir('desc') }}
              >
                <option value="revenue">{L('srColRevenue')}</option>
                <option value="receipts">{L('srColReceipts')}</option>
                <option value="avg_per_guest">{L('srColAvgGuest')}</option>
                <option value="storno_rate">{L('srColStornoRate')}</option>
                <option value="storno_count">{L('srColStorno')}</option>
                <option value="discount_rate">{L('srColDiscRate')}</option>
                <option value="discount_amount">{L('srColDisc')}</option>
                <option value="comp_amount">{L('srCatComp')}</option>
                <option value="tip_rate">{L('srColTipRate')}</option>
              </select>
            </div>
          </div>

          {tableOverflow && (
            <div className="sr-scroll-hint sr-desktop-only muted small" aria-live="polite">
              <MoveHorizontal size={13} aria-hidden />
              <span>{L('srScrollMoreHint')}</span>
            </div>
          )}

          {/* Desktop / tablet compact 9-column table: fits cleanly in 1280-1440px, scrolls inside card when narrower */}
          <div
            ref={tableScrollRef}
            className={`sr-table-scroll sr-desktop-only${tableOverflow ? ' has-overflow' : ''}`}
            role="region"
            aria-label={rankingTitle}
          >
            <table className="table sr-table sr-table-compact">
              <thead>
                <tr>
                  <th scope="col" className="sr-sticky">{hasIndividualStaff ? L('srColStaff') : L('srColPosAccount')}</th>
                  {showStoreCol && <th scope="col">{L('store')}</th>}
                  <SortTh k="receipts" label={L('srColReceipts')} />
                  <SortTh k="revenue" label={net ? L('srColNetRev') : L('srColGrossRev')} />
                  <SortTh k="avg_per_guest" label={L('srColAvgGuest')} />
                  <DualSortTh
                    primaryKey="storno_count"
                    primaryLabel={L('srColStornoShort')}
                    rateKey="storno_rate"
                    rateLabel="%"
                  />
                  <DualSortTh
                    primaryKey="discount_amount"
                    primaryLabel={L('srColDiscShort')}
                    rateKey="discount_rate"
                    rateLabel="%"
                  />
                  <SortTh k="comp_amount" label={L('srColInternalWaived')} />
                  <DualSortTh
                    primaryKey="tip_amount"
                    primaryLabel={L('srColTip')}
                    rateKey="tip_rate"
                    rateLabel="%"
                  />
                </tr>
              </thead>
              <tbody>
                {sortedRows.map(r => {
                  const rowInternalWaived = r.comp_amount + r.points_amount + r.staff_meal_amount
                  return (
                    <tr key={`${r.restaurant_id}:${r.staff_name}`} className={r.is_shared_account ? 'sr-row-shared' : undefined}>
                      <td className="sr-sticky sr-staff-cell">
                        <span className="sr-staff-name">{r.staff_name || L('srUnnamedAccount')}</span>
                        <div className="sr-badges">
                          {r.is_shared_account && <Badge tone="info">{L('srSharedBadge')}</Badge>}
                          {r.low_sample && <Badge tone="warn">{L('srLowSample')}</Badge>}
                        </div>
                      </td>
                      {showStoreCol && <td className="sr-nowrap">{r.restaurant_name}</td>}
                      <td className="num sr-nowrap">{num(r.receipts, 0, lang)}</td>
                      <td className="num sr-nowrap"><b>{huf(r.revenue, lang)}</b></td>
                      <td className="num sr-nowrap">
                        {r.avg_per_guest != null ? huf(r.avg_per_guest, lang) : '—'}
                      </td>
                      <td className="num sr-nowrap">
                        <div className="sr-stack-cell">
                          {r.storno_count > 0 ? (
                            <span>
                              <b>{num(r.storno_count, 0, lang)}</b>
                              <span className="muted small"> · {huf(r.storno_amount, lang)}</span>
                            </span>
                          ) : <span className="muted">0</span>}
                          <span className="sr-stack-sub">
                            {r.storno_rate != null ? fmtPct(r.storno_rate, 2, lang) : '—'}
                            {r.low_sample && <Badge tone="warn" className="sr-sample-badge">{L('srLowSample')}</Badge>}
                          </span>
                        </div>
                      </td>
                      <td className="num sr-nowrap">
                        <div className="sr-stack-cell">
                          {r.discount_amount > 0 ? <b>{huf(r.discount_amount, lang)}</b> : <span className="muted">0 Ft</span>}
                          <span className="sr-stack-sub">
                            {r.discount_rate != null ? fmtPct(r.discount_rate, 2, lang) : '—'}
                            {r.low_sample && <Badge tone="warn" className="sr-sample-badge">{L('srLowSample')}</Badge>}
                          </span>
                        </div>
                      </td>
                      <td className="num sr-nowrap">
                        {rowInternalWaived > 0 ? (
                          <div className="sr-internal-mini">
                            <b>{huf(rowInternalWaived, lang)}</b>
                            <span className="muted small">
                              {[
                                r.comp_count > 0 ? `${L('srCatCompShort')} ${num(r.comp_count, 0, lang)}` : '',
                                r.points_count > 0 ? `${L('srCatPointsShort')} ${num(r.points_count, 0, lang)}` : '',
                                r.staff_meal_count > 0 ? `${L('srCatStaffMealShort')} ${num(r.staff_meal_count, 0, lang)}` : '',
                              ].filter(Boolean).join(' · ')}
                            </span>
                          </div>
                        ) : <span className="muted">0 Ft</span>}
                      </td>
                      <td className="num sr-nowrap">
                        <div className="sr-stack-cell">
                          {r.tip_amount > 0 ? huf(r.tip_amount, lang) : <span className="muted">0 Ft</span>}
                          <span className="sr-stack-sub">
                            {r.tip_rate != null ? fmtPct(r.tip_rate, 2, lang) : '—'}
                          </span>
                        </div>
                      </td>
                    </tr>
                  )
                })}

                {/* Internal house-tab reconciliation row: every additive column strictly sums with rows above */}
                <tr className="sr-row-reconcile">
                  <td className="sr-sticky sr-staff-cell">
                    <b>{L('srInternalRowTitle')}</b>
                    <div className="muted small sr-sticky-sub">{L('srInternalRowShortHint')}</div>
                  </td>
                  {showStoreCol && <td className="muted small">{L('allStores')}</td>}
                  <td className="num sr-nowrap">{num(reconcile.internalReceipts, 0, lang)}</td>
                  <td className="num sr-nowrap"><b>{huf(reconcile.internalRevenue, lang)}</b></td>
                  <td className="num muted">—</td>
                  <td className="num sr-nowrap">
                    {data.totals.internal_storno_events > 0
                      ? <b>{num(data.totals.internal_storno_events, 0, lang)}</b>
                      : <span className="muted">0</span>}
                  </td>
                  <td className="num muted" title={L('srInternalDiscColNote')}>—</td>
                  <td className="num sr-nowrap">
                    <div className="sr-internal-mini">
                      <b>{huf(reconcile.otherInternalWaived, lang)}</b>
                      <span className="muted small">
                        {L('srOtherInternalShort')} {num(reconcile.otherInternalCount, 0, lang)}
                      </span>
                    </div>
                  </td>
                  <td className="num muted">—</td>
                </tr>

                {/* Grand total row: every additive column = exact sum of rows above; non-additive ratios marked */}
                <tr className="sr-row-total">
                  <td className="sr-sticky sr-staff-cell">
                    <b>{L('srGrandTotalRow')}</b>
                    <div className="muted small sr-sticky-sub">{L('srGrandTotalShortHint')}</div>
                  </td>
                  {showStoreCol && <td />}
                  <td className="num sr-nowrap"><b>{num(data.totals.receipts, 0, lang)}</b></td>
                  <td className="num sr-nowrap"><b>{huf(data.totals.revenue, lang)}</b></td>
                  <td className="num sr-nowrap">
                    <div className="sr-stack-cell">
                      <b>{data.totals.avg_per_guest != null ? huf(data.totals.avg_per_guest, lang) : '—'}</b>
                      <span className="sr-stack-sub">{L('srNonAddRegOnly')}</span>
                    </div>
                  </td>
                  <td className="num sr-nowrap">
                    <div className="sr-stack-cell">
                      <span>
                        <b>{num(data.totals.storno_events, 0, lang)}</b>
                        <span className="muted small"> · {huf(data.totals.storno_amount, lang)}</span>
                      </span>
                      <span className="sr-stack-sub">
                        <b>{data.totals.storno_rate != null ? fmtPct(data.totals.storno_rate, 2, lang) : '—'}</b>
                        {' · '}{L('srNonAddAllRc')}
                      </span>
                    </div>
                  </td>
                  <td className="num sr-nowrap">
                    <div className="sr-stack-cell">
                      <b>{huf(data.totals.discount_amount, lang)}</b>
                      <span className="sr-stack-sub">
                        <b>{data.totals.discount_rate != null ? fmtPct(data.totals.discount_rate, 2, lang) : '—'}</b>
                        {' · '}{L('srNonAddRegOnly')}
                      </span>
                    </div>
                  </td>
                  <td className="num sr-nowrap">
                    <div className="sr-stack-cell">
                      <b>{huf(reconcile.internalDiscount, lang)}</b>
                      <span className="sr-stack-sub">{L('srBasisGross')}</span>
                    </div>
                  </td>
                  <td className="num sr-nowrap">
                    <div className="sr-stack-cell">
                      <b>{huf(data.totals.tip_amount, lang)}</b>
                      <span className="sr-stack-sub">
                        <b>{data.totals.tip_rate != null ? fmtPct(data.totals.tip_rate, 2, lang) : '—'}</b>
                        {' · '}{L('srNonAddRegOnly')}
                      </span>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <p className="muted small sr-footnotes sr-desktop-only">
            {L('srReconcileColNote').replace('{basis}', taxBasisLabel)}
          </p>

          {/* Mobile card layout (<= 640px): zero page-level horizontal scroll, no wrapped currency */}
          <div className="sr-mobile-cards sr-mobile-only">
            {sortedRows.map(r => (
              <div key={`${r.restaurant_id}:${r.staff_name}`} className={`sr-card-item${r.is_shared_account ? ' is-shared' : ''}`}>
                <div className="sr-card-top">
                  <div className="sr-card-id">
                    <b>{r.staff_name || L('srUnnamedAccount')}</b>
                    {showStoreCol && <span className="chip-loc">{r.restaurant_name}</span>}
                    {r.is_shared_account && <Badge tone="info">{L('srSharedBadge')}</Badge>}
                    {r.low_sample && <Badge tone="warn">{L('srLowSample')}</Badge>}
                  </div>
                  <b className="sr-nowrap">{huf(r.revenue, lang)}</b>
                </div>
                <div className="sr-card-grid">
                  <div>
                    <span className="muted small">{L('srColReceipts')}</span>
                    <b className="sr-nowrap">{num(r.receipts, 0, lang)}</b>
                  </div>
                  <div>
                    <span className="muted small">{L('srColAvgGuest')}</span>
                    <b className="sr-nowrap">{r.avg_per_guest != null ? huf(r.avg_per_guest, lang) : '—'}</b>
                  </div>
                  <div>
                    <span className="muted small">{L('srColStorno')}</span>
                    <b className="sr-nowrap">
                      {num(r.storno_count, 0, lang)}
                      {r.storno_rate != null ? ` (${fmtPct(r.storno_rate, 2, lang)})` : ''}
                    </b>
                  </div>
                  <div>
                    <span className="muted small">{L('srColDisc')}</span>
                    <b className="sr-nowrap">
                      {huf(r.discount_amount, lang)}
                      {r.discount_rate != null ? ` (${fmtPct(r.discount_rate, 2, lang)})` : ''}
                    </b>
                  </div>
                  <div>
                    <span className="muted small">{L('srColTip')}</span>
                    <b className="sr-nowrap">
                      {huf(r.tip_amount, lang)}
                      {r.tip_rate != null ? ` (${fmtPct(r.tip_rate, 2, lang)})` : ''}
                    </b>
                  </div>
                  <div>
                    <span className="muted small">{L('srColInternalWaived')}</span>
                    <b className="sr-nowrap">
                      {huf(r.comp_amount + r.points_amount + r.staff_meal_amount, lang)}
                    </b>
                  </div>
                </div>
              </div>
            ))}

            {/* Mobile reconciliation summary card */}
            <div className="sr-card-item sr-card-reconcile">
              <div className="sr-card-top">
                <b>{L('srGrandTotalRow')}</b>
                <b className="sr-nowrap">{huf(data.totals.revenue, lang)}</b>
              </div>
              <div className="sr-reconcile-lines small">
                {reconcile.individualReceipts > 0 && (
                  <div className="row between">
                    <span className="muted">{L('srReconcileIndividual')}</span>
                    <span className="sr-nowrap">{num(reconcile.individualReceipts, 0, lang)} · {huf(reconcile.individualRevenue, lang)}</span>
                  </div>
                )}
                {reconcile.sharedReceipts > 0 && (
                  <div className="row between">
                    <span className="muted">{L('srReconcileShared')}</span>
                    <span className="sr-nowrap">{num(reconcile.sharedReceipts, 0, lang)} · {huf(reconcile.sharedRevenue, lang)}</span>
                  </div>
                )}
                <div className="row between">
                  <span className="muted">{L('srInternalRowTitle')}</span>
                  <span className="sr-nowrap">{num(reconcile.internalReceipts, 0, lang)} · {huf(reconcile.internalRevenue, lang)}</span>
                </div>
                <div className="row between sr-reconcile-sum">
                  <b>{L('srGrandTotalHint')}</b>
                  <b className="sr-nowrap">{num(data.totals.receipts, 0, lang)} · {huf(data.totals.revenue, lang)}</b>
                </div>
              </div>
            </div>
          </div>
        </Card>
      )}

      {/* 3. Hourly Storno & Discount Distribution (compared against hourly receipt volume) */}
      {data && data.hourly.length > 0 && (
        <Card>
          <div className="sr-card-head">
            <div>
              <b>{L('srHourlyTitle')}</b>
              <p className="muted small sr-sub">{L('srHourlySub')}</p>
            </div>
            <Segmented
              size="sm"
              value={hourlyMetric}
              onChange={setHourlyMetric}
              options={[
                { value: 'storno', label: L('srHourlyStornoMode') },
                { value: 'discount', label: L('srHourlyDiscMode') },
              ]}
            />
          </div>

          {/* Closing-hour & peak rate callout strip */}
          <div className="sr-hourly-highlights">
            {hourlyDiag.peakStornoHour && (
              <span className="sr-hl-pill">
                <span className="muted small">{L('srPeakStornoHour')}{sep}</span>
                <b className="sr-nowrap">
                  {formatHourLabel(hourlyDiag.peakStornoHour.hour)} ({fmtPct(hourlyDiag.peakStornoHour.storno_rate ?? 0, 2, lang)})
                </b>
              </span>
            )}
            {hourlyDiag.peakDiscountAmtHour && (
              <span className="sr-hl-pill">
                <span className="muted small">{L('srPeakDiscHour')}{sep}</span>
                <b className="sr-nowrap">
                  {formatHourLabel(hourlyDiag.peakDiscountAmtHour.hour)} ({huf(hourlyDiag.peakDiscountAmtHour.discount_amount, lang)})
                </b>
              </span>
            )}
            {hourlyDiag.lateClosingShareStorno != null && (
              <span className="sr-hl-pill">
                <span className="muted small">{L('srLateShareStorno')}{sep}</span>
                <b className="sr-nowrap">{fmtPct(hourlyDiag.lateClosingShareStorno, 1, lang)}</b>
              </span>
            )}
            {hourlyDiag.lateClosingShareDiscountAmt != null && (
              <span className="sr-hl-pill">
                <span className="muted small">{L('srLateShareDisc')}{sep}</span>
                <b className="sr-nowrap">{fmtPct(hourlyDiag.lateClosingShareDiscountAmt, 1, lang)}</b>
              </span>
            )}
          </div>

          <div className="sr-hourly-list">
            {data.hourly.map(h => {
              const rate = hourlyMetric === 'storno' ? (h.storno_rate ?? 0) : (h.discount_rate ?? 0)
              const maxRate = hourlyMetric === 'storno' ? hourlyDiag.maxStornoRate : hourlyDiag.maxDiscountRate
              const rateW = h.low_sample ? 0 : Math.min(100, (rate / maxRate) * 100)
              const volW = Math.min(100, (h.receipts / hourlyDiag.maxReceipts) * 100)
              const isLate = h.hour >= 21 || h.hour < 4
              const eventCount = hourlyMetric === 'storno' ? h.storno_count : h.discount_count
              const eventAmt = hourlyMetric === 'storno' ? h.storno_amount : h.discount_amount
              return (
                <div key={h.hour} className={`sr-hr-row${isLate ? ' is-late' : ''}${h.low_sample ? ' is-low-sample-row' : ''}`}>
                  <div className="sr-hr-label">
                    <span className="sr-hr-time">{formatHourLabel(h.hour)}</span>
                    <span className="muted small sr-nowrap">{num(h.receipts, 0, lang)} {L('srUnitRc')}</span>
                  </div>
                  <div className="sr-hr-bars">
                    {h.low_sample ? (
                      <div className="sr-hr-low-placeholder">
                        <Badge tone="warn" className="sr-sample-badge">{L('srLowSample')}</Badge>
                        <span className="muted small">{L('srHourlyLowNoBar')}</span>
                      </div>
                    ) : (
                      <div className="sr-hr-track sr-hr-track-rate" title={hourlyMetric === 'storno' ? L('srColStornoRate') : L('srColDiscRate')}>
                        <div
                          className={`sr-hr-fill ${hourlyMetric === 'storno' ? 'is-storno' : 'is-disc'}`}
                          style={{ width: `${rateW}%` }}
                        />
                      </div>
                    )}
                    <div className="sr-hr-track sr-hr-track-vol" title={L('srColReceipts')}>
                      <div className="sr-hr-fill is-vol" style={{ width: `${volW}%` }} />
                    </div>
                  </div>
                  <div className="sr-hr-vals">
                    {h.low_sample ? (
                      <span className="sr-nowrap">
                        <b>{L('srHourlyLowCount').replace('{n}', num(eventCount, 0, lang))}</b>
                      </span>
                    ) : (
                      <span className="sr-nowrap">
                        <b>
                          {hourlyMetric === 'storno'
                            ? (h.storno_rate != null ? fmtPct(h.storno_rate, 2, lang) : '—')
                            : (h.discount_rate != null ? fmtPct(h.discount_rate, 1, lang) : '—')}
                        </b>
                      </span>
                    )}
                    <span className="muted small sr-nowrap">
                      {h.low_sample
                        ? huf(eventAmt, lang)
                        : `${num(eventCount, 0, lang)} · ${huf(eventAmt, lang)}`}
                    </span>
                  </div>
                </div>
              )
            })}
          </div>
          <p className="muted small sr-footnotes">{L('srHourlyLegend')}</p>
        </Card>
      )}

      {/* 4. Expandable Storno & Large Discount Details (backend-paginated, unified gross basis) */}
      {data && data.totals.receipts > 0 && (
        <Card>
          <div className="sr-card-head">
            <div>
              <b>{L('srDetailsTitle')}</b>
              <p className="muted small sr-sub">
                {L('srDetailsSub').replace('{t}', huf(minDiscount, lang))}
              </p>
            </div>
            <Button
              size="sm"
              variant="secondary"
              onClick={() => setShowDetails(s => !s)}
              icon={showDetails ? <ChevronUp size={15} /> : <ChevronDown size={15} />}
            >
              {showDetails ? L('srHideDetails') : L('srShowDetails')}
            </Button>
          </div>

          {showDetails && (
            <>
              <div className="sr-detail-controls">
                <Segmented
                  size="sm"
                  value={detailKind}
                  onChange={handleKindChange}
                  options={[
                    { value: 'all', label: L('srKindAll') },
                    { value: 'storno', label: L('srKindStorno') },
                    { value: 'large_discount', label: L('srKindDiscount') },
                    { value: 'internal', label: L('srKindInternal') },
                  ]}
                />
                {detailKind !== 'storno' && detailKind !== 'internal' && (
                  <div className="sr-thresh-group">
                    <span className="muted small">{L('srThresholdLabel')}</span>
                    <div className="sr-thresh-pills">
                      {DISCOUNT_THRESHOLD_PRESETS.map(v => (
                        <button
                          key={v}
                          type="button"
                          className={`sr-thresh-btn${minDiscount === v ? ' on' : ''}`}
                          onClick={() => handleThresholdChange(v)}
                        >
                          ≥ {huf(v, lang)}
                        </button>
                      ))}
                    </div>
                  </div>
                )}
              </div>

              {detailsQ.isPending ? (
                <Skeleton rows={4} />
              ) : !(detailsQ.data?.rows?.length) ? (
                <Empty title={L('srNoDetails')} />
              ) : (
                <>
                  <p className="muted small sr-detail-count">
                    {L('srShowingCount')
                      .replace('{s}', num(detailsQ.data.rows.length, 0, lang))
                      .replace('{t}', num(detailsQ.data.total, 0, lang))}
                    {' · '}
                    {L('srDetailsGrossNote')}
                  </p>

                  {/* Desktop table */}
                  <div className="sr-table-scroll sr-desktop-only">
                    <table className="table sr-table">
                      <thead>
                        <tr>
                          <th scope="col">{L('srDetColTime')}</th>
                          <th scope="col">{L('srDetColType')}</th>
                          {showStoreCol && <th scope="col">{L('store')}</th>}
                          <th scope="col">{L('srDetColTable')}</th>
                          <th scope="col">{L('srDetColStaff')}</th>
                          <th scope="col" className="num">{L('srDetColOrigGross')}</th>
                          <th scope="col" className="num">{L('srDetColEventAmtGross')}</th>
                        </tr>
                      </thead>
                      <tbody>
                        {detailsQ.data.rows.map((row, idx) => (
                          <tr key={`${row.event_type}:${row.restaurant_id}:${row.receipt_id}:${idx}`}>
                            <td className="sr-nowrap">{formatBudapestDateTime(row.event_at, lang)}</td>
                            <td>
                              <div className="sr-badges">
                                {row.event_type === 'storno' && (
                                  <>
                                    <Badge tone="warn">{L('srTagStorno')}</Badge>
                                    {row.is_paired === false && (
                                      <Badge tone="bad">{L('srTagUnpaired')}</Badge>
                                    )}
                                  </>
                                )}
                                {row.event_type === 'full_discount' && (
                                  <Badge tone="warn">{L('srTagFullDisc')}</Badge>
                                )}
                                {row.event_type === 'large_discount' && (
                                  <Badge tone="info">{L('srTagLargeDisc')}</Badge>
                                )}
                                {row.event_type === 'internal' && row.internal_category && (
                                  <Badge tone="neutral">{L(internalCategoryLabelKey(row.internal_category))}</Badge>
                                )}
                              </div>
                            </td>
                            {showStoreCol && <td className="sr-nowrap">{row.restaurant_name}</td>}
                            <td>
                              <span>{row.table_name || '—'}</span>
                              {row.vip_label && <span className="muted small"> · {row.vip_label}</span>}
                            </td>
                            <td>
                              <span className="sr-nowrap">{row.staff_name || L('srUnnamedAccount')}</span>
                              {row.is_shared_account && (
                                <Badge tone="info" className="sr-inline-badge">{L('srSharedBadge')}</Badge>
                              )}
                              {row.storno_staff && (
                                <div className="muted small">
                                  {L('srReversalBy').replace('{s}', row.storno_staff)}
                                </div>
                              )}
                            </td>
                            <td className="num sr-nowrap">{huf(row.original_amount, lang)}</td>
                            <td className="num sr-nowrap">
                              <b>{huf(row.event_amount, lang)}</b>
                              {row.discount_pct != null && (
                                <span className="muted small"> ({fmtPct(row.discount_pct, 1, lang)})</span>
                              )}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>

                  {/* Mobile cards (explicit gross basis on both amounts) */}
                  <div className="sr-mobile-cards sr-mobile-only">
                    {detailsQ.data.rows.map((row, idx) => (
                      <div key={`${row.event_type}:${row.restaurant_id}:${row.receipt_id}:${idx}`} className="sr-card-item">
                        <div className="sr-card-top">
                          <div className="sr-badges">
                            {row.event_type === 'storno' && <Badge tone="warn">{L('srTagStorno')}</Badge>}
                            {row.event_type === 'storno' && row.is_paired === false && (
                              <Badge tone="bad">{L('srTagUnpaired')}</Badge>
                            )}
                            {row.event_type === 'full_discount' && <Badge tone="warn">{L('srTagFullDisc')}</Badge>}
                            {row.event_type === 'large_discount' && <Badge tone="info">{L('srTagLargeDisc')}</Badge>}
                            {row.event_type === 'internal' && row.internal_category && (
                              <Badge tone="neutral">{L(internalCategoryLabelKey(row.internal_category))}</Badge>
                            )}
                            {showStoreCol && <span className="chip-loc">{row.restaurant_name}</span>}
                          </div>
                          <div className="sr-card-amt-col">
                            <b className="sr-nowrap">{huf(row.event_amount, lang)}</b>
                            <span className="muted small sr-nowrap">{L('srBasisGross')}</span>
                          </div>
                        </div>
                        <div className="sr-det-meta small">
                          <span className="sr-nowrap">{formatBudapestDateTime(row.event_at, lang)}</span>
                          <span>· {L('srDetColTable')} {row.table_name || '—'}{row.vip_label ? ` (${row.vip_label})` : ''}</span>
                          <span>
                            · {row.staff_name || L('srUnnamedAccount')}
                            {row.is_shared_account ? ` [${L('srSharedBadge')}]` : ''}
                          </span>
                        </div>
                        <div className="sr-det-meta small muted">
                          <span className="sr-nowrap">{L('srDetColOrigGross')}{sep}{huf(row.original_amount, lang)}</span>
                          {row.discount_pct != null && (
                            <span className="sr-nowrap">· {fmtPct(row.discount_pct, 1, lang)}</span>
                          )}
                          {row.storno_staff && (
                            <span>· {L('srReversalBy').replace('{s}', row.storno_staff)}</span>
                          )}
                        </div>
                      </div>
                    ))}
                  </div>

                  {detailsQ.data.has_more && (
                    <div className="center" style={{ marginTop: 12 }}>
                      <Button
                        size="sm"
                        variant="secondary"
                        onClick={() => setDetailLimit(n => Math.min(100, n + DETAILS_PAGE_SIZE))}
                      >
                        {L('loadMore')} ({detailsQ.data.rows.length}/{detailsQ.data.total})
                      </Button>
                    </div>
                  )}
                </>
              )}
            </>
          )}
        </Card>
      )}
    </section>
  )
}
