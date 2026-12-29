import { useMemo, useState } from 'react'
import { AlertTriangle, ArrowRight } from 'lucide-react'
import type { Lang } from '@/lib/i18n'
import { fmtShortDate, formatSupplierName, huf } from '@/lib/format'
import type { PriceAlert, PriceAlertMeta, PriceOutlier } from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented } from '@/ui/primitives'
import type { L } from './labels'
import {
  filterPriceAlerts,
  formatOutlierRatio,
  formatPriceUnit,
  formatSignedHuf,
  formatSignedPct,
  formatSupplierLabel,
  formatUnitAmount,
  summarizePriceAlerts,
  type AlertFilterMode,
} from './priceAlerts'

const OUTLIER_PREVIEW_LIMIT = 8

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

  const summary = useMemo(() => summarizePriceAlerts(alerts, outliers), [alerts, outliers])
  const visibleAlerts = useMemo(() => filterPriceAlerts(alerts, mode), [alerts, mode])
  const visibleOutliers = showAllOutliers ? outliers : outliers.slice(0, OUTLIER_PREVIEW_LIMIT)

  return (
    <>
      {/* Main Price-Rise Alerts card (ranked by est. 90-day extra cost Ft) */}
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
        <p className="muted small ps-hint">{L('psRulesHint')}</p>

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
                    <th className="num">{L('psColImpact')}</th>
                    <th>{L('psColSupplier')}</th>
                  </tr>
                </thead>
                <tbody>
                  {visibleAlerts.map((a, idx) => {
                    const unitLbl = formatPriceUnit(a.std_unit, lang)
                    const supLbl = formatSupplierLabel(a, lang)
                    return (
                      <tr key={`${a.ingredient_name}-${a.std_unit}-${idx}`}>
                        <td>
                          <div className="ps-ing-cell">
                            <span className={`sev-${a.severity}`} aria-hidden>●</span>
                            <div className="ps-ing-text">
                              <span className="ps-ing-name">{a.ingredient_name}</span>
                              <span className="muted small">
                                {fmtShortDate(a.last_at)} · {L('psPriorDays').replace('{n}', String(a.prior_days))}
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
                    )
                  })}
                </tbody>
              </table>
            </div>

            {/* Mobile card list (< 720px, zero horizontal scroll at 360/390px) */}
            <div className="ps-mobile">
              {visibleAlerts.map((a, idx) => {
                const unitLbl = formatPriceUnit(a.std_unit, lang)
                const supLbl = formatSupplierLabel(a)
                return (
                  <div className="ps-item" key={`${a.ingredient_name}-${a.std_unit}-${idx}`}>
                    <div className="ps-item-top">
                      <div className="ps-item-title">
                        <span className={`sev-${a.severity}`} aria-hidden>●</span>
                        <span className="ps-ing-name">{a.ingredient_name}</span>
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
                      <span className="muted small ps-item-date">{fmtShortDate(a.last_at)}</span>
                    </div>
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
                            <span className="ps-ing-name">{o.ingredient_name}</span>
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
                      <span className="ps-ing-name">{o.ingredient_name}</span>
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
