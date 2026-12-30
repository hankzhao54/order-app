import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { Clock, Flame, Info, TrendingDown } from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtDate, fmtPct, formatNumber, huf, num } from '@/lib/format'
import * as an from '@/lib/analytics'
import { Badge, Card, Empty, Segmented, Select, Skeleton, Stat } from '@/ui/primitives'
import { Sheet } from '@/ui/Sheet'
import type { L } from './labels'
import {
  cellMetricAvg,
  computeHeatLevel,
  findPeakAndTrough,
  formatCompactCell,
  formatFoldedHours,
  formatHourRange,
  formatHourSlot,
  sumMealPeriods,
  weekdayLabel,
  type HeatmapMetric,
} from './weekdayHeatmap'

type SelectedSlot =
  | { kind: 'hour'; cell: an.HeatmapCell }
  | { kind: 'other'; cell: an.HeatmapOtherCell }

const MEAL_META: Record<an.MealPeriodKey, { nameKey: string; timeKey: string; cls: string }> = {
  lunch: { nameKey: 'hmMealLunch', timeKey: 'hmMealLunchTime', cls: 'hm-seg-lunch' },
  afternoon: { nameKey: 'hmMealAfternoon', timeKey: 'hmMealAfternoonTime', cls: 'hm-seg-afternoon' },
  dinner: { nameKey: 'hmMealDinner', timeKey: 'hmMealDinnerTime', cls: 'hm-seg-dinner' },
  other: { nameKey: 'hmMealOther', timeKey: 'hmMealOtherTime', cls: 'hm-seg-other' },
}

export function WeekdayHourHeatmapSection({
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
  const [metric, setMetric] = useState<HeatmapMetric>('revenue')
  const [storeId, setStoreId] = useState<'group' | number>('group')
  const [hovered, setHovered] = useState<SelectedSlot | null>(null)
  const [selected, setSelected] = useState<SelectedSlot | null>(null)

  const multiStore = scope.is_admin || scope.restaurants.length > 1
  const effectiveRestaurantId = multiStore && storeId !== 'group' ? storeId : null

  const q = useQuery({
    queryKey: ['an', 'heatmap', from, to, net, days, effectiveRestaurantId],
    queryFn: () =>
      an.getWeekdayHourHeatmap({
        from,
        to,
        net,
        days,
        restaurantId: effectiveRestaurantId,
      }),
    enabled: !!from,
  })

  const data = q.data

  const cellMap = useMemo(() => {
    const m = new Map<string, an.HeatmapCell>()
    for (const c of data?.cells ?? []) m.set(`${c.dow}:${c.hour}`, c)
    return m
  }, [data?.cells])

  const otherMap = useMemo(() => {
    const m = new Map<number, an.HeatmapOtherCell>()
    for (const c of data?.other_cells ?? []) m.set(c.dow, c)
    return m
  }, [data?.other_cells])

  const diagnosis = useMemo(() => {
    return findPeakAndTrough(data?.cells ?? [], metric)
  }, [data?.cells, metric])

  const maxGridVal = useMemo(() => {
    let mx = diagnosis.maxValue
    for (const c of data?.other_cells ?? []) {
      const v = cellMetricAvg(c, metric)
      if (v != null && v > mx) mx = v
    }
    return mx
  }, [diagnosis.maxValue, data?.other_cells, metric])

  const ownStoreName = !multiStore
    ? (scope.restaurants[0]?.restaurant_name ?? scope.warehouses[0]?.warehouse_name ?? null)
    : null
  const activeStoreName = effectiveRestaurantId != null
    ? (scope.restaurants.find(r => r.fruitsys_restaurant_id === effectiveRestaurantId)?.restaurant_name ?? data?.meta.restaurant_name ?? null)
    : ownStoreName

  const freshnessDate = data?.latest_complete_date ?? scope.latest_complete_date ?? scope.max_date
  const sep = lang === 'zh' ? '：' : ': '

  const fmtAvgMetric = (v: number | null, m: HeatmapMetric) => {
    if (v == null) return L('hmNoData')
    if (m === 'revenue') return huf(v, lang)
    return num(v, 1, lang)
  }

  const slotTitle = (s: SelectedSlot) => {
    const dow = weekdayLabel(s.cell.dow, lang)
    const slot = s.kind === 'hour'
      ? formatHourRange(s.cell.hour)
      : L('hmCellDetailOtherSlot').replace('{h}', formatFoldedHours(data?.meta.folded_hours ?? []))
    return L('hmCellDetailTitle').replace('{dow}', dow).replace('{slot}', slot)
  }

  const weekdayMaxRev = useMemo(() => {
    const vals = (data?.weekdays ?? []).map(w => w.revenue_avg ?? 0)
    const bench = [data?.workday_avg.revenue_avg ?? 0, data?.weekend_avg.revenue_avg ?? 0]
    return Math.max(1, ...vals, ...bench)
  }, [data?.weekdays, data?.workday_avg.revenue_avg, data?.weekend_avg.revenue_avg])

  const weekdayMaxGuests = useMemo(() => {
    const vals = (data?.weekdays ?? []).map(w => w.guests_avg ?? 0)
    const bench = [data?.workday_avg.guests_avg ?? 0, data?.weekend_avg.guests_avg ?? 0]
    return Math.max(1, ...vals, ...bench)
  }, [data?.weekdays, data?.workday_avg.guests_avg, data?.weekend_avg.guests_avg])

  const mealSums = useMemo(() => sumMealPeriods(data?.meal_periods ?? []), [data?.meal_periods])
  const hasOtherCol = (data?.other_cells?.length ?? 0) > 0 && (data?.meta.folded_hours?.length ?? 0) > 0
  const isSingleDay = !!data && data.from === data.to

  return (
    <section className="hm-section" aria-label={L('hmTitle')}>
      {/* 1. Heatmap Matrix & Peak Diagnosis Card */}
      <Card>
        <div className="hm-head">
          <div className="hm-title-block">
            <div className="hm-title-row">
              <b>{L('hmTitle')}</b>
              {freshnessDate && (
                <Badge tone="neutral" className="hm-fresh-badge">
                  <Clock size={12} aria-hidden />
                  <span>{L('hmFreshness').replace('{d}', fmtDate(freshnessDate))}</span>
                </Badge>
              )}
            </div>
            <p className="muted small hm-sub">{L('hmSub')}</p>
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
          </div>
        </div>

        {q.isPending ? (
          <Skeleton rows={6} />
        ) : !data || data.totals.receipts === 0 ? (
          <Empty title={L('empty')} />
        ) : (
          <>
            {isSingleDay ? (
              <p className="note note-info gap-1 hm-banner">
                <Info size={15} />
                <span>{L('hmSingleDayBanner').replace('{d}', fmtDate(data.from))}</span>
              </p>
            ) : data.meta.has_low_sample_weekdays ? (
              <p className="note note-warn gap-1 hm-banner">
                <Info size={15} />
                <span>{L('hmLowSampleBanner')}</span>
              </p>
            ) : null}

            {/* Top Peak / Trough / Totals diagnosis strip */}
            <div className="stats hm-stats">
              <Stat
                tone="ok"
                value={
                  diagnosis.peak ? (
                    <span className="hm-stat-inline">
                      <Flame size={15} aria-hidden />
                      <span className="hm-nowrap">
                        {weekdayLabel(diagnosis.peak.dow, lang, true)} {formatHourSlot(diagnosis.peak.hour)}
                      </span>
                    </span>
                  ) : '—'
                }
                label={
                  diagnosis.peak
                    ? `${L('hmPeakSlot')} · ${fmtAvgMetric(cellMetricAvg(diagnosis.peak, metric), metric)}`
                    : L('hmPeakSlot')
                }
              />
              <Stat
                value={
                  diagnosis.trough ? (
                    <span className="hm-stat-inline">
                      <TrendingDown size={15} aria-hidden />
                      <span className="hm-nowrap">
                        {weekdayLabel(diagnosis.trough.dow, lang, true)} {formatHourSlot(diagnosis.trough.hour)}
                      </span>
                    </span>
                  ) : '—'
                }
                label={
                  diagnosis.trough
                    ? `${L('hmTroughSlot')} · ${fmtAvgMetric(cellMetricAvg(diagnosis.trough, metric), metric)}`
                    : L('hmTroughSlot')
                }
              />
              <Stat
                value={<span className="hm-nowrap">{huf(data.totals.revenue, lang)}</span>}
                label={`${L('hmTotalRevLabel')} · ${num(data.totals.receipts, 0, lang)} ${L('receipts')}`}
              />
              <Stat
                value={
                  <span className="hm-nowrap">
                    {data.totals.avg_check != null ? huf(data.totals.avg_check, lang) : '—'}
                    {' / '}
                    {data.totals.rev_per_guest != null ? huf(data.totals.rev_per_guest, lang) : '—'}
                  </span>
                }
                label={
                  `${L('hmAvgCheckVsGuest')} · ${num(data.totals.guests, 0, lang)} ${L('guests')}`
                }
              />
            </div>

            {data.totals.missing_guest_receipts > 0 && (
              <p className="muted small hm-missing-guests">
                {L('hmMissingGuestsNote')
                  .replace('{p}', formatNumber(data.totals.missing_guest_pct, { maxDecimals: 1, minDecimals: 1, lang }))
                  .replace('{m}', num(data.totals.missing_guest_receipts, 0, lang))
                  .replace('{t}', num(data.totals.receipts, 0, lang))}
              </p>
            )}

            {/* Metric switcher + intensity legend */}
            <div className="hm-toolbar">
              <Segmented
                size="sm"
                value={metric}
                onChange={setMetric}
                options={[
                  { value: 'revenue', label: L('hmMetricRev') },
                  { value: 'receipts', label: L('hmMetricRc') },
                  { value: 'guests', label: L('hmMetricGuests') },
                ]}
              />
              <span className="grow" />
              <div className="hm-legend" aria-label={L('hmAvgPerOpenDay')}>
                <span className="muted small">{L('hmLegendLow')}</span>
                {[0, 1, 2, 3, 4, 5].map(lvl => (
                  <span key={lvl} className={`hm-legend-swatch hm-lvl-${lvl}`} aria-hidden />
                ))}
                <span className="muted small">{L('hmLegendHigh')}</span>
              </div>
            </div>

            {/* Live desktop hover detail strip */}
            <div className="hm-hover-bar" aria-live="polite">
              {hovered && hovered.cell.has_data ? (
                <div className="hm-hover-content">
                  <b>{slotTitle(hovered)}</b>
                  <span className="hm-nowrap">
                    {L('hmCellDailyAvg')}{sep}
                    <b>{huf(hovered.cell.revenue_avg ?? 0, lang)}</b>
                    {' · '}{num(hovered.cell.receipts_avg ?? 0, 1, lang)} {L('hmMetricRc')}
                    {' · '}{num(hovered.cell.guests_avg ?? 0, 1, lang)} {L('hmMetricGuests')}
                  </span>
                  <span className="hm-nowrap muted">
                    {L('avgCheck')}{sep}{hovered.cell.avg_check != null ? huf(hovered.cell.avg_check, lang) : '—'}
                    {' · '}{L('hmPerGuest')}{sep}{hovered.cell.rev_per_guest != null ? huf(hovered.cell.rev_per_guest, lang) : '—'}
                  </span>
                </div>
              ) : (
                <span className="muted small">{L('hmTapHint')}</span>
              )}
            </div>

            {/* Heatmap Matrix: internal horizontal scroll on narrow screens, sticky weekday column */}
            <div className="hm-scroll" role="region" aria-label={L('hmTitle')}>
              <table className="hm-table">
                <thead>
                  <tr>
                    <th scope="col" className="hm-sticky hm-corner">{L('hmHourCol')}</th>
                    {data.hours.map(hr => (
                      <th key={hr} scope="col" className="hm-hr-th" title={formatHourRange(hr)}>
                        {String(hr).padStart(2, '0')}
                      </th>
                    ))}
                    {hasOtherCol && (
                      <th
                        scope="col"
                        className="hm-hr-th hm-other-col"
                        title={formatFoldedHours(data.meta.folded_hours)}
                      >
                        {L('hmOtherCol')}
                      </th>
                    )}
                  </tr>
                </thead>
                <tbody>
                  {data.weekdays.map(wd => {
                    const otherCell = hasOtherCol ? otherMap.get(wd.dow) : undefined
                    return (
                      <tr key={wd.dow} className={wd.has_data ? undefined : 'hm-row-nodata'}>
                        <th scope="row" className="hm-sticky hm-dow-th">
                          <span className="hm-dow-name">{weekdayLabel(wd.dow, lang, true)}</span>
                          <span className={`hm-dow-meta${wd.low_sample ? ' is-warn' : ''}`}>
                            {!wd.has_data
                              ? L('hmNoData')
                              : wd.low_sample
                                ? `${L('hmDaysUnit').replace('{n}', String(wd.open_days))}*`
                                : L('hmDaysUnit').replace('{n}', String(wd.open_days))}
                          </span>
                        </th>
                        {data.hours.map(hr => {
                          const cell = cellMap.get(`${wd.dow}:${hr}`)
                          const val = cell ? cellMetricAvg(cell, metric) : null
                          const lvl = cell?.has_data ? computeHeatLevel(val, maxGridVal) : 0
                          const isPeak =
                            diagnosis.peak != null &&
                            diagnosis.peak.dow === wd.dow &&
                            diagnosis.peak.hour === hr
                          const isSel =
                            selected?.kind === 'hour' &&
                            selected.cell.dow === wd.dow &&
                            selected.cell.hour === hr
                          return (
                            <td key={hr} className="hm-td">
                              {cell && cell.has_data ? (
                                <button
                                  type="button"
                                  className={`hm-cell hm-lvl-${lvl}${isPeak ? ' is-peak' : ''}${isSel ? ' is-selected' : ''}`}
                                  onMouseEnter={() => setHovered({ kind: 'hour', cell })}
                                  onMouseLeave={() => setHovered(null)}
                                  onFocus={() => setHovered({ kind: 'hour', cell })}
                                  onClick={() => setSelected({ kind: 'hour', cell })}
                                  aria-label={`${weekdayLabel(wd.dow, lang)} ${formatHourRange(hr)}: ${fmtAvgMetric(val, metric)}`}
                                >
                                  <span className="hm-cell-val">{formatCompactCell(val, metric, lang)}</span>
                                </button>
                              ) : (
                                <div className="hm-cell hm-cell-nodata" aria-label={L('hmNoData')}>
                                  <span className="hm-cell-val">—</span>
                                </div>
                              )}
                            </td>
                          )
                        })}
                        {hasOtherCol && (
                          <td className="hm-td hm-other-col">
                            {otherCell && otherCell.has_data ? (
                              <button
                                type="button"
                                className={`hm-cell hm-lvl-${computeHeatLevel(cellMetricAvg(otherCell, metric), maxGridVal)}${
                                  selected?.kind === 'other' && selected.cell.dow === wd.dow ? ' is-selected' : ''
                                }`}
                                onMouseEnter={() => setHovered({ kind: 'other', cell: otherCell })}
                                onMouseLeave={() => setHovered(null)}
                                onFocus={() => setHovered({ kind: 'other', cell: otherCell })}
                                onClick={() => setSelected({ kind: 'other', cell: otherCell })}
                                aria-label={`${weekdayLabel(wd.dow, lang)} ${L('hmOtherCol')}: ${fmtAvgMetric(cellMetricAvg(otherCell, metric), metric)}`}
                              >
                                <span className="hm-cell-val">
                                  {formatCompactCell(cellMetricAvg(otherCell, metric), metric, lang)}
                                </span>
                              </button>
                            ) : (
                              <div className="hm-cell hm-cell-nodata" aria-label={L('hmNoData')}>
                                <span className="hm-cell-val">—</span>
                              </div>
                            )}
                          </td>
                        )}
                      </tr>
                    )
                  })}
                </tbody>
              </table>
            </div>

            {/* Methodology & edge-case notes */}
            <div className="hm-footnotes muted small">
              {hasOtherCol && (
                <p>
                  {L('hmFoldedNote')
                    .replace('{h}', formatFoldedHours(data.meta.folded_hours))
                    .replace('{rc}', num(data.meta.folded_receipts, 0, lang))
                    .replace('{rev}', huf(data.meta.folded_revenue, lang))}
                </p>
              )}
              {data.meta.cross_day_receipts > 0 && (
                <p>
                  {L('hmCrossDayNote')
                    .replace('{n}', num(data.meta.cross_day_receipts, 0, lang))
                    .replace('{pct}', formatNumber(data.meta.cross_day_share_pct, { maxDecimals: 2, lang }))}
                </p>
              )}
            </div>
          </>
        )}
      </Card>

      {/* 2. Weekday Comparison & 3. Meal Period Breakdown */}
      {data && data.totals.receipts > 0 && (
        <div className="an-grid cols2 hm-subgrid">
          {/* 2. Weekday Comparison Bar Chart */}
          <Card>
            <div className="hm-card-head">
              <b>{L('hmWeekdayTitle')}</b>
              <span className="muted small">{L('hmAvgPerOpenDay')}</span>
            </div>

            <div className="hm-bench-row">
              <div className="hm-bench-pill is-wd">
                <span className="hm-bench-swatch" aria-hidden />
                <div className="hm-bench-text">
                  <span className="muted small">{L('hmWorkdayAvg')}</span>
                  <b className="hm-nowrap">
                    {data.workday_avg.revenue_avg != null ? huf(data.workday_avg.revenue_avg, lang) : L('hmNoData')}
                  </b>
                  {data.workday_avg.guests_avg != null && (
                    <span className="muted small hm-nowrap">
                      {num(data.workday_avg.guests_avg, 1, lang)} {L('guests')}
                    </span>
                  )}
                </div>
              </div>
              <div className="hm-bench-pill is-we">
                <span className="hm-bench-swatch" aria-hidden />
                <div className="hm-bench-text">
                  <span className="muted small">{L('hmWeekendAvg')}</span>
                  <b className="hm-nowrap">
                    {data.weekend_avg.revenue_avg != null ? huf(data.weekend_avg.revenue_avg, lang) : L('hmNoData')}
                  </b>
                  {data.weekend_avg.guests_avg != null && (
                    <span className="muted small hm-nowrap">
                      {num(data.weekend_avg.guests_avg, 1, lang)} {L('guests')}
                    </span>
                  )}
                </div>
              </div>
            </div>

            <div className="hm-wd-list">
              {data.weekdays.map(w => {
                const isWeekend = w.dow >= 6
                const revPct = w.revenue_avg != null ? Math.min(100, (w.revenue_avg / weekdayMaxRev) * 100) : 0
                const gPct = w.guests_avg != null ? Math.min(100, (w.guests_avg / weekdayMaxGuests) * 100) : 0
                const wdRefPct =
                  data.workday_avg.revenue_avg != null
                    ? Math.min(100, (data.workday_avg.revenue_avg / weekdayMaxRev) * 100)
                    : null
                const weRefPct =
                  data.weekend_avg.revenue_avg != null
                    ? Math.min(100, (data.weekend_avg.revenue_avg / weekdayMaxRev) * 100)
                    : null
                return (
                  <div
                    key={w.dow}
                    className={`hm-wd-row${isWeekend ? ' is-weekend' : ''}${!w.has_data ? ' is-empty' : ''}`}
                  >
                    <div className="hm-wd-label">
                      <span className="hm-wd-name">{weekdayLabel(w.dow, lang)}</span>
                      <span className={`hm-wd-days${w.low_sample ? ' is-warn' : ''}`}>
                        {!w.has_data
                          ? L('hmNoData')
                          : w.low_sample
                            ? `${L('hmDaysUnit').replace('{n}', String(w.open_days))} · ${L('hmLowSampleTag')}`
                            : L('hmDaysUnit').replace('{n}', String(w.open_days))}
                      </span>
                    </div>
                    <div className="hm-wd-bars">
                      {w.has_data ? (
                        <>
                          <div className="hm-wd-track hm-wd-track-rev">
                            <div
                              className={`hm-wd-fill ${isWeekend ? 'is-we' : 'is-wd'}`}
                              style={{ width: `${revPct}%` }}
                            />
                            {wdRefPct != null && (
                              <span
                                className="hm-ref-line is-wd"
                                style={{ left: `${wdRefPct}%` }}
                                title={`${L('hmWorkdayAvg')}: ${huf(data.workday_avg.revenue_avg!, lang)}`}
                              />
                            )}
                            {weRefPct != null && (
                              <span
                                className="hm-ref-line is-we"
                                style={{ left: `${weRefPct}%` }}
                                title={`${L('hmWeekendAvg')}: ${huf(data.weekend_avg.revenue_avg!, lang)}`}
                              />
                            )}
                          </div>
                          <div className="hm-wd-track hm-wd-track-g">
                            <div className="hm-wd-fill is-guests" style={{ width: `${gPct}%` }} />
                          </div>
                        </>
                      ) : (
                        <div className="hm-wd-nodata-bar muted small">{L('hmNoData')}</div>
                      )}
                    </div>
                    <div className="hm-wd-vals">
                      <b className="hm-nowrap">
                        {w.has_data && w.revenue_avg != null ? huf(w.revenue_avg, lang) : L('hmNoData')}
                      </b>
                      <span className="muted small hm-nowrap">
                        {w.has_data && w.guests_avg != null
                          ? `${num(w.guests_avg, 1, lang)} ${L('guests')}`
                          : '—'}
                      </span>
                    </div>
                  </div>
                )
              })}
            </div>
          </Card>

          {/* 3. Meal Period Breakdown Card */}
          <Card>
            <div className="hm-card-head">
              <b>{L('hmMealTitle')}</b>
              <span className="muted small">{net ? L('net') : L('gross')}</span>
            </div>

            {/* Stacked revenue share bar */}
            <div className="hm-meal-bar" role="img" aria-label={L('hmMealTitle')}>
              {data.meal_periods.map(p =>
                p.revenue_share_pct > 0 ? (
                  <div
                    key={p.period}
                    className={`hm-meal-seg ${MEAL_META[p.period].cls}`}
                    style={{ width: `${p.revenue_share_pct}%` }}
                    title={`${L(MEAL_META[p.period].nameKey)} (${L(MEAL_META[p.period].timeKey)}): ${huf(p.revenue, lang)} (${fmtPct(p.revenue_share_pct, 1, lang)})`}
                  >
                    {p.revenue_share_pct >= 10 && (
                      <span>{fmtPct(p.revenue_share_pct, 1, lang)}</span>
                    )}
                  </div>
                ) : null,
              )}
            </div>

            {/* Desktop table */}
            <div className="hm-meal-desktop">
              <table className="table hm-meal-table">
                <thead>
                  <tr>
                    <th>{L('hmColPeriod')}</th>
                    <th className="num">{L('hmColRev')}</th>
                    <th className="num">{L('hmColShare')}</th>
                    <th className="num">{L('hmColRc')}</th>
                    <th className="num">{L('hmColGuests')}</th>
                  </tr>
                </thead>
                <tbody>
                  {data.meal_periods.map(p => {
                    const meta = MEAL_META[p.period]
                    return (
                      <tr key={p.period} className={p.receipts === 0 ? 'muted' : undefined}>
                        <td>
                          <div className="hm-meal-name-cell">
                            <span className={`hm-meal-dot ${meta.cls}`} aria-hidden />
                            <div>
                              <div className="hm-meal-name">{L(meta.nameKey)}</div>
                              <div className="muted small">{L(meta.timeKey)}</div>
                            </div>
                          </div>
                        </td>
                        <td className="num hm-nowrap"><b>{huf(p.revenue, lang)}</b></td>
                        <td className="num hm-nowrap">{fmtPct(p.revenue_share_pct, 1, lang)}</td>
                        <td className="num hm-nowrap">
                          <div>{num(p.receipts, 0, lang)}</div>
                          <div className="muted small">{fmtPct(p.receipts_share_pct, 1, lang)}</div>
                        </td>
                        <td className="num hm-nowrap">
                          <div>{num(p.guests, 0, lang)}</div>
                          <div className="muted small">{fmtPct(p.guests_share_pct, 1, lang)}</div>
                        </td>
                      </tr>
                    )
                  })}
                  <tr className="hm-meal-total-row">
                    <td><b>{L('hmMealTotal')}</b></td>
                    <td className="num hm-nowrap"><b>{huf(mealSums.revenue, lang)}</b></td>
                    <td className="num hm-nowrap"><b>{fmtPct(100, 1, lang)}</b></td>
                    <td className="num hm-nowrap"><b>{num(mealSums.receipts, 0, lang)}</b></td>
                    <td className="num hm-nowrap"><b>{num(mealSums.guests, 0, lang)}</b></td>
                  </tr>
                </tbody>
              </table>
            </div>

            {/* Mobile zero-scroll cards */}
            <div className="hm-meal-mobile">
              {data.meal_periods.map(p => {
                const meta = MEAL_META[p.period]
                return (
                  <div key={p.period} className={`hm-meal-card${p.receipts === 0 ? ' is-zero' : ''}`}>
                    <div className="hm-meal-card-top">
                      <div className="hm-meal-name-cell">
                        <span className={`hm-meal-dot ${meta.cls}`} aria-hidden />
                        <div>
                          <b>{L(meta.nameKey)}</b>
                          <span className="muted small"> · {L(meta.timeKey)}</span>
                        </div>
                      </div>
                      <b className="hm-nowrap">{huf(p.revenue, lang)}</b>
                    </div>
                    <div className="hm-meal-card-meta small muted">
                      <span className="hm-nowrap">{L('hmColShare')}: <b>{fmtPct(p.revenue_share_pct, 1, lang)}</b></span>
                      <span className="hm-nowrap">{L('hmColRc')}: {num(p.receipts, 0, lang)} ({fmtPct(p.receipts_share_pct, 1, lang)})</span>
                      <span className="hm-nowrap">{L('hmColGuests')}: {num(p.guests, 0, lang)} ({fmtPct(p.guests_share_pct, 1, lang)})</span>
                    </div>
                  </div>
                )
              })}
              <div className="hm-meal-card is-total">
                <div className="hm-meal-card-top">
                  <b>{L('hmMealTotal')}</b>
                  <b className="hm-nowrap">{huf(mealSums.revenue, lang)}</b>
                </div>
                <div className="hm-meal-card-meta small">
                  <span className="hm-nowrap">{L('hmColShare')}: <b>{fmtPct(100, 1, lang)}</b></span>
                  <span className="hm-nowrap">{L('hmColRc')}: <b>{num(mealSums.receipts, 0, lang)}</b></span>
                  <span className="hm-nowrap">{L('hmColGuests')}: <b>{num(mealSums.guests, 0, lang)}</b></span>
                </div>
              </div>
            </div>

            <p className="muted small hm-meal-note">{L('hmMealReconcileHint')}</p>
          </Card>
        </div>
      )}

      {/* Cell Detail Modal / Bottom Sheet (works on desktop click + mobile tap) */}
      <Sheet
        open={selected != null}
        onClose={() => setSelected(null)}
        title={selected ? slotTitle(selected) : ''}
        size="sm"
      >
        {selected && (
          <div className="hm-sheet-body">
            <div className="hm-sheet-meta">
              <Badge tone="neutral">
                {L('hmCellOpenDays').replace('{n}', String(selected.cell.open_days))}
              </Badge>
              <Badge tone="neutral">{net ? L('net') : L('gross')}</Badge>
            </div>
            {selected.cell.open_days > 0 && selected.cell.open_days < 2 && (
              <p className="note note-warn small">{L('hmCellLowSampleWarn')}</p>
            )}
            <div className="hm-sheet-grid">
              <div className="hm-sheet-box">
                <div className="muted small">{L('hmCellDailyAvg')}</div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricRev')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.revenue_avg != null ? huf(selected.cell.revenue_avg, lang) : L('hmNoData')}
                  </b>
                </div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricRc')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.receipts_avg != null ? num(selected.cell.receipts_avg, 1, lang) : L('hmNoData')}
                  </b>
                </div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricGuests')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.guests_avg != null ? num(selected.cell.guests_avg, 1, lang) : L('hmNoData')}
                  </b>
                </div>
              </div>

              <div className="hm-sheet-box">
                <div className="muted small">{L('hmCellWindowTotal')}</div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricRev')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.revenue_total != null ? huf(selected.cell.revenue_total, lang) : L('hmNoData')}
                  </b>
                </div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricRc')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.receipts_total != null ? num(selected.cell.receipts_total, 0, lang) : L('hmNoData')}
                  </b>
                </div>
                <div className="hm-sheet-row">
                  <span>{L('hmMetricGuests')}</span>
                  <b className="hm-nowrap">
                    {selected.cell.guests_total != null ? num(selected.cell.guests_total, 0, lang) : L('hmNoData')}
                  </b>
                </div>
              </div>
            </div>

            <div className="hm-sheet-box">
              <div className="hm-sheet-row">
                <span>{L('hmColAvgCheck')}</span>
                <b className="hm-nowrap">
                  {selected.cell.avg_check != null ? huf(selected.cell.avg_check, lang) : '—'}
                </b>
              </div>
              <div className="hm-sheet-row">
                <span>{L('hmPerGuest')}</span>
                <b className="hm-nowrap">
                  {selected.cell.rev_per_guest != null ? huf(selected.cell.rev_per_guest, lang) : '—'}
                </b>
              </div>
            </div>

            {selected.cell.missing_guest_receipts > 0 && (
              <p className="muted small">
                {L('hmCellMissingGuests').replace('{n}', num(selected.cell.missing_guest_receipts, 0, lang))}
              </p>
            )}
          </div>
        )}
      </Sheet>
    </section>
  )
}
