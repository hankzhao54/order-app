import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { MapPin, Plus } from 'lucide-react'
import * as api from '@/lib/api'
import { useI18n } from '@/lib/i18n'
import { QK, useAction } from '@/lib/useAction'
import { Badge, Button, Card, Field, Input, PageHeader, Skeleton } from '@/ui/primitives'
import { Sheet } from '@/ui/Sheet'
import type { Location } from '@/lib/types'
import { BlurInput } from '@/ui/BlurInput'

export default function LocationsPage() {
  const { t } = useI18n()
  const key = [...QK.locations, 'all']
  const q = useQuery({ queryKey: key, queryFn: () => api.listLocations({ includeInactive: true }) })
  const { run } = useAction([QK.locations])
  const [f, setF] = useState({ code: '', name_en: '', name_hu: '', is_central: false })
  const [editing, setEditing] = useState<Location | null>(null)

  async function add() {
    if (!f.code.trim() || !f.name_en.trim()) return
    const r = await run(() => api.createLocation({ code: f.code.trim().toUpperCase(), name_en: f.name_en.trim(), name_hu: f.name_hu.trim() || null, is_central: f.is_central }), { success: t('common.saved') })
    if (r !== undefined) setF({ code: '', name_en: '', name_hu: '', is_central: false })
  }
  return (
    <div className="page">
      <PageHeader title={t('loc.title')} subtitle={t('loc.subtitle')} />
      <Card className="mb-3">
        <div className="row gap-1 wrap">
          <Input className="w-code" placeholder={t('loc.code')} value={f.code} onChange={e => setF({ ...f, code: e.target.value })} />
          <Input placeholder={t('cat.nameEn')} value={f.name_en} onChange={e => setF({ ...f, name_en: e.target.value })} />
          <Input placeholder={t('cat.nameHu')} value={f.name_hu} onChange={e => setF({ ...f, name_hu: e.target.value })} />
          <label className="check"><input type="checkbox" checked={f.is_central} onChange={e => setF({ ...f, is_central: e.target.checked })} /> {t('loc.central')}</label>
          <Button variant="primary" icon={<Plus size={16} />} disabled={!f.code.trim() || !f.name_en.trim()} onClick={add}>{t('common.add')}</Button>
        </div>
      </Card>
      {q.isPending ? <Skeleton rows={5} /> : (
        <Card className="table-wrap">
          <table className="table">
            <thead><tr><th className="w-sm">{t('loc.code')}</th><th>{t('cat.nameEn')}</th><th>{t('cat.nameHu')}</th><th>{t('loc.delivery')}</th><th /><th className="w-sm">{t('cat.active')}</th></tr></thead>
            <tbody>
              {(q.data ?? []).map(l => (
                <tr key={l.id} className={l.is_active ? '' : 'row-muted'}>
                  <td className="mono">{l.code}</td>
                  <td><BlurInput value={l.name_en} onCommit={v => v.trim() && run(() => api.updateLocation(l.id, { name_en: v.trim() }))} /></td>
                  <td><BlurInput value={l.name_hu || ''} onCommit={v => run(() => api.updateLocation(l.id, { name_hu: v.trim() || null }))} /></td>
                  <td>{!l.is_central && (
                    <Button size="sm" variant="ghost" icon={<MapPin size={15} />} onClick={() => setEditing(l)}>
                      <span className="ellipsis">{l.address || t('loc.addAddress')}</span>
                    </Button>
                  )}</td>
                  <td>{l.is_central && <Badge tone="accent">{t('loc.central')}</Badge>}</td>
                  <td><input type="checkbox" checked={l.is_active} onChange={e => run(() => api.updateLocation(l.id, { is_active: e.target.checked }))} /></td>
                </tr>
              ))}
            </tbody>
          </table>
        </Card>
      )}
      <p className="muted small">{t('loc.foot')}</p>
      {editing && <DeliverySheet loc={editing} onClose={() => setEditing(null)}
        onSave={async patch => { const r = await run(() => api.updateLocation(editing.id, patch), { success: t('common.saved') }); if (r !== undefined) setEditing(null) }} />}
    </div>
  )
}

/** Where deliveries to this store go — printed on the delivery note. */
function DeliverySheet({ loc, onClose, onSave }: {
  loc: Location; onClose: () => void
  onSave: (p: Pick<Location, 'address' | 'contact_person' | 'phone' | 'delivery_notes'>) => void
}) {
  const { t } = useI18n()
  const [v, setV] = useState({ address: loc.address ?? '', contact_person: loc.contact_person ?? '', phone: loc.phone ?? '', delivery_notes: loc.delivery_notes ?? '' })
  const clean = (x: string) => x.trim() || null
  return (
    <Sheet open onClose={onClose} title={`${loc.name_hu || loc.name_en} — ${t('loc.delivery')}`}
      footer={<><Button variant="ghost" onClick={onClose}>{t('common.cancel')}</Button><span className="grow" />
        <Button variant="primary" onClick={() => onSave({ address: clean(v.address), contact_person: clean(v.contact_person), phone: clean(v.phone), delivery_notes: clean(v.delivery_notes) })}>{t('common.save')}</Button></>}>
      <div className="stack">
        <p className="muted small">{t('loc.deliveryHint')}</p>
        <Field label={t('loc.address')}><Input value={v.address} onChange={e => setV({ ...v, address: e.target.value })} placeholder="1011 Budapest, …" /></Field>
        <div className="form-grid">
          <Field label={t('loc.contact')}><Input value={v.contact_person} onChange={e => setV({ ...v, contact_person: e.target.value })} /></Field>
          <Field label={t('settings.phone')}><Input type="tel" value={v.phone} onChange={e => setV({ ...v, phone: e.target.value })} /></Field>
        </div>
        <Field label={t('loc.deliveryNotes')} hint={t('loc.deliveryNotesHint')}><Input value={v.delivery_notes} onChange={e => setV({ ...v, delivery_notes: e.target.value })} /></Field>
      </div>
    </Sheet>
  )
}
