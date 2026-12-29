import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { BookOpen, ClipboardList, Factory, Globe, Boxes, LogOut, MoreVertical, Check } from 'lucide-react'
import * as api from '@/lib/api'
import { useAuth } from '@/lib/auth'
import { useI18n, itemName, LANGS, type Lang } from '@/lib/i18n'
import { Empty } from '@/ui/primitives'
import { Sheet } from '@/ui/Sheet'
import { ProduceTab } from './ProduceTab'
import { StockTab } from './StockTab'
import { StocktakeTab } from './StocktakeTab'
import { SopSheet } from './SopSheet'
import type { MessageKey } from '@/lib/i18n/en'

type Tab = 'produce' | 'stock' | 'stocktake'

const TABS: { id: Tab; icon: typeof Factory; label: MessageKey }[] = [
  { id: 'produce', icon: Factory, label: 'prod.navProduce' },
  { id: 'stock', icon: Boxes, label: 'prod.navStock' },
  { id: 'stocktake', icon: ClipboardList, label: 'prod.navStocktake' },
]

export default function ProducePage() {
  const { t, lang, setLang } = useI18n()
  const { profile, role, signOut } = useAuth()
  const [tab, setTab] = useState<Tab>('produce')
  const [sop, setSop] = useState(false)
  const [menu, setMenu] = useState(false)

  // The role is auto-bound to the central kitchen; fall back to a lookup for a
  // manager/admin whose own location isn't central so receiving/stocktake still work.
  const locs = useQuery({ queryKey: ['locations', 'central'], queryFn: () => api.listLocations(), staleTime: 300_000 })
  const central = useMemo(() => {
    if (profile?.location?.is_central && profile.location_id) {
      return { id: profile.location_id, name: itemName(lang, profile.location) }
    }
    const c = (locs.data ?? []).find(l => l.is_central)
    return c ? { id: c.id, name: itemName(lang, c) } : null
  }, [profile, locs.data, lang])

  const centralId = central?.id ?? null
  const locationName = central?.name ?? t('prod.central')

  if (!locs.isPending && !central) {
    return (
      <div className="produce-app">
        <div className="produce-body center">
          <Empty icon={<Factory size={30} />} title={t('prod.noCentral')}>{t('prod.noCentralHint')}</Empty>
        </div>
      </div>
    )
  }

  const titleKey: MessageKey = tab === 'produce' ? 'prod.navProduce' : tab === 'stock' ? 'prod.navStock' : 'prod.navStocktake'
  const subKey: MessageKey = tab === 'produce' ? 'prod.subProduce' : tab === 'stock' ? 'prod.subStock' : 'prod.subStocktake'

  return (
    <div className="produce-app">
      <div className="produce-status">
        <span className="ps-loc"><Factory size={13} /> {locationName}</span>
        <span className="ps-role">{role ? t(`role.${role}` as MessageKey) : ''}</span>
      </div>

      <header className="produce-head">
        <div className="ph-title">
          <h1>{t(titleKey)}</h1>
          <p>{t(subKey)}</p>
        </div>
        <div className="ph-actions">
          <button type="button" className="ph-btn" onClick={() => setSop(true)} aria-label={t('prod.sop')}>
            <BookOpen size={18} /><span>{t('prod.sop')}</span>
          </button>
          <button type="button" className="ph-btn icon" onClick={() => setMenu(true)} aria-label={t('prod.menu')}>
            <MoreVertical size={20} />
          </button>
        </div>
      </header>

      <main className="produce-body">
        {tab === 'produce' && <ProduceTab locationName={locationName} />}
        {tab === 'stock' && <StockTab centralId={centralId} locationName={locationName} />}
        {tab === 'stocktake' && <StocktakeTab centralId={centralId} />}
      </main>

      <nav className="produce-nav" aria-label={t('prod.sop')}>
        {TABS.map(x => {
          const Icon = x.icon
          return (
            <button key={x.id} type="button" className={`pn-tab${tab === x.id ? ' on' : ''}`}
              aria-current={tab === x.id} onClick={() => setTab(x.id)}>
              <Icon size={22} /><span>{t(x.label)}</span>
            </button>
          )
        })}
      </nav>

      <SopSheet open={sop} onClose={() => setSop(false)} />

      <Sheet open={menu} onClose={() => setMenu(false)} size="sm" title={t('prod.menu')}>
        <div className="menu-section">
          <div className="menu-label"><Globe size={15} /> {t('prod.language')}</div>
          <div className="lang-grid">
            {LANGS.map(l => (
              <button key={l.code} type="button" className={`lang-opt${lang === l.code ? ' on' : ''}`}
                onClick={() => setLang(l.code as Lang)}>
                {l.label}{lang === l.code && <Check size={15} />}
              </button>
            ))}
          </div>
        </div>
        <button type="button" className="menu-item danger" onClick={() => void signOut()}>
          <LogOut size={16} /> {t('shell.signOut')}
        </button>
      </Sheet>
    </div>
  )
}
