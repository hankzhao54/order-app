import { useState } from 'react'
import { RefreshCw } from 'lucide-react'
import { applyUpdate, useUpdateReady } from '@/lib/pwa'
import { useT } from '@/lib/i18n'

/** Small bar shown when a new version is waiting. It also switches by itself once the app is in the background. */
export function UpdateBar() {
  const t = useT()
  const ready = useUpdateReady()
  const [busy, setBusy] = useState(false)
  if (!ready) return null
  return (
    <div className="update-bar" role="status">
      <RefreshCw size={16} />
      <span className="grow">{t('update.ready')}</span>
      <button type="button" disabled={busy} onClick={() => { setBusy(true); void applyUpdate() }}>{t('update.now')}</button>
    </div>
  )
}
