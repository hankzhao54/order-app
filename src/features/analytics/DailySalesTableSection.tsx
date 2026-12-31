import { Fragment, useEffect, useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import {
  AlertTriangle,
  ChevronDown,
  ChevronRight,
  Clock,
  Download,
  Info,
} from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtDate, fmtPct, huf, num } from '@/lib/format'
import * as an from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented, Select, Skeleton } from '@/ui/primitives'
import type { L } from './labels'
import {
  DEFAULT_VISIBLE_DAYS,
  PAGE_STEP_DAYS,
  buildDailySalesCsv,
  buildDailySalesCsvFilename,
  fillTemplate,
  formatDailyDate,
  formatWowDisplay,
  spansMultipleYears,
  statusLabelKey,
  triggerCsvDownload,
  type DailySalesCsvMode,
} from './dailySales'

function statusBadgeTone(status: an.DailySalesDayStatus): 'neutral' | 'warn' | 'info' {
  if (status === 'unclosed') return 'warn'
  if (status === 'closed') return 'neutral'
  return 'info'
}

export function DailySalesTableSection({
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
  const [expandedDates, setExpandedDates] = useState<Set<string>>(() => new Set())
  const [visibleCount, setVisibleCount] = useState<number>(DEFAULT_VISIBLE_DAYS)
  const [exportingMode, setExportingMode] = useState<DailySalesCsvMode | null>(null)
  const [exportError, setExportError] = useState<string | null>(null)

  const multiStore = scope.is_admin || scope.restaurants.length > 1
  const effectiveRestaurantId = multiStore && storeId !== 'group' ? storeId : null

  const q = useQuery({
    queryKey: ['an', 'daily-sales', from, to, net, days, effectiveRestaurantId],
    queryFn: () =>
      an.getDailySalesTable({
        from,
        to,
        net,
        days,
        restaurantId: effectiveRestaurantId,
        includeStores: true,
      }),
    enabled: !!from,
  })

  // Reset pagination & expanded rows when the date window or store scope changes.
  useEffect(() => {
    setVisibleCount(DEFAULT_VISIBLE_DAYS)
    setExpandedDates(new Set())
    setExportError(null)
  }, [from, to, days, effectiveRestaurantId])

  const data = q.data
  const isGroup = Boolean(data?.meta.is_group)
  const rows = data?.rows ?? []
  const visibleRows = useMemo(() => rows.slice(0, visibleCount), [rows, visibleCount])
  const includeYear = useMemo(
    () => spansMultipleYears(data?.from ?? from, data?.to ?? to),
    [data?.from, data?.to, from, to],
  )

  const ownStoreName = !multiStore
    ? (scope.restaurants[0]?.restaurant_name ?? scope.warehouses[0]?.warehouse_name ?? null)
    : null
  const activeStoreName = effectiveRestaurantId != null
    ? (scope.restaurants.find(r => r.fruitsys_restaurant_id === effectiveRestaurantId)?.restaurant_name ?? data?.meta.restaurant_name ?? null)
    : ownStoreName

  const freshnessDate = data?.latest_complete_date ?? scope.latest_complete_date ?? scope.max_date
  const taxTag = net ? L('dsTaxNetShort') : L('dsTaxGrossShort')
  const grossTag = L('dsTaxGrossShort')

  const toggleExpand = (date: string) => {
    if (!isGroup) return
    setExpandedDates(prev => {
      const next = new Set(prev)
      if (next.has(date)) next.delete(date)
      else next.add(date)
      return next
    })
  }

  // Export ALWAYS calls the backend-controlled RPC for the entire filtered window
  // (never relying on UI pagination or client-side hiding).
  const handleExport = async (mode: DailySalesCsvMode) => {
    if (!from || exportingMode) return
    setExportingMode(mode)
    setExportError(null)
    try {
      const fresh = await an.getDailySalesTable({
        from,
        to,
        net,
        days,
        restaurantId: effectiveRestaurantId,
        includeStores: mode === 'with_stores',
      })
      const csv = buildDailySalesCsv(fresh, { mode, lang, L })
      const filename = buildDailySalesCsvFilename(fresh, mode)
      triggerCsvDownload(filename, csv)
    } catch {
      setExportError(L('dsExportError'))
    } finally {
      setExportingMode(null)
    }
  }

  const renderWow = (
    wowPct: number | null,
    mismatch: boolean,
    curStores?: number,
    prevStores?: number,
    totalStores?: number,
  ) => {
    const w = formatWowDisplay(wowPct, lang)
    if (w.dir === 'none') {
      return <span className="muted ds-nowrap">—</span>
    }
    const toneCls = mismatch
      ? 'is-mismatch'
      : w.dir === 'up'
        ? 'is-up'
        : w.dir === 'down'
          ? 'is-down'
          : 'is-flat'
    return (
      <div className="ds-wow-cell">
        <span className={`ds-wow-pill ${toneCls} ds-nowrap`}>{w.text}</span>
        {mismatch && (
          <span
            className="ds-mismatch-tag"
            title={fillTemplate(L('dsWowStoreMismatchDetail'), {
              cur: curStores ?? 0,
              prev: prevStores ?? 0,
              total: totalStores ?? 0,
            })}
          >
            <AlertTriangle size={11} aria-hidden />
            <span>
              {L('dsWowStoreMismatch')} ({curStores}/{totalStores} vs {prevStores}/{totalStores})
            </span>
          </span>
        )}
      </div>
    )
  }

  const renderStorno = (count: number | null, rate: number | null, isAvg = false) => {
    if (count == null && rate == null) return <span className="muted ds-nowrap">—</span>
    const cntStr = count != null ? num(count, isAvg ? 1 : 0, lang) : '—'
    const rateStr = rate != null ? fmtPct(rate, 2, lang) : '—'
    return (
      <span className="ds-storno-val ds-nowrap">
        <span>{cntStr}</span>
        <span className="muted small"> ({rateStr})</span>
      </span>
    )
  }

  const hasExcludedDays =
    (data?.meta.closed_days ?? 0) > 0 ||
    (data?.meta.unclosed_days ?? 0) > 0 ||
    (data?.meta.no_data_days ?? 0) > 0

  const colCount = 8

  return (
    <section className="ds-section" aria-label={L('dsTitle')}>
      <Card>
        <div className="ds-head">
          <div className="ds-title-block">
            <div className="ds-title-row">
              <b>{L('dsTitle')}</b>
              {freshnessDate && (
                <Badge tone="neutral" className="ds-fresh-badge">
                  <Clock size={12} aria-hidden />
                  <span>{fillTemplate(L('hmFreshness'), { d: fmtDate(freshnessDate) })}</span>
                </Badge>
              )}
            </div>
            <p className="muted small ds-sub">
              {(data ? isGroup : (multiStore && storeId === 'group')) ? L('dsSub') : L('dsSubSingle')}
            </p>
          </div>

          <div className="ds-controls">
            {multiStore ? (
              <div className="ds-scope-controls">
                <Segmented
                  size="sm"
                  value={storeId === 'group' ? 'group' : 'store'}
                  onChange={v =>
                    setStoreId(
                      v === 'group'
                        ? 'group'
                        : (scope.restaurants[0]?.fruitsys_restaurant_id ?? 'group'),
                    )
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
              </div>
            ) : activeStoreName ? (
              <Badge tone="info">{fillTemplate(L('storeNote'), { s: activeStoreName })}</Badge>
            ) : null}

            <div className="ds-export-controls">
              {isGroup ? (
                <>
                  <Button
                    size="sm"
                    variant="secondary"
                    icon={<Download size={14} aria-hidden />}
                    loading={exportingMode === 'summary'}
                    disabled={q.isPending || !data || rows.length === 0 || exportingMode !== null}
                    onClick={() => handleExport('summary')}
                  >
                    {exportingMode === 'summary' ? L('dsExporting') : L('dsExportSummary')}
                  </Button>
                  <Button
                    size="sm"
                    variant="secondary"
                    icon={<Download size={14} aria-hidden />}
                    loading={exportingMode === 'with_stores'}
                    disabled={q.isPending || !data || rows.length === 0 || exportingMode !== null}
                    onClick={() => handleExport('with_stores')}
                  >
                    {exportingMode === 'with_stores' ? L('dsExporting') : L('dsExportWithStores')}
                  </Button>
                </>
              ) : (
                <Button
                  size="sm"
                  variant="secondary"
                  icon={<Download size={14} aria-hidden />}
                  loading={exportingMode !== null}
                  disabled={q.isPending || !data || rows.length === 0 || exportingMode !== null}
                  onClick={() => handleExport('summary')}
                >
                  {exportingMode ? L('dsExporting') : L('dsExportCsv')}
                </Button>
              )}
            </div>
          </div>
        </div>

        {exportError && (
          <p className="note note-warn gap-1 ds-banner" role="alert">
            <AlertTriangle size={15} />
            <span>{exportError}</span>
          </p>
        )}

        {q.isPending ? (
          <Skeleton rows={8} />
        ) : !data || rows.length === 0 ? (
          <Empty title={L('empty')} />
        ) : (
          <>
            {data.meta.unclosed_days > 0 && (
              <p className="note note-warn gap-1 ds-banner">
                <AlertTriangle size={15} />
                <span>
                  {L('dsUnclosedBanner').replace('{n}', String(data.meta.unclosed_days))}
                </span>
              </p>
            )}

            {/* Explicit daily-average denominator & excluded-days summary bar */}
            <div className="ds-denom-bar">
              <Info size={14} aria-hidden />
              <span>
                <b>
                  {L('dsDailyAvgBar').replace('{n}', num(data.daily_avg.open_days, 0, lang))}
                </b>
                {hasExcludedDays && (
                  <>
                    {' · '}
                    <span className="muted">
                      {L('dsExcludedCounts')
                        .replace('{c}', String(data.meta.closed_days))
                        .replace('{u}', String(data.meta.unclosed_days))
                        .replace('{nd}', String(data.meta.no_data_days))}
                    </span>
                  </>
                )}
              </span>
            </div>

            {/* ================= DESKTOP TABLE ================= */}
            <div className="ds-desktop-only">
              <div className="ds-table-scroll" role="region" aria-label={L('dsTitle')}>
                <table className="table ds-table">
                  <thead>
                    <tr>
                      <th scope="col" className="ds-sticky ds-col-date">{L('dsColDate')}</th>
                      <th scope="col" className="num">
                        <span>{L('dsColRevenue')}</span>
                        <span className="ds-th-basis">({taxTag})</span>
                      </th>
                      <th scope="col" className="num">{L('dsColWow')}</th>
                      <th scope="col" className="num">{L('dsColReceipts')}</th>
                      <th scope="col" className="num">{L('dsColGuests')}</th>
                      <th scope="col" className="num">
                        <span>{L('dsColPerGuest')}</span>
                        <span className="ds-th-basis">({taxTag})</span>
                      </th>
                      <th scope="col" className="num">
                        <span>{L('dsColDiscount')}</span>
                        <span className="ds-th-basis">({grossTag})</span>
                      </th>
                      <th scope="col" className="num">{L('dsColStorno')}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {/* Period Totals row (entire filtered range) */}
                    <tr className="ds-row-summary ds-row-total">
                      <td className="ds-sticky">
                        <div className="ds-date-cell">
                          <b>{L('dsRowTotals')}</b>
                          <span className="muted small ds-nowrap">
                            {data.from} ~ {data.to}
                          </span>
                        </div>
                      </td>
                      <td className="num ds-nowrap"><b>{huf(data.totals.revenue, lang)}</b></td>
                      <td className="num muted ds-nowrap">—</td>
                      <td className="num ds-nowrap"><b>{num(data.totals.receipts, 0, lang)}</b></td>
                      <td className="num ds-nowrap"><b>{num(data.totals.guests, 0, lang)}</b></td>
                      <td className="num ds-nowrap">
                        <b>
                          {data.totals.rev_per_guest != null
                            ? huf(data.totals.rev_per_guest, lang)
                            : '—'}
                        </b>
                      </td>
                      <td className="num ds-nowrap"><b>{huf(data.totals.discount, lang)}</b></td>
                      <td className="num">
                        <b>{renderStorno(data.totals.storno_receipts, data.totals.storno_rate)}</b>
                      </td>
                    </tr>

                    {/* Daily Average row (complete open days only) */}
                    <tr className="ds-row-summary ds-row-avg">
                      <td className="ds-sticky">
                        <div className="ds-date-cell">
                          <b>{L('dsRowDailyAvg')}</b>
                          <span className="muted small">
                            {L('dsDailyAvgDenom').replace('{n}', num(data.daily_avg.open_days, 0, lang))}
                          </span>
                        </div>
                      </td>
                      <td className="num ds-nowrap">
                        <b>
                          {data.daily_avg.revenue != null
                            ? huf(data.daily_avg.revenue, lang)
                            : '—'}
                        </b>
                      </td>
                      <td className="num muted ds-nowrap">—</td>
                      <td className="num ds-nowrap">
                        {data.daily_avg.receipts != null
                          ? num(data.daily_avg.receipts, 1, lang)
                          : '—'}
                      </td>
                      <td className="num ds-nowrap">
                        {data.daily_avg.guests != null
                          ? num(data.daily_avg.guests, 1, lang)
                          : '—'}
                      </td>
                      <td className="num ds-nowrap">
                        {data.daily_avg.rev_per_guest != null
                          ? huf(data.daily_avg.rev_per_guest, lang)
                          : '—'}
                      </td>
                      <td className="num ds-nowrap">
                        {data.daily_avg.discount != null
                          ? huf(data.daily_avg.discount, lang)
                          : '—'}
                      </td>
                      <td className="num">
                        {renderStorno(data.daily_avg.storno_receipts, data.daily_avg.storno_rate, true)}
                      </td>
                    </tr>

                    {/* Daily rows (reverse chronological) */}
                    {visibleRows.map(row => {
                      const isExpanded = isGroup && expandedDates.has(row.business_date)
                      const isSpecial = row.status !== 'open'
                      const isPartialStores =
                        isGroup &&
                        row.status === 'open' &&
                        row.open_store_count < data.meta.store_count
                      return (
                        <Fragment key={row.business_date}>
                          <tr
                            className={`ds-day-row${isGroup ? ' is-expandable' : ''}${isExpanded ? ' is-expanded' : ''}${isSpecial ? ` is-${row.status}` : ''}`}
                            onClick={isGroup ? () => toggleExpand(row.business_date) : undefined}
                          >
                            <td className="ds-sticky">
                              <div className="ds-date-main">
                                {isGroup && (
                                  <button
                                    type="button"
                                    className="ds-exp-btn"
                                    aria-expanded={isExpanded}
                                    aria-label={
                                      isExpanded
                                        ? L('dsCollapseStores')
                                        : L('dsExpandStores').replace('{n}', String(row.stores.length || data.meta.store_count))
                                    }
                                    onClick={e => {
                                      e.stopPropagation()
                                      toggleExpand(row.business_date)
                                    }}
                                  >
                                    {isExpanded ? <ChevronDown size={15} /> : <ChevronRight size={15} />}
                                  </button>
                                )}
                                <div className="ds-date-text">
                                  <span className="ds-date-label ds-nowrap">
                                    {formatDailyDate(row.business_date, row.dow, lang, includeYear)}
                                  </span>
                                  {isSpecial && (
                                    <Badge
                                      tone={statusBadgeTone(row.status)}
                                      className="ds-status-badge"
                                    >
                                      {L(statusLabelKey(row.status))}
                                    </Badge>
                                  )}
                                  {isPartialStores && (
                                    <span className="ds-partial-tag">
                                      {L('dsPartialStoresTag')
                                        .replace('{o}', String(row.open_store_count))
                                        .replace('{t}', String(data.meta.store_count))}
                                    </span>
                                  )}
                                </div>
                              </div>
                            </td>
                            <td className="num ds-nowrap">
                              {row.revenue != null ? (
                                <b>{huf(row.revenue, lang)}</b>
                              ) : (
                                <span className="muted">—</span>
                              )}
                            </td>
                            <td className="num">
                              {renderWow(
                                row.wow_pct,
                                row.wow_store_mismatch,
                                row.open_store_count,
                                row.wow_prev_open_store_count,
                                data.meta.store_count,
                              )}
                            </td>
                            <td className="num ds-nowrap">
                              {row.receipts != null ? num(row.receipts, 0, lang) : <span className="muted">—</span>}
                            </td>
                            <td className="num ds-nowrap">
                              {row.guests != null ? num(row.guests, 0, lang) : <span className="muted">—</span>}
                            </td>
                            <td className="num ds-nowrap">
                              {row.rev_per_guest != null ? huf(row.rev_per_guest, lang) : <span className="muted">—</span>}
                            </td>
                            <td className="num ds-nowrap">
                              {row.discount != null ? huf(row.discount, lang) : <span className="muted">—</span>}
                            </td>
                            <td className="num">
                              {renderStorno(row.storno_receipts, row.storno_rate)}
                            </td>
                          </tr>

                          {/* Expanded 4-store sub-rows (Group view only) */}
                          {isExpanded &&
                            row.stores.map(st => (
                              <tr
                                key={`${row.business_date}:${st.restaurant_id}`}
                                className={`ds-store-row${st.status !== 'open' ? ` is-${st.status}` : ''}`}
                              >
                                <td className="ds-sticky ds-store-name-td">
                                  <div className="ds-store-indent">
                                    <span className="ds-store-dot" aria-hidden />
                                    <span className="ds-store-name">{st.restaurant_name}</span>
                                    {st.status !== 'open' && (
                                      <Badge
                                        tone={statusBadgeTone(st.status)}
                                        className="ds-status-badge"
                                      >
                                        {L(statusLabelKey(st.status))}
                                      </Badge>
                                    )}
                                  </div>
                                </td>
                                <td className="num ds-nowrap">
                                  {st.revenue != null ? huf(st.revenue, lang) : <span className="muted">—</span>}
                                </td>
                                <td className="num">
                                  {renderWow(st.wow_pct, false)}
                                </td>
                                <td className="num ds-nowrap">
                                  {st.receipts != null ? num(st.receipts, 0, lang) : <span className="muted">—</span>}
                                </td>
                                <td className="num ds-nowrap">
                                  {st.guests != null ? num(st.guests, 0, lang) : <span className="muted">—</span>}
                                </td>
                                <td className="num ds-nowrap">
                                  {st.rev_per_guest != null ? huf(st.rev_per_guest, lang) : <span className="muted">—</span>}
                                </td>
                                <td className="num ds-nowrap">
                                  {st.discount != null ? huf(st.discount, lang) : <span className="muted">—</span>}
                                </td>
                                <td className="num">
                                  {renderStorno(st.storno_receipts, st.storno_rate)}
                                </td>
                              </tr>
                            ))}
                        </Fragment>
                      )
                    })}

                    {visibleRows.length === 0 && (
                      <tr>
                        <td colSpan={colCount} className="muted center">{L('empty')}</td>
                      </tr>
                    )}
                  </tbody>
                </table>
              </div>
            </div>

            {/* ================= MOBILE ZERO-SCROLL CARDS (360 / 390px) ================= */}
            <div className="ds-mobile-only">
              {/* Totals & Daily Avg summary card */}
              <div className="ds-card-item ds-card-summary">
                <div className="ds-card-top">
                  <div>
                    <b>{L('dsRowTotals')}</b>
                    <div className="muted small ds-nowrap">{data.from} ~ {data.to}</div>
                  </div>
                  <div className="ds-card-rev-col">
                    <b className="ds-card-rev ds-nowrap">{huf(data.totals.revenue, lang)}</b>
                    <span className="muted small">({taxTag})</span>
                  </div>
                </div>
                <div className="ds-card-grid">
                  <div>
                    <span className="muted small">{L('dsColReceipts')}</span>
                    <b className="ds-nowrap">{num(data.totals.receipts, 0, lang)}</b>
                  </div>
                  <div>
                    <span className="muted small">{L('dsColGuests')}</span>
                    <b className="ds-nowrap">{num(data.totals.guests, 0, lang)}</b>
                  </div>
                  <div>
                    <span className="muted small">{L('dsColPerGuest')} ({taxTag})</span>
                    <b className="ds-nowrap">
                      {data.totals.rev_per_guest != null
                        ? huf(data.totals.rev_per_guest, lang)
                        : '—'}
                    </b>
                  </div>
                  <div>
                    <span className="muted small">{L('dsColDiscount')} ({grossTag})</span>
                    <b className="ds-nowrap">{huf(data.totals.discount, lang)}</b>
                  </div>
                  <div className="ds-card-span2">
                    <span className="muted small">{L('dsColStorno')}</span>
                    <b>{renderStorno(data.totals.storno_receipts, data.totals.storno_rate)}</b>
                  </div>
                </div>

                <div className="ds-card-avg-divider">
                  <div className="ds-card-top">
                    <div>
                      <b>{L('dsRowDailyAvg')}</b>
                      <div className="muted small">
                        {L('dsDailyAvgDenom').replace('{n}', num(data.daily_avg.open_days, 0, lang))}
                      </div>
                    </div>
                    <div className="ds-card-rev-col">
                      <b className="ds-nowrap">
                        {data.daily_avg.revenue != null
                          ? huf(data.daily_avg.revenue, lang)
                          : '—'}
                      </b>
                      <span className="muted small">({taxTag})</span>
                    </div>
                  </div>
                  <div className="ds-card-grid">
                    <div>
                      <span className="muted small">{L('dsColReceipts')}</span>
                      <span className="ds-nowrap">
                        {data.daily_avg.receipts != null ? num(data.daily_avg.receipts, 1, lang) : '—'}
                      </span>
                    </div>
                    <div>
                      <span className="muted small">{L('dsColGuests')}</span>
                      <span className="ds-nowrap">
                        {data.daily_avg.guests != null ? num(data.daily_avg.guests, 1, lang) : '—'}
                      </span>
                    </div>
                    <div>
                      <span className="muted small">{L('dsColPerGuest')} ({taxTag})</span>
                      <span className="ds-nowrap">
                        {data.daily_avg.rev_per_guest != null
                          ? huf(data.daily_avg.rev_per_guest, lang)
                          : '—'}
                      </span>
                    </div>
                    <div>
                      <span className="muted small">{L('dsColDiscount')} ({grossTag})</span>
                      <span className="ds-nowrap">
                        {data.daily_avg.discount != null ? huf(data.daily_avg.discount, lang) : '—'}
                      </span>
                    </div>
                    <div className="ds-card-span2">
                      <span className="muted small">{L('dsColStorno')}</span>
                      <span>
                        {renderStorno(data.daily_avg.storno_receipts, data.daily_avg.storno_rate, true)}
                      </span>
                    </div>
                  </div>
                </div>
              </div>

              {/* Per-day mobile cards */}
              {visibleRows.map(row => {
                const isExpanded = isGroup && expandedDates.has(row.business_date)
                const isSpecial = row.status !== 'open'
                const hasMetrics = row.revenue != null
                const isPartialStores =
                  isGroup &&
                  row.status === 'open' &&
                  row.open_store_count < data.meta.store_count
                return (
                  <div
                    key={row.business_date}
                    className={`ds-card-item${isSpecial ? ` is-${row.status}` : ''}`}
                  >
                    <div className="ds-card-top">
                      <div className="ds-card-date-col">
                        <b className="ds-nowrap">
                          {formatDailyDate(row.business_date, row.dow, lang, includeYear)}
                        </b>
                        <div className="ds-card-badges">
                          {isSpecial && (
                            <Badge
                              tone={statusBadgeTone(row.status)}
                              className="ds-status-badge"
                            >
                              {L(statusLabelKey(row.status))}
                            </Badge>
                          )}
                          {isPartialStores && (
                            <span className="ds-partial-tag">
                              {L('dsPartialStoresTag')
                                .replace('{o}', String(row.open_store_count))
                                .replace('{t}', String(data.meta.store_count))}
                            </span>
                          )}
                        </div>
                      </div>
                      <div className="ds-card-rev-col">
                        <b className="ds-card-rev ds-nowrap">
                          {row.revenue != null ? huf(row.revenue, lang) : '—'}
                        </b>
                        {hasMetrics && (
                          <span className="muted small">({taxTag})</span>
                        )}
                      </div>
                    </div>

                    {hasMetrics && (
                      <>
                        <div className="ds-card-wow-row">
                          <span className="muted small">{L('dsColWow')}</span>
                          {renderWow(
                            row.wow_pct,
                            row.wow_store_mismatch,
                            row.open_store_count,
                            row.wow_prev_open_store_count,
                            data.meta.store_count,
                          )}
                        </div>

                        <div className="ds-card-grid">
                          <div>
                            <span className="muted small">{L('dsColReceipts')}</span>
                            <b className="ds-nowrap">
                              {row.receipts != null ? num(row.receipts, 0, lang) : '—'}
                            </b>
                          </div>
                          <div>
                            <span className="muted small">{L('dsColGuests')}</span>
                            <b className="ds-nowrap">
                              {row.guests != null ? num(row.guests, 0, lang) : '—'}
                            </b>
                          </div>
                          <div>
                            <span className="muted small">{L('dsColPerGuest')} ({taxTag})</span>
                            <b className="ds-nowrap">
                              {row.rev_per_guest != null ? huf(row.rev_per_guest, lang) : '—'}
                            </b>
                          </div>
                          <div>
                            <span className="muted small">{L('dsColDiscount')} ({grossTag})</span>
                            <b className="ds-nowrap">
                              {row.discount != null ? huf(row.discount, lang) : '—'}
                            </b>
                          </div>
                          <div className="ds-card-span2">
                            <span className="muted small">{L('dsColStorno')}</span>
                            <b>{renderStorno(row.storno_receipts, row.storno_rate)}</b>
                          </div>
                        </div>
                      </>
                    )}

                    {/* Expand 4 stores button (Group view only) */}
                    {isGroup && row.stores.length > 0 && (
                      <div className="ds-mobile-exp-wrap">
                        <button
                          type="button"
                          className="link-btn ds-mobile-exp-btn"
                          aria-expanded={isExpanded}
                          onClick={() => toggleExpand(row.business_date)}
                        >
                          {isExpanded ? <ChevronDown size={15} /> : <ChevronRight size={15} />}
                          <span>
                            {isExpanded
                              ? L('dsCollapseStores')
                              : L('dsExpandStores').replace('{n}', String(row.stores.length))}
                          </span>
                        </button>

                        {isExpanded && (
                          <div className="ds-mobile-stores">
                            {row.stores.map(st => (
                              <div
                                key={`${row.business_date}:m:${st.restaurant_id}`}
                                className={`ds-mobile-store-card${st.status !== 'open' ? ` is-${st.status}` : ''}`}
                              >
                                <div className="ds-card-top">
                                  <div className="ds-store-indent">
                                    <b>{st.restaurant_name}</b>
                                    {st.status !== 'open' && (
                                      <Badge
                                        tone={statusBadgeTone(st.status)}
                                        className="ds-status-badge"
                                      >
                                        {L(statusLabelKey(st.status))}
                                      </Badge>
                                    )}
                                  </div>
                                  <b className="ds-nowrap">
                                    {st.revenue != null ? huf(st.revenue, lang) : '—'}
                                  </b>
                                </div>
                                {st.revenue != null && (
                                  <div className="ds-mobile-store-meta small">
                                    <span className="ds-nowrap">
                                      {L('dsColWow')}: {renderWow(st.wow_pct, false)}
                                    </span>
                                    <span className="ds-nowrap">
                                      {L('dsColReceipts')}: {st.receipts != null ? num(st.receipts, 0, lang) : '—'}
                                    </span>
                                    <span className="ds-nowrap">
                                      {L('dsColGuests')}: {st.guests != null ? num(st.guests, 0, lang) : '—'}
                                    </span>
                                    <span className="ds-nowrap">
                                      {L('dsColPerGuest')}: {st.rev_per_guest != null ? huf(st.rev_per_guest, lang) : '—'}
                                    </span>
                                    <span className="ds-nowrap">
                                      {L('dsColDiscount')}: {st.discount != null ? huf(st.discount, lang) : '—'}
                                    </span>
                                    <span className="ds-nowrap">
                                      {L('dsColStorno')}: {renderStorno(st.storno_receipts, st.storno_rate)}
                                    </span>
                                  </div>
                                )}
                              </div>
                            ))}
                          </div>
                        )}
                      </div>
                    )}
                  </div>
                )
              })}
            </div>

            {/* Pagination controls for long ranges (e.g. 90d, 12m = 365 rows, All = 1200+ rows) */}
            {rows.length > DEFAULT_VISIBLE_DAYS && (
              <div className="ds-pager">
                <span className="muted small">
                  {L('dsShowingDays')
                    .replace('{s}', num(visibleRows.length, 0, lang))
                    .replace('{t}', num(rows.length, 0, lang))}
                </span>
                <div className="ds-pager-actions">
                  {visibleCount < rows.length && (
                    <>
                      <Button
                        size="sm"
                        variant="secondary"
                        onClick={() =>
                          setVisibleCount(c => Math.min(rows.length, c + PAGE_STEP_DAYS))
                        }
                      >
                        {L('dsShowMoreDays').replace(
                          '{n}',
                          String(Math.min(PAGE_STEP_DAYS, rows.length - visibleCount)),
                        )}
                      </Button>
                      <Button
                        size="sm"
                        variant="secondary"
                        onClick={() => setVisibleCount(rows.length)}
                      >
                        {L('dsShowAllDays').replace('{n}', num(rows.length, 0, lang))}
                      </Button>
                    </>
                  )}
                  {visibleCount > DEFAULT_VISIBLE_DAYS && (
                    <Button
                      size="sm"
                      variant="secondary"
                      onClick={() => setVisibleCount(DEFAULT_VISIBLE_DAYS)}
                    >
                      {L('dsShowLessDays').replace('{n}', String(DEFAULT_VISIBLE_DAYS))}
                    </Button>
                  )}
                </div>
              </div>
            )}

            {/* Methodology & reconciliation footnotes */}
            <div className="ds-footnotes muted small">
              <p>{L('dsDiscountFootnote')}</p>
              <p>{fillTemplate(L('dsPerGuestFootnote'), { basis: taxTag })}</p>
              <p>{L('dsGuestsRoundingFootnote')}</p>
              <p>{L('dsWowFootnote')}</p>
            </div>
          </>
        )}
      </Card>
    </section>
  )
}
