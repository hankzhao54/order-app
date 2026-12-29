import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ChevronDown, ChevronUp, Info } from 'lucide-react'
import { fmtShortDate, formatNumber, huf, hufUnit, num } from '@/lib/format'
import { useI18n } from '@/lib/i18n'
import * as an from '@/lib/analytics'
import { Badge, Button, Card, Empty, Segmented, Skeleton, Stat } from '@/ui/primitives'
import { HuName } from '@/ui/HuName'
import type { L } from './labels'
import { shareOfBookPct } from './valuationGuardrails'

interface Props {
  L: L
  scope: an.ScopeInfo
  all: boolean
  setAll: (v: boolean) => void
  guardrails: an.ValuationGuardrails
}

/**
 * Item 46 — Inventory Valuation Guardrails Panel:
 *   1. Ongoing neutral/amber notice banner (FruitSys daily deduction inactive since 2024-2025;
 *      Order App recipe+stocktake replacement is PLANNED, not yet active). Never a red alarm.
 *   2. Relabeled "Book valuation (unverified)" side-by-side with:
 *        - Layer 1: Estimate excluding obvious price/batch errors (Rules A + B)
 *        - Layer 2: Strict floor also excluding long-term un-deducted buildup (Rule C)
 *   3. De-duplicated DQ flag counts per (warehouse, material).
 *   4. Expandable, paginated detail list of isolated anomalies by rule layer.
 *   5. Per-warehouse side-by-side comparison table (mobile-safe horizontal scroll inside card).
 */
export function ValuationGuardrailsPanel({ L, scope, all, setAll, guardrails: g }: Props) {
  const { lang } = useI18n()
  const [showAnomalies, setShowAnomalies] = useState(false)
  const [layer, setLayer] = useState<an.ValuationAnomalyLayer>('ab')
  const [limit, setLimit] = useState(50)

  const anomalies = useQuery({
    queryKey: ['an', 'vg-anom', all, layer, limit],
    enabled: showAnomalies,
    queryFn: () => an.getValuationAnomalies({ all, layer, limit }),
  })

  const l1 = g.layer1_ab
  const l2 = g.layer2_c
  const dq = g.dq_dedup
  const snapLabel = g.snapshot_date ? fmtShortDate(g.snapshot_date) : '—'
  const lastFog = g.daily_deduction.last_fogyas_date
  const bannerBody = lastFog
    ? L('vgBannerBody').replace('{date}', fmtShortDate(lastFog))
    : L('vgBannerBodyNoDate')

  const abPct = shareOfBookPct(l1.isolated_value, g.book_total)
  const cPct = shareOfBookPct(l2.additional_value, g.book_total)

  const switchScope = (v: 'core' | 'all') => {
    setAll(v === 'all')
    setLimit(50)
  }

  return (
    <div className="vg-wrap">
      {/* 1. Ongoing neutral/amber info banner (NOT a red error alert) */}
      <div className="note note-warn vg-banner" role="note">
        <Info size={18} aria-hidden />
        <div>
          <div className="vg-banner-title">{L('vgBannerTitle')}</div>
          <div className="vg-banner-body">{bannerBody}</div>
        </div>
      </div>

      {/* Scope switch (admin only: Core 5 vs All 11) */}
      {scope.is_admin && (
        <div className="toolbar wrap" style={{ marginBottom: 10 }}>
          <span className="muted small">{L('asOf')} {snapLabel}</span>
          <span className="grow" />
          <Segmented
            size="sm"
            value={all ? 'all' : 'core'}
            onChange={switchScope}
            options={[
              { value: 'core', label: L('core5') },
              { value: 'all', label: L('all11') },
            ]}
          />
        </div>
      )}

      {/* 2. Side-by-side dual/layered KPI cards */}
      <div className="stats vg-stats">
        <Stat
          tone="warn"
          value={huf(g.book_total)}
          label={`${L('vgBookCard')} · ${L('asOf')} ${snapLabel}`}
        />
        <Stat
          tone="ok"
          value={huf(l1.estimated_value)}
          label={
            <>
              <div>{L('vgEstAbCard')}</div>
              <div className="vg-stat-sub">
                {L('vgEstAbSub')
                  .replace('{n}', num(l1.isolated_lines))
                  .replace('{v}', huf(l1.isolated_value))}
                {abPct != null && ` (${formatNumber(abPct, { maxDecimals: 1, lang })}%)`}
              </div>
            </>
          }
        />
        <Stat
          tone="neutral"
          value={huf(l2.estimated_after_abc)}
          label={
            <>
              <div>{L('vgEstAbcCard')}</div>
              <div className="vg-stat-sub">
                {L('vgEstAbcSub')
                  .replace('{n}', num(l2.additional_lines))
                  .replace('{v}', huf(l2.additional_value))}
                {cPct != null && ` (${formatNumber(cPct, { maxDecimals: 1, lang })}%)`}
              </div>
            </>
          }
        />
      </div>

      {/* Unverified valuation caveat */}
      <p className="note note-info vg-hint">
        <Info size={16} aria-hidden />
        <span>
          <b>{L('vgUnverifiedHint')}</b> {L('vgLayerExplain')}
        </span>
      </p>

      {/* 3. Layered rule pills + de-duplicated DQ summary + reveal toggle */}
      <Card className="vg-rules-card">
        <div className="vg-rules">
          <div className="vg-rule-pill">
            <Badge tone="warn">A</Badge>
            <span className="vg-rule-name">{L('vgRuleA')}</span>
            <b>{L('vgLinesCount').replace('{n}', num(l1.rule_a_lines))}</b>
            <span className="muted small">{huf(l1.rule_a_value)}</span>
          </div>
          <div className="vg-rule-pill">
            <Badge tone="warn">B</Badge>
            <span className="vg-rule-name">{L('vgRuleB')}</span>
            <b>{L('vgLinesCount').replace('{n}', num(l1.rule_b_lines))}</b>
            <span className="muted small">{huf(l1.rule_b_value)}</span>
          </div>
          <div className="vg-rule-pill">
            <Badge tone="info">C</Badge>
            <span className="vg-rule-name">{L('vgRuleC')}</span>
            <b>{L('vgLinesCount').replace('{n}', num(l2.additional_lines))}</b>
            <span className="muted small">{huf(l2.additional_value)}</span>
          </div>
        </div>

        <div className="vg-dedup-row">
          <span className="muted small">
            {L('vgDqDedupNote')
              .replace('{d}', num(dq.dedup_items))
              .replace('{r}', num(dq.raw_flags))
              .replace('{ed}', num(dq.extreme_value_dedup))
              .replace('{er}', num(dq.extreme_value_raw))}
          </span>
          <Button
            size="sm"
            variant="secondary"
            icon={showAnomalies ? <ChevronUp size={15} /> : <ChevronDown size={15} />}
            onClick={() => { setShowAnomalies(s => !s); setLimit(50) }}
          >
            {showAnomalies
              ? L('vgHideAnomalies')
              : L('vgShowAnomalies').replace('{n}', num(l1.isolated_lines))}
          </Button>
        </div>

        {showAnomalies && (
          <div className="vg-anom-drawer">
            <div className="toolbar wrap" style={{ marginBottom: 10 }}>
              <Segmented
                size="sm"
                value={layer}
                onChange={v => { setLayer(v); setLimit(50) }}
                options={[
                  { value: 'ab', label: L('vgTabAb').replace('{n}', num(l1.isolated_lines)) },
                  { value: 'a', label: L('vgTabA').replace('{n}', num(l1.rule_a_lines)) },
                  { value: 'b', label: L('vgTabB').replace('{n}', num(l1.rule_b_lines)) },
                  { value: 'c', label: L('vgTabC').replace('{n}', num(l2.additional_lines)) },
                ]}
              />
            </div>

            {anomalies.isPending ? (
              <Skeleton rows={4} />
            ) : !(anomalies.data?.rows ?? []).length ? (
              <Empty title={L('vgNoAnomalies')} />
            ) : (
              <>
                <div className="table-wrap vg-inner-scroll">
                  <table className="table compact">
                    <thead>
                      <tr>
                        <th>{L('vgColRules')}</th>
                        <th>{L('byWarehouse')}</th>
                        <th>{L('ingredient')}</th>
                        <th className="num">{L('qty')}</th>
                        <th className="num">{L('vgColUnitPrice')}</th>
                        <th className="num">{L('vgColBook')}</th>
                        <th className="num">{layer === 'b' ? L('vgColRatio') : L('vgColIn90')}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {(anomalies.data?.rows ?? []).map((r, idx) => (
                        <tr key={`${r.warehouse_id}:${r.ingredient_name}:${idx}`}>
                          <td className="nowrap">
                            <span className="vg-rule-tags">
                              {r.rules.map(code => (
                                <Badge key={code} tone={code === 'C' ? 'info' : 'warn'}>{code}</Badge>
                              ))}
                            </span>
                          </td>
                          <td>{r.warehouse_name ?? r.warehouse_id}</td>
                          <td>
                            <div className="vg-ing-name"><HuName text={r.ingredient_name} entityType="ingredient" /></div>
                            {r.group_name && <div className="muted small"><HuName text={r.group_name} entityType="ingredient_group" /></div>}
                          </td>
                          <td className="num">{num(r.qty, 2, lang)} <span className="muted small">{r.unit}</span></td>
                          <td className="num">{r.qty > 0 ? hufUnit(r.valuation_unit_price, lang) : '—'}</td>
                          <td className="num"><b>{huf(r.book_value, lang)}</b></td>
                          <td className="num muted small">
                            {layer === 'b'
                              ? (r.batch_max_ratio != null ? `${formatNumber(r.batch_max_ratio, { maxDecimals: 1, lang })}×` : '—')
                              : (r.batch_max_ratio != null && layer === 'ab'
                                  ? `${formatNumber(r.batch_max_ratio, { maxDecimals: 1, lang })}×`
                                  : `${num(r.incoming_90d, 2, lang)} ${r.unit ?? ''}`)}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
                {(anomalies.data?.total ?? 0) > (anomalies.data?.rows ?? []).length && (
                  <div className="center" style={{ marginTop: 10 }}>
                    <Button size="sm" variant="secondary" onClick={() => setLimit(l => Math.min(500, l + 100))}>
                      {L('vgShowMore')}
                    </Button>
                  </div>
                )}
              </>
            )}
          </div>
        )}
      </Card>

      {/* 4. Per-warehouse side-by-side comparison table */}
      <Card className="vg-wh-card">
        <b>{L('vgWhCompare')}</b>
        <div className="table-wrap vg-inner-scroll" style={{ marginTop: 8 }}>
          <table className="table">
            <thead>
              <tr>
                <th>{L('byWarehouse')}</th>
                <th className="num">{L('vgColBook')}</th>
                <th className="num">{L('vgColEstAb')}</th>
                <th className="num">{L('vgColIsoAb')}</th>
                <th className="num">{L('vgColIsoC')}</th>
                <th className="num">{L('vgColEstAbc')}</th>
                <th className="num">{L('negative')}</th>
              </tr>
            </thead>
            <tbody>
              {g.by_warehouse.map(w => (
                <tr key={w.warehouse_id}>
                  <td>
                    <span>{w.warehouse_name ?? w.warehouse_id}</span>
                    {w.is_external_pos && <> <span className="an-badge-ext">{L('externalPos')}</span></>}
                    {w.is_central_kitchen && <> <Badge tone="info">{L('vgCentralKitchen')}</Badge></>}
                  </td>
                  <td className="num muted">{huf(w.book_value)}</td>
                  <td className="num"><b>{huf(w.est_excl_ab)}</b></td>
                  <td className={`num ${w.ab_lines ? 'text-warn' : 'muted'}`}>
                    {w.ab_lines ? `${num(w.ab_lines)} (${huf(w.ab_value)})` : '—'}
                  </td>
                  <td className="num muted">
                    {w.c_only_lines ? `${num(w.c_only_lines)}` : '—'}
                  </td>
                  <td className="num">{huf(w.est_excl_abc)}</td>
                  <td className={`num ${w.negative_lines ? 'text-warn' : 'muted'}`}>
                    {w.negative_lines || '—'}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>
    </div>
  )
}
