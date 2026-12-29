import { useEffect, useState } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import * as api from '@/lib/api'
import { useI18n } from '@/lib/i18n'
import { useCompanyInfo, useCutoff } from '@/lib/refdata'
import type { CompanyInfo } from '@/lib/delivery'
import { QK } from '@/lib/useAction'
import { productionWeek } from '@/lib/dates'
import { fmtDate } from '@/lib/format'
import { useFeedback } from '@/ui/feedback'
import { Button, Card, Field, Input, PageHeader, Select, Skeleton } from '@/ui/primitives'
import type { CutoffConfig } from '@/lib/types'

function weekdayLocale(lang: string): string {
  return lang === 'hu' ? 'hu-HU' : lang === 'zh' ? 'zh-CN' : 'en-GB'
}

export default function SettingsPage() {
  const { t, lang } = useI18n()
  const fb = useFeedback()
  const qc = useQueryClient()
  const cutoff = useCutoff()
  const [cfg, setCfg] = useState<CutoffConfig | null>(null)
  const [busy, setBusy] = useState(false)
  useEffect(() => { if (cutoff.data && !cfg) setCfg(cutoff.data) }, [cutoff.data, cfg])
  if (!cfg) return <div className="page"><Skeleton rows={3} /></div>

  const days = [1, 2, 3, 4, 5, 6, 7]
  const dayName = (d: number) => new Intl.DateTimeFormat(weekdayLocale(lang), { weekday: 'long' }).format(new Date(Date.UTC(2024, 0, d)))
  async function save() {
    setBusy(true)
    try {
      await api.saveCutoff(cfg!)
      qc.invalidateQueries({ queryKey: QK.cutoff })
      api.logAudit('settings.cutoff', 'order_cutoff', cfg as unknown as Record<string, unknown>)
      fb.ok(t('common.saved'))
    } catch (e) { fb.error(e) } finally { setBusy(false) }
  }

  return (
    <div className="page">
      <PageHeader title={t('settings.title')} />
      <Card>
        <h3 className="card-title">{t('settings.cutoff')}</h3>
        <p className="muted small">{t('settings.cutoffHint')}</p>
        <label className="check"><input type="checkbox" checked={cfg.enabled} onChange={e => setCfg({ ...cfg, enabled: e.target.checked })} /> {t('settings.enabled')}</label>
        <div className="form-grid">
          <Field label={t('settings.weekday')}>
            <Select value={cfg.weekday} disabled={!cfg.enabled} onChange={e => setCfg({ ...cfg, weekday: Number(e.target.value) })}>
              {days.map(d => <option key={d} value={d}>{dayName(d)}</option>)}
            </Select>
          </Field>
          <Field label={t('settings.time')} hint="Europe/Budapest">
            <Input type="time" disabled={!cfg.enabled} value={`${String(cfg.hour).padStart(2, '0')}:${String(cfg.minute).padStart(2, '0')}`}
              onChange={e => { const [h, m] = e.target.value.split(':').map(Number); setCfg({ ...cfg, hour: h || 0, minute: m || 0 }) }} />
          </Field>
        </div>
        <p className="note note-info">{t('settings.preview', { week: fmtDate(productionWeek(cfg)) })}</p>
        <Button variant="primary" loading={busy} onClick={save}>{t('common.save')}</Button>
      </Card>
      <ActivityCard />
      <CompanyCard />
    </div>
  )
}

/** Inactive-inventory threshold (days with no movement before stock is shown as inactive). */
function ActivityCard() {
  const { t } = useI18n()
  const fb = useFeedback()
  const qc = useQueryClient()
  const [days, setDays] = useState<string>('')
  const [loaded, setLoaded] = useState(false)
  const [busy, setBusy] = useState(false)
  useEffect(() => {
    if (!loaded) api.getInactiveThreshold().then(d => { setDays(String(d)); setLoaded(true) }).catch(() => setLoaded(true))
  }, [loaded])
  if (!loaded) return null
  const n = Number(days)
  const valid = Number.isInteger(n) && n >= 1 && n <= 3650
  async function save() {
    if (!valid) { fb.toast(t('settings.thresholdRange'), 'bad'); return }
    setBusy(true)
    try {
      await api.saveInactiveThreshold(n)
      qc.invalidateQueries({ queryKey: ['inventory', 'activity'] })
      qc.invalidateQueries({ queryKey: ['an', 'inv'] })
      api.logAudit('settings.inventory_activity', 'inventory_activity', { threshold_days: n })
      fb.ok(t('common.saved'))
    } catch (e) { fb.error(e) } finally { setBusy(false) }
  }
  return (
    <Card>
      <h3 className="card-title">{t('settings.activity')}</h3>
      <p className="muted small">{t('settings.activityHint')}</p>
      <div className="form-grid">
        <Field label={t('settings.threshold')} hint={t('settings.thresholdRange')}>
          <div className="row gap-1">
            <Input type="number" min={1} max={3650} step={1} inputMode="numeric" value={days}
              onChange={e => setDays(e.target.value)} style={{ maxWidth: 120 }} />
            <span className="muted">{t('settings.thresholdUnit')}</span>
          </div>
        </Field>
      </div>
      <Button variant="primary" loading={busy} disabled={!valid} onClick={save}>{t('common.save')}</Button>
    </Card>
  )
}

/** Sender block of the delivery notes + the delivery weekday. */
function CompanyCard() {
  const { t, lang } = useI18n()
  const fb = useFeedback()
  const qc = useQueryClient()
  const company = useCompanyInfo()
  const [v, setV] = useState<CompanyInfo | null>(null)
  const [busy, setBusy] = useState(false)
  useEffect(() => { if (company.data && !v) setV(company.data) }, [company.data, v])
  if (!v) return null
  const dayName = (d: number) => new Intl.DateTimeFormat(weekdayLocale(lang), { weekday: 'long' }).format(new Date(Date.UTC(2024, 0, d)))
  const set = (k: keyof CompanyInfo) => (e: { target: { value: string } }) => setV({ ...v, [k]: e.target.value })
  async function save() {
    setBusy(true)
    try {
      await api.saveCompanyInfo(v!)
      qc.invalidateQueries({ queryKey: QK.company })
      api.logAudit('settings.company', 'company_info', v as unknown as Record<string, unknown>)
      fb.ok(t('common.saved'))
    } catch (e) { fb.error(e) } finally { setBusy(false) }
  }
  return (
    <Card>
      <h3 className="card-title">{t('settings.company')}</h3>
      <p className="muted small">{t('settings.companyHint')}</p>
      <div className="form-grid">
        <Field label={t('settings.companyName')}><Input value={v.name ?? ''} onChange={set('name')} /></Field>
        <Field label={t('settings.companyAddress')}><Input value={v.address ?? ''} onChange={set('address')} /></Field>
        <Field label={t('settings.taxNo')}><Input value={v.tax_no ?? ''} onChange={set('tax_no')} /></Field>
        <Field label={t('settings.regNo')}><Input value={v.reg_no ?? ''} onChange={set('reg_no')} /></Field>
        <Field label={t('settings.phone')}><Input type="tel" value={v.phone ?? ''} onChange={set('phone')} /></Field>
        <Field label={t('settings.email')}><Input type="email" value={v.email ?? ''} onChange={set('email')} /></Field>
        <Field label={t('settings.deliveryDay')} hint={t('settings.deliveryDayHint')}>
          <Select value={v.delivery_weekday ?? 4} onChange={e => setV({ ...v, delivery_weekday: Number(e.target.value) })}>
            {[1, 2, 3, 4, 5, 6, 7].map(d => <option key={d} value={d}>{dayName(d)}</option>)}
          </Select>
        </Field>
      </div>
      <Button variant="primary" loading={busy} onClick={save}>{t('common.save')}</Button>
    </Card>
  )
}
