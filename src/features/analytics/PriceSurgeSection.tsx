import { Fragment, useMemo, useState } from 'react'
import { AlertTriangle, ArrowRight, ChevronDown, ChevronRight } from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtShortDate, formatSupplierName, huf, num } from '@/lib/format'
import type { PriceAlert, PriceAlertMeta, PriceAlertSupplier, PriceOutlier } from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import type { L } from './labels'
import {
  filterPriceAlerts,
  formatOutlierRatio,
  formatPriceUnit,
  formatSignedHuf,
  formatSignedPct,
  formatStdUnit,
  formatSupplierLabel,
  formatUnitAmount,
  summarizePriceAlerts,
  type AlertFilterMode,
} from './priceAlerts'

const OUTLIER_PREVIEW_LIMIT = 8

function breakdownSupplierTitle(s: PriceAlertSupplier, L: L): string {
  if (s.is_blank_supplier || !s.supplier_name?.trim()) return L('psBlankSupplier')
  if (s.supplier_changed && s.baseline_supplier?.trim() && s.baseline_supplier.trim() !== s.supplier_name.trim()) {
    return `${s.baseline_supplier.trim()} → ${s.supplier_name.trim()}`
  }
  return s.supplier_name.trim()
}

export function PriceSurgeSection({
  L,
  lang,
  alerts,
  outliers,
  meta,
}: {
  L: L
  lang: Lang
  alerts: PriceAlert[]
  outliers: PriceOutlier[]
  meta?: PriceAlertMeta
}) {
  const [mode, setMode] = useState<AlertFilterMode>('all')
  const [showAllOutliers, setShowAllOutliers] = useState(false)
  const [expanded, setExpanded] = useState<Record<string, boolean>>({})

  const summary = useMemo(() => summarizePriceAlerts(alerts, outliers), [alerts, outliers])
  const visibleAlerts = useMemo(() => filterPriceAlerts(alerts, mode), [alerts, mode])
  const visibleOutliers = showAllOutliers ? outliers : outliers.slice(0, OUTLIER_PREVIEW_LIMIT)

  const toggleRow = (key: string) => setExpanded(prev => ({ ...prev, [key]: !prev[key] }))

  return (
    <>
      {/* Main Price-Rise Alerts card (ranked by summed per-supplier est. 90-day extra cost Ft) */}
      <Card style={{ marginTop: 14 }}>
        <div className="ps-head">
          <div className="ps-title-wrap">
            <b>{L('priceAlerts')}</b>
            {summary.total > 0 && <Badge tone="warn">{summary.total}</Badge>}
            {meta?.anchor_date && (
              <span className="muted small">{L('asOf')} {fmtShortDate(meta.anchor_date)}</span>
            )}
          </div>
          {summary.total > 0 && (
            <Segmented
              size="sm"
              value={mode}
              onChange={setMode}
              options={[
                { value: 'all', label: `${L('psFilterAll')} (${summary.total})` },
                { value: 'same', label: `${L('psFilterSame')} (${summary.sameCount})` },
                { value: 'switch', label: `${L('psFilterSwitch')} (${summary.switchCount})` },
              ]}
            />
          )}
        </div>
        <p className="muted small ps-hint">
          {L('psRulesHint')} · <b>{L('psImpactSub')}</b>
        </p>

        {!summary.total ? (
          <Empty title={L('noAlerts')} />
        ) : !visibleAlerts.length ? (
          <Empty title={L('psNoFiltered')} />
        ) : (
          <>
            {/* Desktop table (>= 720px) */}
            <div className="ps-desktop">
              <table className="table ps-table">
                <thead>
                  <tr>
                    <th>{L('ingredient')}</th>
                    <th>{L('psColUnit')}</th>
                    <th className="num">{L('psColPriceFlow')}</th>
                    <th className="num">{L('psColRise')}</th>
                    <th className="num">
                      <div>{L('psColImpact')}</div>
                      <div className="ps-th-sub">{L('psImpactSub')}</div>
                    </th>
                    <th>{L('psColSupplier')}</th>
                  </tr>
                </thead>
                <tbody>
                  {visibleAlerts.map((a, idx) => {
                    const rowKey = `${a.ingredient_name}::${a.std_unit}`
                    const unitLbl = formatPriceUnit(a.std_unit, lang)
                    const qtyUnitLbl = formatStdUnit(a.std_unit, lang)
                    const supLbl = formatSupplierLabel(a, lang)
                    const bd = a.supplier_breakdown ?? []
                    const hasBd = bd.length > 0
                    const isOpen = !!expanded[rowKey]
                    const hikeCount = a.hiking_supplier_count ?? 1
                    return (
                      <Fragment key={`${rowKey}-${idx}`}>
                        <tr
                          className={hasBd ? 'ps-expandable-row' : undefined}
                          onClick={hasBd ? () => toggleRow(rowKey) : undefined}
                        >
                          <td>
                            <div className="ps-ing-cell">
                              {hasBd ? (
                                <button
                                  type="button"
                                  className="ps-exp-btn"
                                  aria-expanded={isOpen}
                                  aria-label={L('psSupBreakdownBtn').replace('{n}', String(bd.length))}
                                  onClick={e => { e.stopPropagation(); toggleRow(rowKey) }}
                                >
                                  {isOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                                </button>
                              ) : (
                                <span className={`sev-${a.severity}`} aria-hidden>●</span>
                              )}
                              <div className="ps-ing-text">
                                <span className="ps-ing-name">
                                  <span className={`sev-${a.severity}`} aria-hidden style={{ marginRight: 5 }}>●</span>
                                  <HuName text={a.ingredient_name} entityType="ingredient" />
                                </span>
                                <span className="muted small">
                                  {fmtShortDate(a.last_at)} · {L('psPriorDays').replace('{n}', String(a.prior_days))}
                                  {bd.length > 1 && ` · ${L('psSupBreakdownBtn').replace('{n}', String(bd.length))}`}
                                </span>
                              </div>
                            </div>
                          </td>
                          <td><span className="ps-unit-pill">{unitLbl}</span></td>
                          <td className="num ps-nowrap">
                            <span className="muted">{formatUnitAmount(a.baseline_price, lang)}</span>
                            <ArrowRight size={13} className="ps-arrow" aria-hidden />
                            <b>{formatUnitAmount(a.last_price, lang)}</b>
                          </td>
                          <td className={`num ps-nowrap ${(a.pct_change ?? 0) >= 20 ? 'text-bad' : 'text-warn'}`}>
                            <b>{formatSignedPct(a.pct_change, lang)}</b>
                          </td>
                          <td className="num ps-nowrap">
                            <b className="text-bad">{formatSignedHuf(a.est_cost_impact, lang)}</b>
                            {hikeCount > 1 && (
                              <div className="muted small">{L('psSupHikeBadge').replace('{n}', String(hikeCount))}</div>
                            )}
                          </td>
                          <td>
                            <div className="ps-sup-cell">
                              <span className="ps-sup-name">{supLbl}</span>
                              {a.supplier_changed && (
                                <Badge tone="info" className="ps-switch-badge">{L('psSwitchTag')}</Badge>
                              )}
                            </div>
                          </td>
                        </tr>
                        {hasBd && isOpen && (
                          <tr className="ps-bd-row">
                            <td colSpan={6}>
                              <div className="ps-bd-wrap">
                                <table className="table compact ps-bd-table">
                                  <thead>
                                    <tr>
                                      <th>{L('psColSupplier')}</th>
                                      <th className="num">{L('psColPriceFlow')}</th>
                                      <th className="num">{L('psColRise')}</th>
                                      <th className="num">{L('psColQty90')}</th>
                                      <th className="num">{L('psColImpact')}</th>
                                    </tr>
                                  </thead>
                                  <tbody>
                                    {bd.map((s, si) => (
                                      <tr key={`${rowKey}-s-${si}`} className={s.is_hike ? undefined : 'muted'}>
                                        <td>
                                          <div className="ps-sup-cell">
                                            <span className="ps-sup-name">{breakdownSupplierTitle(s, L)}</span>
                                            {s.supplier_changed && s.is_hike && (
                                              <Badge tone="info" className="ps-switch-badge">{L('psSwitchTag')}</Badge>
                                            )}
                                            {s.is_blank_supplier && (
                                              <span className="small muted">{L('psBlankNote')}</span>
                                            )}
                                          </div>
                                        </td>
                                        <td className="num ps-nowrap">
                                          {s.is_blank_supplier || s.last_price == null ? (
                                            '—'
                                          ) : s.baseline_price != null ? (
                                            <>
                                              <span className="muted">{formatUnitAmount(s.baseline_price, lang)}</span>
                                              <ArrowRight size={12} className="ps-arrow" aria-hidden />
                                              <b>{formatUnitAmount(s.last_price, lang)}</b>
                                            </>
                                          ) : (
                                            <span>{formatUnitAmount(s.last_price, lang)}</span>
                                          )}
                                        </td>
                                        <td className={`num ps-nowrap ${s.is_hike ? ((s.pct_change ?? 0) >= 20 ? 'text-bad' : 'text-warn') : 'muted'}`}>
                                          {s.is_blank_supplier || s.pct_change == null ? '—' : formatSignedPct(s.pct_change, lang)}
                                        </td>
                                        <td className="num ps-nowrap">
                                          {num(s.qty90, 2, lang)} {qtyUnitLbl}
                                        </td>
                                        <td className="num ps-nowrap">
                                          {s.is_hike && s.est_cost_impact > 0
                                            ? <b className="text-bad">{formatSignedHuf(s.est_cost_impact, lang)}</b>
                                            : <span className="muted small">{L('psUncounted')}</span>}
                                        </td>
                                      </tr>
                                    ))}
                                  </tbody>
                                </table>
                              </div>
                            </td>
                          </tr>
                        )}
                      </Fragment>
                    )
                  })}
                </tbody>
              </table>
            </div>

            {/* Mobile card list (< 720px, zero horizontal scroll at 360/390px) */}
            <div className="ps-mobile">
              {visibleAlerts.map((a, idx) => {
                const rowKey = `${a.ingredient_name}::${a.std_unit}`
                const unitLbl = formatPriceUnit(a.std_unit, lang)
                const qtyUnitLbl = formatStdUnit(a.std_unit, lang)
                const supLbl = formatSupplierLabel(a, lang)
                const bd = a.supplier_breakdown ?? []
                const hasBd = bd.length > 0
                const isOpen = !!expanded[rowKey]
                const hikeCount = a.hiking_supplier_count ?? 1
                return (
                  <div className="ps-item" key={`${rowKey}-${idx}`}>
                    <div className="ps-item-top">
                      <div className="ps-item-title">
                        <span className={`sev-${a.severity}`} aria-hidden>●</span>
                        <span className="ps-ing-name"><HuName text={a.ingredient_name} entityType="ingredient" /></span>
                      </div>
                      <b className="ps-item-impact text-bad">{formatSignedHuf(a.est_cost_impact, lang)}</b>
                    </div>
                    <div className="ps-item-mid">
                      <span className="ps-price-flow">
                        <span className="muted">{formatUnitAmount(a.baseline_price, lang)}</span>
                        <ArrowRight size={12} className="ps-arrow" aria-hidden />
                        <b>{formatUnitAmount(a.last_price, lang)}</b>
                        <span className="ps-unit-pill">{unitLbl}</span>
                      </span>
                      <span className={`ps-pct-pill ${(a.pct_change ?? 0) >= 20 ? 'bad' : 'warn'}`}>
                        {formatSignedPct(a.pct_change, lang)}
                      </span>
                    </div>
                    <div className="ps-item-foot">
                      <span className="ps-sup-name muted small">{supLbl}</span>
                      {a.supplier_changed && (
                        <Badge tone="info" className="ps-switch-badge">{L('psSwitchTag')}</Badge>
                      )}
                      {hikeCount > 1 && (
                        <Badge tone="warn" className="ps-switch-badge">{L('psSupHikeBadge').replace('{n}', String(hikeCount))}</Badge>
                      )}
                      <span className="muted small ps-item-date">{fmtShortDate(a.last_at)}</span>
                    </div>
                    {hasBd && (
                      <div className="ps-mobile-bd-bar">
                        <button
                          type="button"
                          className="link-btn small ps-mobile-bd-btn"
                          aria-expanded={isOpen}
                          onClick={() => toggleRow(rowKey)}
                        >
                          {isOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                          <span>{L('psSupBreakdownBtn').replace('{n}', String(bd.length))}</span>
                        </button>
                      </div>
                    )}
                    {hasBd && isOpen && (
                      <div className="ps-mobile-bd">
                        {bd.map((s, si) => (
                          <div key={`${rowKey}-ms-${si}`} className={`ps-mobile-bd-item${s.is_hike ? '' : ' muted'}`}>
                            <div className="ps-mobile-bd-top">
                              <span className="ps-sup-name">{breakdownSupplierTitle(s, L)}</span>
                              {s.is_hike && s.est_cost_impact > 0
                                ? <b className="text-bad ps-nowrap">{formatSignedHuf(s.est_cost_impact, lang)}</b>
                                : <span className="small muted ps-nowrap">{L('psUncounted')}</span>}
                            </div>
                            <div className="ps-mobile-bd-sub small">
                              {s.is_blank_supplier ? (
                                <span>{num(s.qty90, 2, lang)} {qtyUnitLbl} · {L('psBlankNote')}</span>
                              ) : (
                                <>
                                  <span className="ps-nowrap">
                                    {s.baseline_price != null ? `${formatUnitAmount(s.baseline_price, lang)} → ` : ''}
                                    {formatUnitAmount(s.last_price, lang)} {unitLbl}
                                    {s.pct_change != null ? ` (${formatSignedPct(s.pct_change, lang)})` : ''}
                                  </span>
                                  <span className="ps-nowrap">{num(s.qty90, 2, lang)} {qtyUnitLbl}</span>
                                </>
                              )}
                            </div>
                            {s.supplier_changed && s.is_hike && (
                              <Badge tone="info" className="ps-switch-badge">{L('psSwitchTag')}</Badge>
                            )}
                          </div>
                        ))}
                      </div>
                    )}
                  </div>
                )
              })}
            </div>
          </>
        )}
      </Card>

      {/* Independent 5x Outlier Isolation Card ("单价异常，待核对") */}
      <Card style={{ marginTop: 14 }} className="ps-outliers-card">
        <div className="ps-head">
          <div className="ps-title-wrap">
            <AlertTriangle size={16} className="text-warn" aria-hidden />
            <b>{L('psOutliersTitle')}</b>
            <Badge tone={outliers.length > 0 ? 'warn' : 'neutral'}>{outliers.length}</Badge>
          </div>
          {outliers.length > OUTLIER_PREVIEW_LIMIT && (
            <Button size="sm" variant="ghost" onClick={() => setShowAllOutliers(v => !v)}>
              {showAllOutliers
                ? L('psShowLess')
                : L('psShowAll').replace('{n}', String(outliers.length))}
            </Button>
          )}
        </div>
        <p className="muted small ps-hint">{L('psOutliersHint')}</p>

        {!outliers.length ? (
          <Empty title={L('psOutliersEmpty')} />
        ) : (
          <>
            <div className="ps-desktop">
              <table className="table ps-table">
                <thead>
                  <tr>
                    <th>{L('ingredient')}</th>
                    <th className="num">{L('psOutColPrice')}</th>
                    <th className="num">{L('psOutColRatio')}</th>
                    <th>{L('psOutColWhere')}</th>
                    <th className="num">{L('psOutColDate')}</th>
                  </tr>
                </thead>
                <tbody>
                  {visibleOutliers.map((o, idx) => {
                    const unitLbl = formatPriceUnit(o.std_unit, lang)
                    const unitNote = o.raw_unit_name && o.raw_unit_name.trim().toLowerCase() !== o.std_unit
                      ? `${o.raw_unit_name} → ${unitLbl}`
                      : unitLbl
                    return (
                      <tr key={`${o.doc_id}-${o.ingredient_name}-${idx}`}>
                        <td>
                          <div className="ps-ing-text">
                            <span className="ps-ing-name"><HuName text={o.ingredient_name} entityType="ingredient" /></span>
                            <span className="muted small">{unitNote}</span>
                          </div>
                        </td>
                        <td className="num ps-nowrap">
                          <b className="text-bad">{formatUnitAmount(o.norm_price, lang)}</b>
                          <span className="muted small"> / {formatUnitAmount(o.median_price, lang)}</span>
                        </td>
                        <td className="num ps-nowrap">
                          <Badge tone="bad">{formatOutlierRatio(o.ratio, lang)}</Badge>
                        </td>
                        <td>
                          <div className="ps-ing-text">
                            <span>{o.warehouse_name ?? '—'}</span>
                            <span className="muted small">{formatSupplierName(o.supplier_name, lang)}</span>
                          </div>
                        </td>
                        <td className="num ps-nowrap">
                          <div>{fmtShortDate(o.purchase_date)}</div>
                          <div className="muted small">{huf(o.line_total_net, lang)}</div>
                        </td>
                      </tr>
                    )
                  })}
                </tbody>
              </table>
            </div>

            <div className="ps-mobile">
              {visibleOutliers.map((o, idx) => {
                const unitLbl = formatPriceUnit(o.std_unit, lang)
                const unitNote = o.raw_unit_name && o.raw_unit_name.trim().toLowerCase() !== o.std_unit
                  ? `${o.raw_unit_name} → ${unitLbl}`
                  : unitLbl
                return (
                  <div className="ps-item" key={`${o.doc_id}-${o.ingredient_name}-${idx}`}>
                    <div className="ps-item-top">
                      <span className="ps-ing-name"><HuName text={o.ingredient_name} entityType="ingredient" /></span>
                      <Badge tone="bad">{formatOutlierRatio(o.ratio, lang)}</Badge>
                    </div>
                    <div className="ps-item-mid">
                      <span className="ps-price-flow">
                        <b className="text-bad">{formatUnitAmount(o.norm_price, lang)}</b>
                        <span className="muted small">/ {formatUnitAmount(o.median_price, lang)}</span>
                        <span className="ps-unit-pill">{unitNote}</span>
                      </span>
                      <span className="small ps-nowrap">{huf(o.line_total_net, lang)}</span>
                    </div>
                    <div className="ps-item-foot">
                      <span className="muted small">
                        {[o.warehouse_name, formatSupplierName(o.supplier_name, lang)].filter(Boolean).join(' · ')}
                      </span>
                      <span className="muted small ps-item-date">{fmtShortDate(o.purchase_date)}</span>
                    </div>
                  </div>
                )
              })}
            </div>
          </>
        )}
      </Card>
    </>
  )
}
