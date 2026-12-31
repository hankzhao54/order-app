import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import {
  AlertTriangle,
  ChevronDown,
  ChevronRight,
  Clock,
  Info,
  Layers,
  Link2,
  Sparkles,
} from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtDate, formatNumber, huf, num } from '@/lib/format'
import * as an from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented, Select, Skeleton, Stat } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import { Sheet } from '@/ui/Sheet'
import type { L } from './labels'
import {
  QUADRANT_ORDER,
  QUADRANT_SYMBOL,
  attachBarWidthPct,
  computeScatterLayout,
  filterAttachRowsByChannel,
  findOverlappingPoints,
  sortCoPairs,
  sumMatrixRows,
  sumUnverifiedRows,
  type AttachBucketKey,
  type PairSortKey,
  type ScatterPoint,
} from './menuMatrix'

const REASON_ORDER: readonly an.UnverifiedReason[] = [
  'zero_cost',
  'set_menu',
  'cost_too_low',
  'cost_gte_price',
  'channel_cost_mismatch',
  'missing_cost',
]

function quadLabelKey(q: an.MenuQuadrant): string {
  if (q === 'star') return 'mmQuadStar'
  if (q === 'plowhorse') return 'mmQuadPlowhorse'
  if (q === 'puzzle') return 'mmQuadPuzzle'
  if (q === 'dog') return 'mmQuadDog'
  return 'mmQuadInsufficient'
}

function quadDescKey(q: an.MenuQuadrant): string {
  if (q === 'star') return 'mmQuadStarDesc'
  if (q === 'plowhorse') return 'mmQuadPlowhorseDesc'
  if (q === 'puzzle') return 'mmQuadPuzzleDesc'
  if (q === 'dog') return 'mmQuadDogDesc'
  return 'mmQuadInsufficientDesc'
}

function reasonLabelKey(r: an.UnverifiedReason): string {
  if (r === 'zero_cost') return 'mmReasonZero'
  if (r === 'set_menu') return 'mmReasonSetMenu'
  if (r === 'cost_too_low') return 'mmReasonTooLow'
  if (r === 'cost_gte_price') return 'mmReasonGtePrice'
  if (r === 'channel_cost_mismatch') return 'mmReasonChannelMismatch'
  return 'mmReasonMissing'
}

function reasonTone(r: an.UnverifiedReason): 'warn' | 'bad' | 'info' | 'neutral' {
  if (r === 'set_menu') return 'info'
  if (r === 'cost_gte_price' || r === 'channel_cost_mismatch') return 'bad'
  if (r === 'zero_cost' || r === 'cost_too_low') return 'warn'
  return 'neutral'
}

function channelLabel(c: an.MenuChannel, L: L): string {
  if (c === 'delivery') return L('mmChanDelivery')
  if (c === 'takeaway') return L('mmChanTakeaway')
  return L('mmChanDineIn')
}

function starPolygonPoints(cx: number, cy: number, outerR: number): string {
  const innerR = outerR * 0.48
  const pts: string[] = []
  for (let i = 0; i < 10; i++) {
    const angle = (-Math.PI / 2) + (i * Math.PI) / 5
    const rad = i % 2 === 0 ? outerR : innerR
    pts.push(`${(cx + Math.cos(angle) * rad).toFixed(1)},${(cy + Math.sin(angle) * rad).toFixed(1)}`)
  }
  return pts.join(' ')
}

function ScatterMarker({
  quadrant,
  cx,
  cy,
  r,
  selected,
}: {
  quadrant: an.MenuQuadrant
  cx: number
  cy: number
  r: number
  selected: boolean
}) {
  const cls = `mm-dot mm-dot-${quadrant}${selected ? ' is-selected' : ''}`
  if (quadrant === 'star') {
    return <polygon className={cls} points={starPolygonPoints(cx, cy, r * 1.18)} />
  }
  if (quadrant === 'plowhorse') {
    const s = r * 1.65
    return <rect className={cls} x={cx - s / 2} y={cy - s / 2} width={s} height={s} rx={2.5} />
  }
  if (quadrant === 'puzzle') {
    const d = r * 1.18
    const pts = `${cx},${cy - d} ${cx + d},${cy} ${cx},${cy + d} ${cx - d},${cy}`
    return <polygon className={cls} points={pts} />
  }
  if (quadrant === 'dog') {
    const d = r * 1.18
    const pts = `${cx},${cy - d} ${cx + d},${cy + d * 0.85} ${cx - d},${cy + d * 0.85}`
    return <polygon className={cls} points={pts} />
  }
  return <circle className={cls} cx={cx} cy={cy} r={r * 0.92} />
}

export function MenuMatrixAttachSection({
  L,
  lang,
  scope,
  from,
  to,
  days,
  net,
}: {
  L: L
  lang: Lang
  scope: an.ScopeInfo
  from?: string
  to?: string
  days: number | null
  net: boolean
}) {
  const [storeId, setStoreId] = useState<'group' | number>('group')
  const [mergeChannels, setMergeChannels] = useState(true)
  const [majorGroup, setMajorGroup] = useState<an.MenuMajorGroup>('mains')
  const [quadFilter, setQuadFilter] = useState<'all' | an.MenuQuadrant>('all')
  const [showScatterMobile, setShowScatterMobile] = useState(false)
  const [hoveredItem, setHoveredItem] = useState<an.MenuMatrixItem | null>(null)
  const [hoveredClusterCount, setHoveredClusterCount] = useState(1)
  const [selectedDish, setSelectedDish] = useState<an.MenuMatrixItem | null>(null)
  const [selectedCluster, setSelectedCluster] = useState<an.MenuMatrixItem[]>([])
  const [expandedMatrixKeys, setExpandedMatrixKeys] = useState<Record<string, boolean>>({})
  const [showAllMatrix, setShowAllMatrix] = useState(false)

  // Cost-to-Verify state
  const [reasonFilter, setReasonFilter] = useState<'all' | an.UnverifiedReason>('all')
  const [showAllUnverified, setShowAllUnverified] = useState(false)
  const [showRecon, setShowRecon] = useState(false)
  const [expandedUnvKeys, setExpandedUnvKeys] = useState<Record<string, boolean>>({})

  // Attach & Pairs state
  const [attachChannel, setAttachChannel] = useState<'dine_in' | 'delivery'>('dine_in')
  const [attachBucket, setAttachBucket] = useState<AttachBucketKey>('drink')
  const [pairSort, setPairSort] = useState<PairSortKey>('co_receipts')

  const multiStore = scope.is_admin || scope.restaurants.length > 1
  const effectiveRestaurantId = multiStore && storeId !== 'group' ? storeId : null

  const matrixQ = useQuery({
    queryKey: ['an', 'menu-matrix', from, to, net, days, effectiveRestaurantId, mergeChannels],
    queryFn: () =>
      an.getMenuMatrix({
        from,
        to,
        net,
        days,
        restaurantId: effectiveRestaurantId,
        mergeChannels,
      }),
    enabled: !!from,
  })

  const attachQ = useQuery({
    queryKey: ['an', 'menu-attach', from, to, net, days, effectiveRestaurantId],
    queryFn: () =>
      an.getMenuAttachAndPairs({
        from,
        to,
        net,
        days,
        restaurantId: effectiveRestaurantId,
      }),
    enabled: !!from,
  })

  const mData = matrixQ.data
  const aData = attachQ.data

  const ownStoreName = !multiStore
    ? (scope.restaurants[0]?.restaurant_name ?? scope.warehouses[0]?.warehouse_name ?? null)
    : null
  const activeStoreName =
    effectiveRestaurantId != null
      ? (scope.restaurants.find(r => r.fruitsys_restaurant_id === effectiveRestaurantId)?.restaurant_name ??
        mData?.restaurant_name ??
        null)
      : ownStoreName
  const scopeLabel = activeStoreName ?? L('groupTotal')
  const freshnessDate = mData?.latest_complete_date ?? scope.latest_complete_date ?? scope.max_date
  const sep = lang === 'zh' ? '：' : ': '
  const revColLabel = net ? L('mmColRevNet') : L('mmColRevGross')
  const taxTag = net ? L('net') : L('gross')
  const shortTax = net ? L('mmTaxNetShort') : L('mmTaxGrossShort')
  const showStoreBadge = multiStore && effectiveRestaurantId == null

  // Group-filtered matrix items
  const activeGroupSummary = useMemo(
    () => (mData?.groups ?? []).find(g => g.major_group === majorGroup) ?? null,
    [mData?.groups, majorGroup],
  )
  const groupMatrixItems = useMemo(
    () => (mData?.matrix_items ?? []).filter(i => i.major_group === majorGroup),
    [mData?.matrix_items, majorGroup],
  )
  const visibleMatrixItems = useMemo(
    () =>
      quadFilter === 'all'
        ? groupMatrixItems
        : groupMatrixItems.filter(i => i.quadrant === quadFilter),
    [groupMatrixItems, quadFilter],
  )
  const shownMatrixItems = showAllMatrix ? visibleMatrixItems : visibleMatrixItems.slice(0, 20)
  const matrixTotals = useMemo(() => sumMatrixRows(shownMatrixItems), [shownMatrixItems])
  const matrixAllTotals = useMemo(() => sumMatrixRows(visibleMatrixItems), [visibleMatrixItems])

  const isRelativeScatter = showStoreBadge && (activeGroupSummary?.store_medians?.length ?? 0) > 1
  const scatterLayout = useMemo(
    () =>
      computeScatterLayout(
        groupMatrixItems,
        activeGroupSummary?.median_qty ?? null,
        activeGroupSummary?.median_unit_margin ?? null,
        {
          width: 760,
          height: 370,
          maxLabels: 12,
          mode: isRelativeScatter ? 'relative' : 'raw',
        },
      ),
    [groupMatrixItems, activeGroupSummary?.median_qty, activeGroupSummary?.median_unit_margin, isRelativeScatter],
  )
  const minStoreComparable = mData?.thresholds.min_store_comparable ?? 8
  const attachRatioColLabel =
    attachBucket === 'drink'
      ? L('mmColMainRcDrink')
      : attachBucket === 'side'
        ? L('mmColMainRcSide')
        : L('mmColMainRcAddon')

  const openSingleDish = (item: an.MenuMatrixItem) => {
    setSelectedCluster([])
    setSelectedDish(item)
  }
  const openScatterPoint = (pt: ScatterPoint) => {
    const visiblePts =
      quadFilter === 'all'
        ? scatterLayout.points
        : scatterLayout.points.filter(p => p.item.quadrant === quadFilter)
    const cluster = findOverlappingPoints(visiblePts, pt, 14)
    setSelectedCluster(cluster.length > 1 ? cluster : [])
    setSelectedDish(pt.item)
  }

  // Filtered unverified items
  const filteredUnverified = useMemo(() => {
    const all = mData?.unverified_items ?? []
    return reasonFilter === 'all' ? all : all.filter(u => u.reason === reasonFilter)
  }, [mData?.unverified_items, reasonFilter])
  const visibleUnverified = showAllUnverified ? filteredUnverified : filteredUnverified.slice(0, 20)
  const unvVisibleTotals = useMemo(() => sumUnverifiedRows(visibleUnverified), [visibleUnverified])
  const unvAllTotals = useMemo(() => sumUnverifiedRows(filteredUnverified), [filteredUnverified])

  // Attach rows for selected channel
  const channelAttachRows = useMemo(
    () => filterAttachRowsByChannel(aData?.attach_rows ?? [], attachChannel),
    [aData?.attach_rows, attachChannel],
  )
  const hasAnyDelivery = useMemo(
    () => (aData?.attach_rows ?? []).some(r => r.channel === 'delivery' && r.total_receipts > 0),
    [aData?.attach_rows],
  )
  const sortedPairs = useMemo(
    () => sortCoPairs(aData?.top_pairs ?? [], pairSort),
    [aData?.top_pairs, pairSort],
  )

  const toggleMatrixExpand = (key: string) =>
    setExpandedMatrixKeys(prev => ({ ...prev, [key]: !prev[key] }))
  const toggleUnvExpand = (key: string) =>
    setExpandedUnvKeys(prev => ({ ...prev, [key]: !prev[key] }))

  const fmtSignedHuf = (v: number | null) => {
    if (v == null) return '—'
    const prefix = v > 0 ? '+' : ''
    return `${prefix}${huf(v, lang)}`
  }

  return (
    <section className="mm-section" aria-label={L('mmTitle')}>
      {/* ========================================================================================
          CARD 1: MENU 4-QUADRANT MATRIX
         ======================================================================================== */}
      <Card>
        <div className="hm-head">
          <div className="hm-title-block">
            <div className="hm-title-row">
              <b>{L('mmTitle')}</b>
              {freshnessDate && (
                <Badge tone="neutral" className="hm-fresh-badge">
                  <Clock size={12} aria-hidden />
                  <span>{L('hmFreshness').replace('{d}', fmtDate(freshnessDate))}</span>
                </Badge>
              )}
            </div>
            <p className="muted small hm-sub">{L('mmSub')}</p>
          </div>

          <div className="hm-scope-controls">
            {multiStore ? (
              <>
                <Segmented
                  size="sm"
                  value={storeId === 'group' ? 'group' : 'store'}
                  onChange={v =>
                    setStoreId(v === 'group' ? 'group' : (scope.restaurants[0]?.fruitsys_restaurant_id ?? 'group'))
                  }
                  options={[
                    { value: 'group', label: L('group') },
                    { value: 'store', label: L('byStore') },
                  ]}
                />
                {storeId !== 'group' && (
                  <Select
                    aria-label={L('store')}
                    value={String(storeId)}
                    onChange={e => setStoreId(Number(e.target.value))}
                  >
                    {scope.restaurants.map(r => (
                      <option key={r.fruitsys_restaurant_id} value={r.fruitsys_restaurant_id}>
                        {r.restaurant_name}
                      </option>
                    ))}
                  </Select>
                )}
              </>
            ) : activeStoreName ? (
              <Badge tone="info">{L('storeNote').replace('{s}', activeStoreName)}</Badge>
            ) : null}

            <Segmented
              size="sm"
              value={mergeChannels ? 'merge' : 'split'}
              onChange={v => setMergeChannels(v === 'merge')}
              options={[
                { value: 'merge', label: L('mmMergeChannels') },
                { value: 'split', label: L('mmSplitChannels') },
              ]}
            />
          </div>
        </div>

        {matrixQ.isPending ? (
          <Skeleton rows={6} />
        ) : !mData || mData.reconciliation.regular_receipts === 0 ? (
          <Empty title={L('empty')} />
        ) : (
          <>
            {/* Dynamic >30% unverified-cost warning banner (live computed, never hardcoded) */}
            {mData.unverified_summary.over_30_pct_warning && (
              <div className="mm-warn-banner" role="status">
                <AlertTriangle size={16} aria-hidden className="mm-warn-icon" />
                <span>
                  {L('mmOver30Banner')
                    .replace('{scope}', scopeLabel)
                    .replace('{pct}', formatNumber(mData.unverified_summary.total_unverified_share_pct, { maxDecimals: 1, minDecimals: 1, lang }))
                    .replace('{set}', formatNumber(mData.unverified_summary.set_menu_share_pct, { maxDecimals: 1, minDecimals: 1, lang }))
                    .replace('{oth}', formatNumber(mData.unverified_summary.other_unverified_share_pct, { maxDecimals: 1, minDecimals: 1, lang }))
                    .replace('{ver}', formatNumber(mData.unverified_summary.verified_share_pct, { maxDecimals: 1, minDecimals: 1, lang }))}
                </span>
              </div>
            )}

            {/* Major Group switcher (food & drinks separated) */}
            <div className="mm-group-bar">
              <Segmented
                size="sm"
                value={majorGroup}
                onChange={v => {
                  setMajorGroup(v as an.MenuMajorGroup)
                  setQuadFilter('all')
                  setShowAllMatrix(false)
                  setHoveredItem(null)
                }}
                options={(mData.groups ?? []).map(g => {
                  const lbl =
                    g.major_group === 'mains'
                      ? L('mmGroupMains')
                      : g.major_group === 'sides_desserts'
                        ? L('mmGroupSides')
                        : L('mmGroupDrinks')
                  return { value: g.major_group, label: `${lbl} (${g.verified_count})` }
                })}
              />
              <span className="muted small mm-tax-pill">{taxTag}</span>
            </div>

            {/* Store-scoped median split explanation + low-sample flags */}
            {activeGroupSummary && activeGroupSummary.verified_count > 0 && (
              <div className="note note-info gap-1 mm-rule-note mm-median-block">
                <Info size={15} aria-hidden style={{ flex: 'none', marginTop: 2 }} />
                <div className="mm-median-body">
                  <div>
                    {isRelativeScatter
                      ? L('mmMedianRuleGroup')
                      : L('mmMedianRule')
                          .replace('{q}', num(activeGroupSummary.median_qty ?? 0, 1, lang))
                          .replace('{m}', huf(activeGroupSummary.median_unit_margin ?? 0, lang))}
                    {' '}
                    <span className="muted">{L('mmCostMethodNote')}</span>
                  </div>
                  {activeGroupSummary.store_medians && activeGroupSummary.store_medians.length > 0 && (
                    <div className="mm-store-med-strip">
                      {activeGroupSummary.store_medians.map(sm => (
                        <span key={sm.restaurant_id} className="mm-store-med-chip">
                          <b>{sm.store_name}</b>
                          <span>
                            ≥ {num(sm.median_qty ?? 0, 0, lang)} · ≥ {huf(sm.median_unit_margin ?? 0, lang)}
                          </span>
                          {sm.low_sample && (
                            <Badge tone="warn" className="mm-mini-badge">
                              {L('mmStoreLowSampleNote').replace('{n}', String(minStoreComparable))} ({sm.comparable_count})
                            </Badge>
                          )}
                        </span>
                      ))}
                    </div>
                  )}
                </div>
              </div>
            )}

            {/* Quadrant filter chips with shape + count */}
            <div className="mm-quad-chips" role="group" aria-label={L('mmColQuad')}>
              <button
                type="button"
                className={`mm-qchip${quadFilter === 'all' ? ' on' : ''}`}
                onClick={() => setQuadFilter('all')}
              >
                <span className="mm-qchip-head">
                  <span>{L('mmQuadAll')}</span>
                  <b>{groupMatrixItems.length}</b>
                </span>
              </button>
              {QUADRANT_ORDER.map(q => {
                const cnt =
                  q === 'star'
                    ? (activeGroupSummary?.star_count ?? 0)
                    : q === 'plowhorse'
                      ? (activeGroupSummary?.plowhorse_count ?? 0)
                      : q === 'puzzle'
                        ? (activeGroupSummary?.puzzle_count ?? 0)
                        : q === 'dog'
                          ? (activeGroupSummary?.dog_count ?? 0)
                          : (activeGroupSummary?.insufficient_count ?? 0)
                return (
                  <button
                    key={q}
                    type="button"
                    className={`mm-qchip mm-q-${q}${quadFilter === q ? ' on' : ''}`}
                    onClick={() => setQuadFilter(prev => (prev === q ? 'all' : q))}
                  >
                    <span className="mm-qchip-head">
                      <span className={`mm-sym mm-sym-${q}`} aria-hidden>{QUADRANT_SYMBOL[q]}</span>
                      <span>{L(quadLabelKey(q))}</span>
                      <b>{cnt}</b>
                    </span>
                    <span className="mm-qchip-desc">{L(quadDescKey(q))}</span>
                  </button>
                )
              })}
            </div>

            {groupMatrixItems.length === 0 ? (
              <Empty title={L('empty')} />
            ) : (
              <>
                {/* Mobile toggle for optional scatter plot (mobile defaults to list-first) */}
                <div className="mm-mobile-scatter-toggle">
                  <Button
                    size="sm"
                    variant="secondary"
                    onClick={() => setShowScatterMobile(s => !s)}
                  >
                    {showScatterMobile ? L('mmHideScatterMobile') : L('mmShowScatterMobile')}
                  </Button>
                </div>

                {/* SVG Scatter Plot (always visible on desktop >= 720px; collapsible on mobile) */}
                <div className={`mm-scatter-wrap${showScatterMobile ? ' is-open-mobile' : ''}`}>
                  <div className="mm-scatter-head">
                    <span className="small muted">{L('mmScatterSizeNote')}</span>
                  </div>

                  {/* Live hover bar */}
                  <div className="hm-hover-bar mm-hover-bar" aria-live="polite">
                    {hoveredItem ? (
                      <div className="hm-hover-content">
                        <span className={`mm-sym mm-sym-${hoveredItem.quadrant}`} aria-hidden>
                          {QUADRANT_SYMBOL[hoveredItem.quadrant]}
                        </span>
                        <b>
                          <HuName text={hoveredItem.display_name} entityType="product" editable={false} />
                        </b>
                        {showStoreBadge && <Badge tone="neutral">{hoveredItem.store_name}</Badge>}
                        <span className="hm-nowrap">
                          {L('mmColQty')}{sep}<b>{num(hoveredItem.qty, 0, lang)}</b>
                        </span>
                        <span className="hm-nowrap">
                          {L('mmColUnitMargin')}{sep}<b>{huf(hoveredItem.unit_margin_net, lang)}</b>
                        </span>
                        <span className="hm-nowrap">
                          {revColLabel}{sep}<b>{huf(hoveredItem.revenue, lang)}</b>
                        </span>
                        <span className="hm-nowrap muted">
                          {L('mmColCostNet')}{sep}{huf(hoveredItem.unit_cost_net, lang)} ({formatNumber(hoveredItem.cost_ratio_list_pct, { maxDecimals: 1, lang })}%)
                        </span>
                        {hoveredClusterCount > 1 && (
                          <Badge tone="info" className="mm-mini-badge">
                            {L('mmClusterCount').replace('{n}', String(hoveredClusterCount))}
                          </Badge>
                        )}
                      </div>
                    ) : (
                      <span className="muted small">
                        {isRelativeScatter ? L('mmScatterTitleRelative') : L('mmScatterTitle')}
                      </span>
                    )}
                  </div>

                  <div className="mm-svg-box">
                    <svg
                      viewBox={`0 0 ${scatterLayout.width} ${scatterLayout.height}`}
                      className="mm-svg"
                      role="img"
                      aria-label={isRelativeScatter ? L('mmScatterTitleRelative') : L('mmScatterTitle')}
                    >
                      {/* Quadrant background tint */}
                      {scatterLayout.medianX != null && scatterLayout.medianY != null && (
                        <>
                          <rect
                            className="mm-bg-star"
                            x={scatterLayout.medianX}
                            y={scatterLayout.padTop}
                            width={scatterLayout.width - scatterLayout.padRight - scatterLayout.medianX}
                            height={scatterLayout.medianY - scatterLayout.padTop}
                          />
                          <rect
                            className="mm-bg-puzzle"
                            x={scatterLayout.padLeft}
                            y={scatterLayout.padTop}
                            width={scatterLayout.medianX - scatterLayout.padLeft}
                            height={scatterLayout.medianY - scatterLayout.padTop}
                          />
                          <rect
                            className="mm-bg-plowhorse"
                            x={scatterLayout.medianX}
                            y={scatterLayout.medianY}
                            width={scatterLayout.width - scatterLayout.padRight - scatterLayout.medianX}
                            height={scatterLayout.height - scatterLayout.padBottom - scatterLayout.medianY}
                          />
                          <rect
                            className="mm-bg-dog"
                            x={scatterLayout.padLeft}
                            y={scatterLayout.medianY}
                            width={scatterLayout.medianX - scatterLayout.padLeft}
                            height={scatterLayout.height - scatterLayout.padBottom - scatterLayout.medianY}
                          />
                        </>
                      )}

                      {/* Grid lines + axis ticks */}
                      {scatterLayout.xTicks.map((t, idx) => (
                        <g key={`x-${idx}`}>
                          <line
                            className="mm-grid-line"
                            x1={t.x}
                            y1={scatterLayout.padTop}
                            x2={t.x}
                            y2={scatterLayout.height - scatterLayout.padBottom}
                          />
                          <text
                            className="mm-axis-tick"
                            x={t.x}
                            y={scatterLayout.height - scatterLayout.padBottom + 16}
                            textAnchor="middle"
                          >
                            {isRelativeScatter
                              ? `${formatNumber(t.value, { maxDecimals: 1, lang })}×`
                              : num(t.value, 0, lang)}
                          </text>
                        </g>
                      ))}
                      {scatterLayout.yTicks.map((t, idx) => (
                        <g key={`y-${idx}`}>
                          <line
                            className="mm-grid-line"
                            x1={scatterLayout.padLeft}
                            y1={t.y}
                            x2={scatterLayout.width - scatterLayout.padRight}
                            y2={t.y}
                          />
                          <text
                            className="mm-axis-tick"
                            x={scatterLayout.padLeft - 8}
                            y={t.y + 4}
                            textAnchor="end"
                          >
                            {isRelativeScatter
                              ? `${formatNumber(t.value, { maxDecimals: 1, lang })}×`
                              : num(t.value, 0, lang)}
                          </text>
                        </g>
                      ))}

                      {/* Median crosshairs */}
                      {scatterLayout.medianX != null && (
                        <line
                          className="mm-median-line"
                          x1={scatterLayout.medianX}
                          y1={scatterLayout.padTop}
                          x2={scatterLayout.medianX}
                          y2={scatterLayout.height - scatterLayout.padBottom}
                        />
                      )}
                      {scatterLayout.medianY != null && (
                        <line
                          className="mm-median-line"
                          x1={scatterLayout.padLeft}
                          y1={scatterLayout.medianY}
                          x2={scatterLayout.width - scatterLayout.padRight}
                          y2={scatterLayout.medianY}
                        />
                      )}

                      {/* Corner quadrant watermarks */}
                      <text className="mm-corner-lbl" x={scatterLayout.width - scatterLayout.padRight - 6} y={scatterLayout.padTop + 14} textAnchor="end">
                        {QUADRANT_SYMBOL.star} {L('mmQuadStar')}
                      </text>
                      <text className="mm-corner-lbl" x={scatterLayout.padLeft + 6} y={scatterLayout.padTop + 14} textAnchor="start">
                        {QUADRANT_SYMBOL.puzzle} {L('mmQuadPuzzle')}
                      </text>
                      <text className="mm-corner-lbl" x={scatterLayout.width - scatterLayout.padRight - 6} y={scatterLayout.height - scatterLayout.padBottom - 6} textAnchor="end">
                        {QUADRANT_SYMBOL.plowhorse} {L('mmQuadPlowhorse')}
                      </text>
                      <text className="mm-corner-lbl" x={scatterLayout.padLeft + 6} y={scatterLayout.height - scatterLayout.padBottom - 6} textAnchor="start">
                        {QUADRANT_SYMBOL.dog} {L('mmQuadDog')}
                      </text>

                      {/* Axis titles */}
                      <text
                        className="mm-axis-title"
                        x={(scatterLayout.padLeft + scatterLayout.width - scatterLayout.padRight) / 2}
                        y={scatterLayout.height - 6}
                        textAnchor="middle"
                      >
                        {isRelativeScatter ? L('mmScatterAxisXRel') : L('mmScatterAxisX')}
                      </text>
                      <text
                        className="mm-axis-title"
                        x={16}
                        y={(scatterLayout.padTop + scatterLayout.height - scatterLayout.padBottom) / 2}
                        textAnchor="middle"
                        transform={`rotate(-90, 16, ${(scatterLayout.padTop + scatterLayout.height - scatterLayout.padBottom) / 2})`}
                      >
                        {isRelativeScatter ? L('mmScatterAxisYRel') : L('mmScatterAxisY')}
                      </text>

                      {/* Points (largest first so smaller overlapping dots render on top & stay clickable) */}
                      {scatterLayout.points.map(pt => {
                        const dimmed = quadFilter !== 'all' && pt.item.quadrant !== quadFilter
                        const isSel = selectedDish?.item_key === pt.item.item_key || hoveredItem?.item_key === pt.item.item_key
                        return (
                          <g
                            key={pt.item.item_key}
                            className={`mm-pt-group${dimmed ? ' is-dim' : ''}`}
                            onMouseEnter={() => {
                              setHoveredItem(pt.item)
                              const vis =
                                quadFilter === 'all'
                                  ? scatterLayout.points
                                  : scatterLayout.points.filter(p => p.item.quadrant === quadFilter)
                              setHoveredClusterCount(findOverlappingPoints(vis, pt, 14).length)
                            }}
                            onMouseLeave={() => {
                              setHoveredItem(null)
                              setHoveredClusterCount(1)
                            }}
                            onClick={() => openScatterPoint(pt)}
                          >
                            <ScatterMarker
                              quadrant={pt.item.quadrant}
                              cx={pt.cx}
                              cy={pt.cy}
                              r={pt.r}
                              selected={isSel}
                            />
                            {pt.showLabel && !dimmed && (
                              <text
                                className="mm-pt-label"
                                x={pt.labelX}
                                y={pt.labelY}
                                textAnchor="middle"
                              >
                                {pt.shortLabel}
                              </text>
                            )}
                          </g>
                        )
                      })}
                    </svg>
                  </div>
                </div>

                {/* Desktop Matrix Table (>= 720px) */}
                <div className="mm-desktop">
                  <div className="vg-inner-scroll">
                    <table className="table mm-table">
                      <thead>
                        <tr>
                          <th>{L('mmColDish')}</th>
                          <th>{L('mmColQuad')}</th>
                          <th className="num">{L('mmColQty')}</th>
                          <th className="num">{L('mmColDays')}</th>
                          <th className="num">{L('mmColAvgNet')}</th>
                          <th className="num">{L('mmColCostNet')}</th>
                          <th className="num">{L('mmColUnitMargin')}</th>
                          <th className="num">{revColLabel}</th>
                          <th className="num">{L('mmColTotalMargin')}</th>
                        </tr>
                      </thead>
                      <tbody>
                        {shownMatrixItems.map(it => {
                          const canExpand = it.variant_count > 1
                          const isOpen = !!expandedMatrixKeys[it.item_key]
                          return (
                            <>
                              <tr
                                key={it.item_key}
                                className={canExpand ? 'ps-expandable-row' : undefined}
                                onClick={() => (canExpand ? toggleMatrixExpand(it.item_key) : openSingleDish(it))}
                              >
                                <td>
                                  <div className="mm-dish-cell">
                                    {canExpand ? (
                                      <button
                                        type="button"
                                        className="ps-exp-btn"
                                        aria-expanded={isOpen}
                                        aria-label={L('mmDetailVariants')}
                                        onClick={e => {
                                          e.stopPropagation()
                                          toggleMatrixExpand(it.item_key)
                                        }}
                                      >
                                        {isOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                                      </button>
                                    ) : (
                                      <span className="mm-exp-spacer" />
                                    )}
                                    <div className="mm-dish-text">
                                      <span className="mm-dish-name">
                                        <HuName text={it.display_name} entityType="product" />
                                      </span>
                                      <div className="mm-dish-meta">
                                        {showStoreBadge && <span className="chip-loc">{it.store_name}</span>}
                                        {canExpand && (
                                          <span className="muted small">
                                            {it.variants.map(v => channelLabel(v.channel, L)).join(' / ')}
                                          </span>
                                        )}
                                        {it.has_channel_cost_spread && (
                                          <Badge tone="info" className="mm-mini-badge">{L('mmChannelSpreadTag')}</Badge>
                                        )}
                                      </div>
                                    </div>
                                  </div>
                                </td>
                                <td>
                                  <span className={`mm-qtag mm-q-${it.quadrant}`}>
                                    <span aria-hidden>{QUADRANT_SYMBOL[it.quadrant]}</span>
                                    <span>{L(quadLabelKey(it.quadrant))}</span>
                                  </span>
                                </td>
                                <td className="num ps-nowrap">{num(it.qty, 0, lang)}</td>
                                <td className="num ps-nowrap muted">{num(it.sold_days, 0, lang)}</td>
                                <td className="num ps-nowrap">{huf(it.avg_net_price, lang)}</td>
                                <td className="num ps-nowrap">{huf(it.unit_cost_net, lang)}</td>
                                <td className="num ps-nowrap">
                                  <b>{huf(it.unit_margin_net, lang)}</b>
                                  <div className="muted small">{formatNumber(it.margin_pct, { maxDecimals: 1, lang })}%</div>
                                </td>
                                <td className="num ps-nowrap"><b>{huf(it.revenue, lang)}</b></td>
                                <td className="num ps-nowrap">{huf(it.total_margin_net, lang)}</td>
                              </tr>
                              {canExpand && isOpen && (
                                <tr key={`${it.item_key}-bd`} className="ps-bd-row">
                                  <td colSpan={9}>
                                    <div className="ps-bd-wrap">
                                      <table className="table ps-bd-table">
                                        <thead>
                                          <tr>
                                            <th>{L('mmDetailVariants')}</th>
                                            <th className="num">{L('mmColQty')}</th>
                                            <th className="num">{L('mmColListNet')}</th>
                                            <th className="num">{L('mmColCostNet')}</th>
                                            <th className="num">{L('mmColUnitMargin')}</th>
                                            <th className="num">{revColLabel}</th>
                                          </tr>
                                        </thead>
                                        <tbody>
                                          {it.variants.map((v, vi) => (
                                            <tr key={vi}>
                                              <td>
                                                <Badge tone="neutral">{channelLabel(v.channel, L)}</Badge>{' '}
                                                <span className="small">{v.raw_item}</span>
                                              </td>
                                              <td className="num ps-nowrap">{num(v.qty, 0, lang)}</td>
                                              <td className="num ps-nowrap">{huf(v.list_net_price, lang)}</td>
                                              <td className="num ps-nowrap">{v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : '—'}</td>
                                              <td className="num ps-nowrap">{v.unit_margin_net != null ? huf(v.unit_margin_net, lang) : '—'}</td>
                                              <td className="num ps-nowrap"><b>{huf(v.revenue, lang)}</b></td>
                                            </tr>
                                          ))}
                                        </tbody>
                                      </table>
                                    </div>
                                  </td>
                                </tr>
                              )}
                            </>
                          )
                        })}
                      </tbody>
                      <tfoot>
                        <tr className="hm-meal-total-row">
                          <td colSpan={2}>
                            <b>
                              {L('mmTotalRow').replace('{n}', String(shownMatrixItems.length))}
                              {!showAllMatrix && visibleMatrixItems.length > shownMatrixItems.length
                                ? ` / ${visibleMatrixItems.length}`
                                : ''}
                            </b>
                          </td>
                          <td className="num ps-nowrap"><b>{num(matrixTotals.qty, 0, lang)}</b></td>
                          <td className="num">—</td>
                          <td className="num">—</td>
                          <td className="num">—</td>
                          <td className="num">—</td>
                          <td className="num ps-nowrap"><b>{huf(matrixTotals.revenue, lang)}</b></td>
                          <td className="num ps-nowrap"><b>{huf(matrixTotals.totalMarginNet, lang)}</b></td>
                        </tr>
                      </tfoot>
                    </table>
                  </div>
                </div>

                {/* Mobile List-First Cards (< 720px, zero page horizontal scroll) */}
                <div className="mm-mobile">
                  {shownMatrixItems.map(it => {
                    const canExpand = it.variant_count > 1
                    const isOpen = !!expandedMatrixKeys[it.item_key]
                    return (
                      <div key={it.item_key} className="mm-card">
                        <div className="mm-card-top">
                          <div className="mm-card-title">
                            <span className={`mm-qtag mm-q-${it.quadrant}`}>
                              <span aria-hidden>{QUADRANT_SYMBOL[it.quadrant]}</span>
                              <span>{L(quadLabelKey(it.quadrant))}</span>
                            </span>
                            {showStoreBadge && <span className="chip-loc">{it.store_name}</span>}
                          </div>
                          <b className="ps-nowrap mm-card-rev">{huf(it.revenue, lang)}</b>
                        </div>
                        <div className="mm-card-name">
                          <HuName text={it.display_name} entityType="product" />
                        </div>
                        <div className="mm-card-grid">
                          <div className="mm-kv">
                            <span className="muted small">{L('mmColQty')}</span>
                            <b className="ps-nowrap">{num(it.qty, 0, lang)} · {L('hmDaysUnit').replace('{n}', String(it.sold_days))}</b>
                          </div>
                          <div className="mm-kv">
                            <span className="muted small">{L('mmColUnitMargin')}</span>
                            <b className="ps-nowrap">{huf(it.unit_margin_net, lang)} ({formatNumber(it.margin_pct, { maxDecimals: 1, lang })}%)</b>
                          </div>
                          <div className="mm-kv">
                            <span className="muted small">{L('mmColAvgNet')} / {L('mmColCostNet')}</span>
                            <span className="ps-nowrap small">{huf(it.avg_net_price, lang)} / {huf(it.unit_cost_net, lang)}</span>
                          </div>
                          <div className="mm-kv">
                            <span className="muted small">{L('mmColTotalMargin')}</span>
                            <b className="ps-nowrap">{huf(it.total_margin_net, lang)}</b>
                          </div>
                        </div>
                        {canExpand && (
                          <div className="ps-mobile-bd-bar">
                            <button
                              type="button"
                              className="link-btn small ps-mobile-bd-btn"
                              onClick={() => toggleMatrixExpand(it.item_key)}
                            >
                              {isOpen ? <ChevronDown size={13} /> : <ChevronRight size={13} />}
                              <span>{L('mmDetailVariants')} ({it.variant_count})</span>
                            </button>
                            {isOpen && (
                              <div className="ps-mobile-bd">
                                {it.variants.map((v, vi) => (
                                  <div key={vi} className="ps-mobile-bd-item">
                                    <div className="ps-mobile-bd-top">
                                      <span>{channelLabel(v.channel, L)} · {num(v.qty, 0, lang)}</span>
                                      <b className="ps-nowrap">{huf(v.revenue, lang)}</b>
                                    </div>
                                    <div className="ps-mobile-bd-sub small">
                                      <span>{L('mmColCostNet')}: {v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : '—'}</span>
                                      <span>{L('mmColUnitMargin')}: {v.unit_margin_net != null ? huf(v.unit_margin_net, lang) : '—'}</span>
                                    </div>
                                  </div>
                                ))}
                              </div>
                            )}
                          </div>
                        )}
                      </div>
                    )
                  })}
                  <div className="mm-card mm-card-total">
                    <div className="mm-card-top">
                      <b>{L('mmTotalRow').replace('{n}', String(visibleMatrixItems.length))}</b>
                      <b className="ps-nowrap">{huf(matrixAllTotals.revenue, lang)}</b>
                    </div>
                    <div className="mm-card-grid">
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColQty')}</span>
                        <b className="ps-nowrap">{num(matrixAllTotals.qty, 0, lang)}</b>
                      </div>
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColTotalMargin')}</span>
                        <b className="ps-nowrap">{huf(matrixAllTotals.totalMarginNet, lang)}</b>
                      </div>
                    </div>
                  </div>
                </div>

                {visibleMatrixItems.length > 20 && (
                  <div className="center" style={{ marginTop: 10 }}>
                    <Button size="sm" variant="secondary" onClick={() => setShowAllMatrix(s => !s)}>
                      {showAllMatrix
                        ? L('mmUnvShowLess')
                        : L('mmUnvShowAll').replace('{n}', String(visibleMatrixItems.length))}
                    </Button>
                  </div>
                )}
              </>
            )}
          </>
        )}
      </Card>

      {/* ========================================================================================
          CARD 2: COST-TO-VERIFY AUDIT LIST + OVERVIEW RECONCILIATION
         ======================================================================================== */}
      {mData && (
        <Card className="mm-unv-card">
          <div className="hm-head">
            <div className="hm-title-block">
              <div className="hm-title-row">
                <AlertTriangle size={16} className="mm-warn-icon" aria-hidden />
                <b>{L('mmUnvTitle')}</b>
                <Badge tone={mData.unverified_summary.over_30_pct_warning ? 'bad' : 'warn'}>
                  {formatNumber(mData.unverified_summary.total_unverified_share_pct, { maxDecimals: 1, minDecimals: 1, lang })}%
                  {' · '}{mData.unverified_summary.total_unverified_count}
                </Badge>
              </div>
              <p className="muted small hm-sub">{L('mmUnvSub')}</p>
            </div>
          </div>

          {/* Top split summary: Total Unverified = Set Menus + Other Cost Issues */}
          <div className="stats mm-unv-stats">
            <Stat
              tone={mData.unverified_summary.over_30_pct_warning ? 'bad' : 'warn'}
              value={
                <span className="hm-nowrap">
                  {formatNumber(mData.unverified_summary.total_unverified_share_pct, { maxDecimals: 1, minDecimals: 1, lang })}%
                </span>
              }
              label={`${L('mmUnvTotalShare')} · ${huf(mData.unverified_summary.total_unverified_revenue, lang)} (${taxTag})`}
            />
            <Stat
              value={
                <span className="hm-nowrap">
                  {formatNumber(mData.unverified_summary.set_menu_share_pct, { maxDecimals: 1, minDecimals: 1, lang })}%
                </span>
              }
              label={`${L('mmUnvSetShare')} · ${huf(mData.unverified_summary.set_menu_revenue, lang)} (${mData.unverified_summary.set_menu_count})`}
            />
            <Stat
              tone="warn"
              value={
                <span className="hm-nowrap">
                  {formatNumber(mData.unverified_summary.other_unverified_share_pct, { maxDecimals: 1, minDecimals: 1, lang })}%
                </span>
              }
              label={`${L('mmUnvOtherShare')} · ${huf(mData.unverified_summary.other_unverified_revenue, lang)} (${mData.unverified_summary.other_unverified_count})`}
            />
            <Stat
              tone="ok"
              value={
                <span className="hm-nowrap">
                  {formatNumber(mData.unverified_summary.verified_share_pct, { maxDecimals: 1, minDecimals: 1, lang })}%
                </span>
              }
              label={`${L('mmUnvVerifiedShare')} · ${huf(mData.unverified_summary.verified_revenue, lang)} (${mData.unverified_summary.verified_count})`}
            />
          </div>

          {mData.unverified_summary.set_menu_count > 0 && (
            <p className="note note-info gap-1 mm-rule-note">
              <Info size={15} aria-hidden />
              <span>{L('mmSetMenuNote')}</span>
            </p>
          )}

          {/* 6-reason filter pills */}
          <div className="mm-reason-pills" role="group" aria-label={L('mmColReason')}>
            <button
              type="button"
              className={`mm-rpill${reasonFilter === 'all' ? ' on' : ''}`}
              onClick={() => {
                setReasonFilter('all')
                setShowAllUnverified(false)
              }}
            >
              <span>{L('mmReasonAll')}</span>
              <b>{mData.unverified_summary.total_unverified_count}</b>
            </button>
            {REASON_ORDER.map(r => {
              const stat = mData.unverified_summary.by_reason.find(b => b.reason === r)
              const cnt = stat?.item_count ?? 0
              const pct = stat?.share_pct ?? 0
              if (cnt === 0) return null
              return (
                <button
                  key={r}
                  type="button"
                  className={`mm-rpill${reasonFilter === r ? ' on' : ''}`}
                  onClick={() => {
                    setReasonFilter(prev => (prev === r ? 'all' : r))
                    setShowAllUnverified(false)
                  }}
                >
                  <span>{L(reasonLabelKey(r))}</span>
                  <b>{cnt}</b>
                  <span className="muted small">({formatNumber(pct, { maxDecimals: 1, lang })}%)</span>
                </button>
              )
            })}
          </div>

          {filteredUnverified.length === 0 ? (
            <Empty title={L('empty')} />
          ) : (
            <>
              {/* Desktop Unverified Table */}
              <div className="mm-desktop">
                <div className="vg-inner-scroll">
                  <table className="table mm-table">
                    <thead>
                      <tr>
                        <th>{L('mmColDish')}</th>
                        <th>{L('mmColReason')}</th>
                        <th className="num">{L('mmColQty')}</th>
                        <th className="num">{revColLabel}</th>
                        <th className="num">{L('mmColShare')}</th>
                        <th className="num">{L('mmColListNet')}</th>
                        <th className="num">{L('mmColCostNet')}</th>
                        <th className="num">{L('mmColStatusMargin')}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {visibleUnverified.map(u => {
                        const canExpand = u.variant_count > 1
                        const isOpen = !!expandedUnvKeys[u.item_key]
                        return (
                          <>
                            <tr
                              key={u.item_key}
                              className={canExpand ? 'ps-expandable-row' : undefined}
                              onClick={() => canExpand && toggleUnvExpand(u.item_key)}
                            >
                              <td>
                                <div className="mm-dish-cell">
                                  {canExpand ? (
                                    <button
                                      type="button"
                                      className="ps-exp-btn"
                                      aria-expanded={isOpen}
                                      onClick={e => {
                                        e.stopPropagation()
                                        toggleUnvExpand(u.item_key)
                                      }}
                                    >
                                      {isOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                                    </button>
                                  ) : (
                                    <span className="mm-exp-spacer" />
                                  )}
                                  <div className="mm-dish-text">
                                    <span className="mm-dish-name">
                                      <HuName text={u.display_name} entityType="product" />
                                    </span>
                                    <div className="mm-dish-meta">
                                      {showStoreBadge && <span className="chip-loc">{u.store_name}</span>}
                                      {u.reason === 'channel_cost_mismatch' && (
                                        <span className="mm-chan-costs">
                                          {u.variants.map((v, vi) => (
                                            <span key={vi} className="mm-chan-cost-chip">
                                              {channelLabel(v.channel, L)}{sep}
                                              <b>{v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : L('mmReasonMissing')}</b>
                                            </span>
                                          ))}
                                        </span>
                                      )}
                                    </div>
                                  </div>
                                </div>
                              </td>
                              <td>
                                <Badge tone={reasonTone(u.reason)}>{L(reasonLabelKey(u.reason))}</Badge>
                              </td>
                              <td className="num ps-nowrap">{num(u.qty, 0, lang)}</td>
                              <td className="num ps-nowrap"><b>{huf(u.revenue, lang)}</b></td>
                              <td className="num ps-nowrap">{formatNumber(u.revenue_share_pct, { maxDecimals: 2, minDecimals: 2, lang })}%</td>
                              <td className="num ps-nowrap">{huf(u.list_net_price, lang)}</td>
                              <td className="num ps-nowrap">
                                {u.unit_cost_net != null ? (
                                  <>
                                    {huf(u.unit_cost_net, lang)}
                                    {u.cost_ratio_list_pct != null && (
                                      <div className="muted small">{formatNumber(u.cost_ratio_list_pct, { maxDecimals: 1, lang })}%</div>
                                    )}
                                  </>
                                ) : (
                                  <span className="muted">—</span>
                                )}
                              </td>
                              <td className="num ps-nowrap">
                                <span className="muted small">{L('mmMarginPending')}</span>
                              </td>
                            </tr>
                            {canExpand && isOpen && (
                              <tr key={`${u.item_key}-bd`} className="ps-bd-row">
                                <td colSpan={8}>
                                  <div className="ps-bd-wrap">
                                    <table className="table ps-bd-table">
                                      <thead>
                                        <tr>
                                          <th>{L('mmDetailVariants')}</th>
                                          <th className="num">{L('mmColQty')}</th>
                                          <th className="num">{L('mmColListNet')}</th>
                                          <th className="num">{L('mmColCostNet')}</th>
                                          <th className="num">{revColLabel}</th>
                                          <th>{L('mmColReason')}</th>
                                        </tr>
                                      </thead>
                                      <tbody>
                                        {u.variants.map((v, vi) => (
                                          <tr key={vi}>
                                            <td>
                                              <Badge tone="neutral">{channelLabel(v.channel, L)}</Badge>{' '}
                                              <span className="small">{v.raw_item}</span>
                                            </td>
                                            <td className="num ps-nowrap">{num(v.qty, 0, lang)}</td>
                                            <td className="num ps-nowrap">{huf(v.list_net_price, lang)}</td>
                                            <td className="num ps-nowrap">
                                              <b>{v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : '—'}</b>
                                              {v.cost_ratio_list_pct != null && (
                                                <span className="muted small"> ({formatNumber(v.cost_ratio_list_pct, { maxDecimals: 1, lang })}%)</span>
                                              )}
                                            </td>
                                            <td className="num ps-nowrap">{huf(v.revenue, lang)}</td>
                                            <td>
                                              {v.cost_status === 'ok' ? (
                                                <Badge tone="ok">OK</Badge>
                                              ) : (
                                                <Badge tone={reasonTone(v.cost_status)}>{L(reasonLabelKey(v.cost_status))}</Badge>
                                              )}
                                            </td>
                                          </tr>
                                        ))}
                                      </tbody>
                                    </table>
                                  </div>
                                </td>
                              </tr>
                            )}
                          </>
                        )
                      })}
                    </tbody>
                    <tfoot>
                      <tr className="hm-meal-total-row">
                        <td colSpan={2}>
                          <b>
                            {L('mmTotalRow').replace('{n}', String(visibleUnverified.length))}
                            {!showAllUnverified && filteredUnverified.length > visibleUnverified.length
                              ? ` / ${filteredUnverified.length}`
                              : ''}
                          </b>
                        </td>
                        <td className="num ps-nowrap"><b>{num(unvVisibleTotals.qty, 0, lang)}</b></td>
                        <td className="num ps-nowrap"><b>{huf(unvVisibleTotals.revenue, lang)}</b></td>
                        <td className="num ps-nowrap"><b>{formatNumber(unvVisibleTotals.revenueSharePct, { maxDecimals: 1, lang })}%</b></td>
                        <td colSpan={3} />
                      </tr>
                    </tfoot>
                  </table>
                </div>
              </div>

              {/* Mobile Unverified Cards */}
              <div className="mm-mobile">
                {visibleUnverified.map(u => (
                  <div key={u.item_key} className="mm-card">
                    <div className="mm-card-top">
                      <div className="mm-card-title">
                        <Badge tone={reasonTone(u.reason)}>{L(reasonLabelKey(u.reason))}</Badge>
                        {showStoreBadge && <span className="chip-loc">{u.store_name}</span>}
                      </div>
                      <b className="ps-nowrap mm-card-rev">{huf(u.revenue, lang)}</b>
                    </div>
                    <div className="mm-card-name">
                      <HuName text={u.display_name} entityType="product" />
                    </div>
                    <div className="mm-card-grid">
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColQty')} / {L('mmColShare')}</span>
                        <span className="ps-nowrap small">
                          {num(u.qty, 0, lang)} · <b>{formatNumber(u.revenue_share_pct, { maxDecimals: 2, lang })}%</b>
                        </span>
                      </div>
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColListNet')} / {L('mmColCostNet')}</span>
                        <span className="ps-nowrap small">
                          {huf(u.list_net_price, lang)} / {u.unit_cost_net != null ? huf(u.unit_cost_net, lang) : '—'}
                        </span>
                      </div>
                    </div>
                    {(u.reason === 'channel_cost_mismatch' || u.variant_count > 1) && (
                      <div className="mm-chan-costs-mobile">
                        {u.variants.map((v, vi) => (
                          <span key={vi} className="mm-chan-cost-chip">
                            {channelLabel(v.channel, L)}{sep}
                            <b>{v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : L('mmReasonMissing')}</b>
                          </span>
                        ))}
                      </div>
                    )}
                  </div>
                ))}
                <div className="mm-card mm-card-total">
                  <div className="mm-card-top">
                    <b>{L('mmTotalRow').replace('{n}', String(filteredUnverified.length))}</b>
                    <b className="ps-nowrap">{huf(unvAllTotals.revenue, lang)}</b>
                  </div>
                  <div className="small muted">
                    {L('mmColShare')}{sep}{formatNumber(unvAllTotals.revenueSharePct, { maxDecimals: 1, lang })}%
                  </div>
                </div>
              </div>

              {filteredUnverified.length > 20 && (
                <div className="center" style={{ marginTop: 10 }}>
                  <Button
                    size="sm"
                    variant="secondary"
                    onClick={() => setShowAllUnverified(s => !s)}
                  >
                    {showAllUnverified
                      ? L('mmUnvShowLess')
                      : L('mmUnvShowAll').replace('{n}', String(filteredUnverified.length))}
                  </Button>
                </div>
              )}
            </>
          )}

          {/* Collapsible Overview Reconciliation Waterfall */}
          <div className="mm-recon-wrap">
            <button
              type="button"
              className="link-btn small mm-recon-toggle"
              onClick={() => setShowRecon(s => !s)}
            >
              <Layers size={14} aria-hidden />
              <span>{showRecon ? L('mmReconToggleHide') : L('mmReconToggleShow')}</span>
              {showRecon ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
            </button>

            {showRecon && (
              <div className="mm-recon-box">
                <p className="muted small" style={{ margin: '0 0 8px' }}>
                  {L('mmReconDiscountNote')
                    .replace('{raw}', huf(mData.reconciliation.raw_dish_gross_before_discount, lang))
                    .replace('{disc}', huf(mData.reconciliation.allocated_dish_discount, lang))}
                </p>
                <table className="table mm-recon-table">
                  <tbody>
                    <tr>
                      <td><b>{L('mmReconOverview').replace('{n}', num(mData.reconciliation.overview_receipts, 0, lang))}</b> ({taxTag})</td>
                      <td className="num ps-nowrap"><b>{huf(mData.reconciliation.overview_total, lang)}</b></td>
                    </tr>
                    <tr>
                      <td className="muted">{L('mmReconInternal').replace('{n}', num(mData.reconciliation.internal_receipts, 0, lang))}</td>
                      <td className="num ps-nowrap muted">−{huf(mData.reconciliation.internal_tabs, lang)}</td>
                    </tr>
                    <tr className="hm-meal-total-row">
                      <td><b>{L('mmReconRegular').replace('{n}', num(mData.reconciliation.regular_receipts, 0, lang))}</b></td>
                      <td className="num ps-nowrap"><b>{huf(mData.reconciliation.regular_total, lang)}</b></td>
                    </tr>
                    <tr>
                      <td>{L('mmReconVerifiedDishes')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.verified_dishes, lang)}</td>
                    </tr>
                    <tr>
                      <td>{L('mmReconUnverifiedDishes')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.unverified_dishes, lang)}</td>
                    </tr>
                    <tr>
                      <td>{L('mmReconServiceFee')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.service_fee, lang)}</td>
                    </tr>
                    <tr>
                      <td>{L('mmReconPosTips')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.pos_tips, lang)}</td>
                    </tr>
                    <tr>
                      <td>{L('mmReconPackaging')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.packaging_deposit, lang)}</td>
                    </tr>
                    <tr>
                      <td>{L('mmReconMerch')}</td>
                      <td className="num ps-nowrap">{huf(mData.reconciliation.merch_voucher_other, lang)}</td>
                    </tr>
                    {mData.reconciliation.unallocated_discount !== 0 && (
                      <tr>
                        <td>{L('mmReconUnallocDisc')}</td>
                        <td className="num ps-nowrap">{huf(mData.reconciliation.unallocated_discount, lang)}</td>
                      </tr>
                    )}
                    <tr>
                      <td className="muted">{L('mmReconRounding')}</td>
                      <td className="num ps-nowrap muted">{huf(mData.reconciliation.rounding_and_unparsed, lang)}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </Card>
      )}

      {/* ========================================================================================
          CARD 3: DRINK / SIDE / ADD-ON ATTACH RATE BY STORE & CHANNEL
         ======================================================================================== */}
      <Card>
        <div className="hm-head">
          <div className="hm-title-block">
            <div className="hm-title-row">
              <Sparkles size={16} aria-hidden />
              <b>{L('mmAttachTitle')}</b>
            </div>
            <p className="muted small hm-sub">{L('mmAttachSub')}</p>
          </div>
          <div className="hm-scope-controls">
            <Segmented
              size="sm"
              value={attachChannel}
              onChange={v => setAttachChannel(v as 'dine_in' | 'delivery')}
              options={[
                { value: 'dine_in', label: L('mmAttachDineIn') },
                { value: 'delivery', label: L('mmAttachDelivery') },
              ]}
            />
          </div>
        </div>

        <div className="mm-attach-toolbar">
          <Segmented
            size="sm"
            value={attachBucket}
            onChange={v => setAttachBucket(v as AttachBucketKey)}
            options={[
              { value: 'drink', label: L('mmAttachDrink') },
              { value: 'side', label: L('mmAttachSide') },
              { value: 'addon', label: L('mmAttachAddon') },
            ]}
          />
          <span className="muted small mm-tax-pill">{taxTag}</span>
        </div>

        <p className="note note-warn gap-1 mm-rule-note">
          <Info size={15} aria-hidden />
          <span>{L('mmAttachGuestCaveat')}</span>
        </p>

        {attachQ.isPending ? (
          <Skeleton rows={4} />
        ) : attachChannel === 'delivery' && (!hasAnyDelivery || channelAttachRows.length === 0) ? (
          <Empty title={L('mmNoDeliveryData')} />
        ) : channelAttachRows.length === 0 ? (
          <Empty title={L('empty')} />
        ) : (
          <>
            {/* Desktop Attach Table */}
            <div className="mm-desktop">
              <div className="vg-inner-scroll">
                <table className="table mm-table">
                  <thead>
                    <tr>
                      <th>{L('mmColStore')}</th>
                      <th className="num">{attachRatioColLabel}</th>
                      <th>{L('mmColAttachRate')}</th>
                      <th className="num">{L('mmColCheckWith')} ({shortTax})</th>
                      <th className="num">{L('mmColCheckWithout')} ({shortTax})</th>
                      <th className="num">{L('mmColCheckDiff')}</th>
                      <th className="num">{L('mmColPerGuestWith')} / {L('mmColPerGuestWithout')}</th>
                      <th className="num">{L('mmColAvgGuests')}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {channelAttachRows.map((row, idx) => {
                      const b = row[attachBucket]
                      const barW = attachBarWidthPct(b.attach_rate_pct, row.low_sample)
                      return (
                        <tr key={`${row.restaurant_id ?? 'grp'}-${idx}`} className={row.is_group ? 'hm-meal-total-row' : undefined}>
                          <td>
                            <b>{row.is_group ? L('groupTotal') : row.store_name}</b>
                            {row.low_sample && <Badge tone="warn" className="mm-mini-badge mm-ml">{L('mmLowSampleTag')}</Badge>}
                          </td>
                          <td className="num ps-nowrap">
                            {num(b.attach_receipts, 0, lang)} / {num(row.main_receipts, 0, lang)}
                          </td>
                          <td className="mm-rate-cell">
                            <div className="mm-rate-top">
                              <b className="ps-nowrap">
                                {b.attach_rate_pct != null
                                  ? `${formatNumber(b.attach_rate_pct, { maxDecimals: 1, minDecimals: 1, lang })}%`
                                  : '—'}
                              </b>
                            </div>
                            <div className={`mm-rate-track${row.low_sample ? ' is-low-sample' : ''}`}>
                              {!row.low_sample && barW > 0 && (
                                <div className="mm-rate-fill" style={{ width: `${barW}%` }} />
                              )}
                            </div>
                          </td>
                          <td className="num ps-nowrap">{b.avg_check_with != null ? huf(b.avg_check_with, lang) : '—'}</td>
                          <td className="num ps-nowrap">{b.avg_check_without != null ? huf(b.avg_check_without, lang) : '—'}</td>
                          <td className="num ps-nowrap">
                            <b>{fmtSignedHuf(b.avg_check_diff)}</b>
                          </td>
                          <td className="num ps-nowrap">
                            {b.per_guest_with != null || b.per_guest_without != null ? (
                              <>
                                <span>{b.per_guest_with != null ? huf(b.per_guest_with, lang) : '—'}</span>
                                {' / '}
                                <span className="muted">{b.per_guest_without != null ? huf(b.per_guest_without, lang) : '—'}</span>
                                {b.per_guest_diff != null && (
                                  <div className="small muted">{fmtSignedHuf(b.per_guest_diff)}</div>
                                )}
                              </>
                            ) : '—'}
                          </td>
                          <td className="num ps-nowrap small muted">
                            {b.avg_guests_with != null || b.avg_guests_without != null
                              ? `${b.avg_guests_with != null ? formatNumber(b.avg_guests_with, { maxDecimals: 1, lang }) : '—'} / ${b.avg_guests_without != null ? formatNumber(b.avg_guests_without, { maxDecimals: 1, lang }) : '—'}`
                              : '—'}
                          </td>
                        </tr>
                      )
                    })}
                  </tbody>
                </table>
              </div>
            </div>

            {/* Mobile Attach Cards */}
            <div className="mm-mobile">
              {channelAttachRows.map((row, idx) => {
                const b = row[attachBucket]
                const barW = attachBarWidthPct(b.attach_rate_pct, row.low_sample)
                return (
                  <div key={`${row.restaurant_id ?? 'grp'}-${idx}`} className={`mm-card${row.is_group ? ' mm-card-total' : ''}`}>
                    <div className="mm-card-top">
                      <div className="mm-card-title">
                        <b>{row.is_group ? L('groupTotal') : row.store_name}</b>
                        {row.low_sample && <Badge tone="warn">{L('mmLowSampleTag')}</Badge>}
                      </div>
                      <b className="ps-nowrap mm-card-rev">
                        {b.attach_rate_pct != null
                          ? `${formatNumber(b.attach_rate_pct, { maxDecimals: 1, minDecimals: 1, lang })}%`
                          : '—'}
                      </b>
                    </div>
                    <div className={`mm-rate-track${row.low_sample ? ' is-low-sample' : ''}`}>
                      {!row.low_sample && barW > 0 && (
                        <div className="mm-rate-fill" style={{ width: `${barW}%` }} />
                      )}
                    </div>
                    <div className="small muted">
                      {attachRatioColLabel}{sep}{num(b.attach_receipts, 0, lang)} / {num(row.main_receipts, 0, lang)}
                    </div>
                    <div className="mm-card-grid">
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColCheckWith')} / {L('mmColCheckWithout')}</span>
                        <span className="ps-nowrap small">
                          <b>{b.avg_check_with != null ? huf(b.avg_check_with, lang) : '—'}</b> / {b.avg_check_without != null ? huf(b.avg_check_without, lang) : '—'}
                        </span>
                      </div>
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColCheckDiff')}</span>
                        <b className="ps-nowrap">{fmtSignedHuf(b.avg_check_diff)}</b>
                      </div>
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColPerGuestWith')} / {L('mmColPerGuestWithout')}</span>
                        <span className="ps-nowrap small">
                          {b.per_guest_with != null ? huf(b.per_guest_with, lang) : '—'} / {b.per_guest_without != null ? huf(b.per_guest_without, lang) : '—'}
                        </span>
                      </div>
                      <div className="mm-kv">
                        <span className="muted small">{L('mmColAvgGuests')}</span>
                        <span className="ps-nowrap small">
                          {b.avg_guests_with != null ? formatNumber(b.avg_guests_with, { maxDecimals: 1, lang }) : '—'}
                          {' / '}
                          {b.avg_guests_without != null ? formatNumber(b.avg_guests_without, { maxDecimals: 1, lang }) : '—'}
                        </span>
                      </div>
                    </div>
                  </div>
                )
              })}
            </div>
          </>
        )}

        {/* Transparent Category Definitions Footnote */}
        <div className="mm-defs-box">
          <b className="small">{L('mmAttachDefsTitle')}</b>
          <ul className="mm-defs-list small muted">
            <li>{L('mmAttachDefMains')}</li>
            <li>{L('mmAttachDefDrinks')}</li>
            <li>{L('mmAttachDefSides')}</li>
            <li>{L('mmAttachDefAddons')}</li>
          </ul>
        </div>
      </Card>

      {/* ========================================================================================
          CARD 4: TOP CO-OCCURRING DISH PAIRS
         ======================================================================================== */}
      <Card>
        <div className="hm-head">
          <div className="hm-title-block">
            <div className="hm-title-row">
              <Link2 size={16} aria-hidden />
              <b>{L('mmPairsTitle')}</b>
              {aData && (
                <Badge tone="neutral">
                  ≥ {aData.pairs_meta.min_co_receipts} · Lift ≥ {aData.pairs_meta.min_lift}×
                </Badge>
              )}
            </div>
            {aData && (
              <p className="muted small hm-sub">
                {L('mmPairsSub')
                  .replace('{min}', String(aData.pairs_meta.min_co_receipts))
                  .replace('{lift}', formatNumber(aData.pairs_meta.min_lift, { maxDecimals: 2, lang }))}
              </p>
            )}
          </div>
          <div className="hm-scope-controls">
            <Segmented
              size="sm"
              value={pairSort}
              onChange={v => setPairSort(v as PairSortKey)}
              options={[
                { value: 'co_receipts', label: L('mmPairsSortCount') },
                { value: 'lift', label: L('mmPairsSortLift') },
              ]}
            />
          </div>
        </div>

        {attachQ.isPending ? (
          <Skeleton rows={4} />
        ) : sortedPairs.length === 0 ? (
          <Empty title={L('mmPairsEmpty')} />
        ) : (
          <>
            <div className="mm-desktop">
              <div className="vg-inner-scroll">
                <table className="table mm-table">
                  <thead>
                    <tr>
                      <th>#</th>
                      <th>{L('mmColPair')}</th>
                      <th className="num">{L('mmColCoOrders')}</th>
                      <th className="num">{L('mmColSupport')}</th>
                      <th className="num">{L('mmColLift')}</th>
                      <th className="num">{L('mmColCondProb')}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {sortedPairs.map((p, idx) => (
                      <tr key={`${p.item_a}|${p.item_b}`}>
                        <td className="muted ps-nowrap">{idx + 1}</td>
                        <td>
                          <div className="mm-pair-cell">
                            <span className="mm-pair-names">
                              <b><HuName text={p.item_a} entityType="product" /></b>
                              <span className="mm-pair-plus" aria-hidden>+</span>
                              <b><HuName text={p.item_b} entityType="product" /></b>
                            </span>
                            {showStoreBadge && p.stores.length > 0 && (
                              <span className="mm-pair-stores">
                                {p.stores.map(s => <span key={s} className="chip-loc">{s}</span>)}
                              </span>
                            )}
                          </div>
                        </td>
                        <td className="num ps-nowrap"><b>{num(p.co_receipts, 0, lang)}</b></td>
                        <td className="num ps-nowrap">{formatNumber(p.support_pct, { maxDecimals: 1, minDecimals: 1, lang })}%</td>
                        <td className="num ps-nowrap">
                          <Badge tone={p.lift >= 2.0 ? 'ok' : 'info'}>
                            {formatNumber(p.lift, { maxDecimals: 2, minDecimals: 2, lang })}×
                          </Badge>
                        </td>
                        <td className="num ps-nowrap small muted">
                          {formatNumber(p.conf_a_to_b_pct, { maxDecimals: 0, lang })}% / {formatNumber(p.conf_b_to_a_pct, { maxDecimals: 0, lang })}%
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>

            <div className="mm-mobile">
              {sortedPairs.map((p, idx) => (
                <div key={`${p.item_a}|${p.item_b}`} className="mm-card">
                  <div className="mm-card-top">
                    <span className="muted small">#{idx + 1}</span>
                    <div className="mm-card-title">
                      <Badge tone={p.lift >= 2.0 ? 'ok' : 'info'}>
                        Lift {formatNumber(p.lift, { maxDecimals: 2, minDecimals: 2, lang })}×
                      </Badge>
                      <b className="ps-nowrap">{num(p.co_receipts, 0, lang)}</b>
                    </div>
                  </div>
                  <div className="mm-pair-names-mobile">
                    <div><HuName text={p.item_a} entityType="product" /></div>
                    <div className="muted small">+ <HuName text={p.item_b} entityType="product" /></div>
                  </div>
                  <div className="mm-card-foot small muted">
                    <span>{L('mmColSupport')}: {formatNumber(p.support_pct, { maxDecimals: 1, lang })}%</span>
                    <span>A→B {formatNumber(p.conf_a_to_b_pct, { maxDecimals: 0, lang })}% · B→A {formatNumber(p.conf_b_to_a_pct, { maxDecimals: 0, lang })}%</span>
                    {showStoreBadge && p.stores.map(s => <span key={s} className="chip-loc">{s}</span>)}
                  </div>
                </div>
              ))}
            </div>
          </>
        )}
      </Card>

      {/* ========================================================================================
          DISH DETAIL SHEET (opened by clicking any scatter point or single-variant row)
         ======================================================================================== */}
      <Sheet
        open={selectedDish != null}
        onClose={() => {
          setSelectedDish(null)
          setSelectedCluster([])
        }}
        title={selectedDish ? selectedDish.display_name : L('mmDetailTitle')}
      >
        {selectedDish && (
          <div className="hm-sheet-body">
            {selectedCluster.length > 1 && (
              <div className="mm-cluster-bar">
                <div className="small muted">
                  {L('mmClusterLabel').replace('{n}', String(selectedCluster.length))}
                </div>
                <div className="mm-cluster-chips">
                  {selectedCluster.map(c => (
                    <button
                      key={c.item_key}
                      type="button"
                      className={`mm-rpill${c.item_key === selectedDish.item_key ? ' on' : ''}`}
                      onClick={() => setSelectedDish(c)}
                    >
                      <span className={`mm-sym mm-sym-${c.quadrant}`} aria-hidden>
                        {QUADRANT_SYMBOL[c.quadrant]}
                      </span>
                      <HuName text={c.display_name} entityType="product" editable={false} />
                      {showStoreBadge && <span className="muted small">({c.store_name})</span>}
                    </button>
                  ))}
                </div>
              </div>
            )}
            <div className="hm-sheet-meta">
              <span className={`mm-qtag mm-q-${selectedDish.quadrant}`}>
                <span aria-hidden>{QUADRANT_SYMBOL[selectedDish.quadrant]}</span>
                <span>{L(quadLabelKey(selectedDish.quadrant))}</span>
              </span>
              <Badge tone="neutral">{selectedDish.store_name}</Badge>
              <Badge tone="neutral">{L('mmColDays')}: {num(selectedDish.sold_days, 0, lang)}</Badge>
              {selectedDish.store_low_sample && (
                <Badge tone="warn">
                  {L('mmStoreLowSampleNote').replace('{n}', String(minStoreComparable))}
                </Badge>
              )}
            </div>
            {selectedDish.store_median_qty != null && selectedDish.store_median_unit_margin != null && (
              <div className="small muted">
                {L('mmStoreMedianRef')
                  .replace('{q}', num(selectedDish.store_median_qty, 0, lang))
                  .replace('{m}', huf(selectedDish.store_median_unit_margin, lang))}
                {selectedDish.rel_qty != null && selectedDish.rel_unit_margin != null
                  ? ` (${formatNumber(selectedDish.rel_qty, { maxDecimals: 2, lang })}× · ${formatNumber(selectedDish.rel_unit_margin, { maxDecimals: 2, lang })}×)`
                  : ''}
              </div>
            )}
            <div className="hm-sheet-grid">
              <div className="hm-sheet-box">
                <div className="hm-sheet-row">
                  <span className="muted">{L('mmColQty')}</span>
                  <b>{num(selectedDish.qty, 0, lang)}</b>
                </div>
                <div className="hm-sheet-row">
                  <span className="muted">{revColLabel}</span>
                  <b>{huf(selectedDish.revenue, lang)}</b>
                </div>
                <div className="hm-sheet-row">
                  <span className="muted">{L('mmColTotalMargin')}</span>
                  <b>{huf(selectedDish.total_margin_net, lang)}</b>
                </div>
              </div>
              <div className="hm-sheet-box">
                <div className="hm-sheet-row">
                  <span className="muted">{L('mmColAvgNet')}</span>
                  <b>{huf(selectedDish.avg_net_price, lang)}</b>
                </div>
                <div className="hm-sheet-row">
                  <span className="muted">{L('mmColCostNet')}</span>
                  <b>{huf(selectedDish.unit_cost_net, lang)} ({formatNumber(selectedDish.cost_ratio_list_pct, { maxDecimals: 1, lang })}%)</b>
                </div>
                <div className="hm-sheet-row">
                  <span className="muted">{L('mmColUnitMargin')}</span>
                  <b>{huf(selectedDish.unit_margin_net, lang)} ({formatNumber(selectedDish.margin_pct, { maxDecimals: 1, lang })}%)</b>
                </div>
              </div>
            </div>
            {selectedDish.variants.length > 0 && (
              <div>
                <b className="small">{L('mmDetailVariants')}</b>
                <div className="ps-mobile-bd" style={{ marginTop: 6 }}>
                  {selectedDish.variants.map((v, vi) => (
                    <div key={vi} className="ps-mobile-bd-item">
                      <div className="ps-mobile-bd-top">
                        <span>{channelLabel(v.channel, L)} · {v.raw_item}</span>
                        <b className="ps-nowrap">{huf(v.revenue, lang)}</b>
                      </div>
                      <div className="ps-mobile-bd-sub small">
                        <span>{L('mmColQty')}: {num(v.qty, 0, lang)}</span>
                        <span>{L('mmColCostNet')}: {v.unit_cost_net != null ? huf(v.unit_cost_net, lang) : '—'}</span>
                        <span>{L('mmColUnitMargin')}: {v.unit_margin_net != null ? huf(v.unit_margin_net, lang) : '—'}</span>
                      </div>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </div>
        )}
      </Sheet>
    </section>
  )
}
