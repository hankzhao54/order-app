import { useEffect, useMemo, useState, type ReactNode } from 'react'
import { Link, useLocation, useNavigate } from 'react-router'
import { LogOut, Moon, Sun, Languages, HelpCircle, MoreHorizontal, MapPin, SlidersHorizontal, Eye } from 'lucide-react'
import { useAuth } from '@/lib/auth'
import { navFor, navGroupsFor, type NavItem } from '@/lib/permissions'
import { LANGS, useI18n } from '@/lib/i18n'
import { NavIcon } from '@/ui/Icon'
import { Sheet } from '@/ui/Sheet'
import type { MessageKey } from '@/lib/i18n/en'
import { displayUsername } from '@/lib/username'

function useTheme() {
  const [dark, setDark] = useState(() => document.documentElement.dataset.theme === 'dark')
  useEffect(() => {
    document.documentElement.dataset.theme = dark ? 'dark' : 'light'
    try { localStorage.setItem('theme', dark ? 'dark' : 'light') } catch { /* ignore */ }
  }, [dark])
  return [dark, setDark] as const
}

const HIDDEN_KEY = 'nav.hidden.v1'

// Admin-only: remember which modules the owner chose to hide from the nav. Hiding only affects the
// nav chrome — every route stays reachable by URL and the server still enforces permissions.
function useHiddenModules(enabled: boolean) {
  const [hidden, setHidden] = useState<Set<string>>(() => {
    try {
      const raw = localStorage.getItem(HIDDEN_KEY)
      return new Set<string>(raw ? (JSON.parse(raw) as string[]) : [])
    } catch { return new Set<string>() }
  })
  useEffect(() => {
    if (!enabled) return
    try { localStorage.setItem(HIDDEN_KEY, JSON.stringify([...hidden])) } catch { /* ignore */ }
  }, [hidden, enabled])
  return [hidden, setHidden] as const
}

export function AppShell({ children }: { children: ReactNode }) {
  const { role, profile, email, signOut } = useAuth()
  const { t, lang, setLang } = useI18n()
  const [dark, setDark] = useTheme()
  const [more, setMore] = useState(false)
  const [customize, setCustomize] = useState(false)
  const nav = useNavigate()
  const loc = useLocation()
  useEffect(() => setMore(false), [loc.pathname])

  // Active-state matcher. Analytics tab entries share the /analytics path, so they match on the
  // ?tab= value instead; /admin matches exactly (its children are separate admin pages).
  const curTab = new URLSearchParams(loc.search).get('tab') || 'overview'
  const isActive = (i: NavItem) => {
    if (i.tab) return loc.pathname === '/analytics' && curTab === i.tab
    const base = i.to.split('?')[0]
    if (base === '/admin') return loc.pathname === '/admin'
    return loc.pathname === base || loc.pathname.startsWith(base + '/')
  }
  const linkCls = (base: string, i: NavItem) => `${base}${isActive(i) ? ' active' : ''}`

  const isAdmin = role === 'admin'
  const [hidden, setHidden] = useHiddenModules(isAdmin)

  const groups = useMemo(() => navGroupsFor(role), [role])
  // Only the owner may hide modules; everyone else always sees their full (already scoped) nav.
  const isHidden = (to: string) => isAdmin && hidden.has(to)
  const hideableTos = useMemo(
    () => groups.filter(g => g.group !== 'business').flatMap(g => g.items.map(i => i.to)),
    [groups],
  )
  const focusBusiness = () => setHidden(new Set(hideableTos))
  const showAll = () => setHidden(new Set())

  const items = navFor(role)
  const BOTTOM_SLOTS = 4
  const primary = items.filter(i => i.primary && !isHidden(i.to)).slice(0, BOTTOM_SLOTS)
  const rest = items.filter(i => !primary.includes(i) && !isHidden(i.to))
  const name = profile?.full_name || displayUsername(email) || ''
  const guide = lang === 'hu' ? '/user-guide-hu.html' : '/user-guide.html'

  const logout = async () => { await signOut(); nav('/login') }

  const Prefs = (
    <div className="prefs">
      <div className="prefs-row">
        <Languages size={16} aria-hidden />
        <div className="seg seg-sm">
          {LANGS.map(l => (
            <button key={l.code} type="button" className={l.code === lang ? 'on' : ''} onClick={() => setLang(l.code)}>{l.label}</button>
          ))}
        </div>
      </div>
      <div className="prefs-row">
        <button type="button" className="btn btn-ghost btn-sm" onClick={() => setDark(d => !d)}>
          {dark ? <Sun size={16} /> : <Moon size={16} />}<span>{dark ? t('shell.light') : t('shell.dark')}</span>
        </button>
        <a className="btn btn-ghost btn-sm" href={guide} target="_blank" rel="noopener"><HelpCircle size={16} /><span>{t('shell.help')}</span></a>
      </div>
    </div>
  )

  // Grouped sidebar links, with group headers. Empty groups (after hiding) collapse away.
  const GroupedNav = (
    <nav className="side-nav">
      {groups.map(g => {
        const visible = g.items.filter(i => !isHidden(i.to))
        if (!visible.length) return null
        return (
          <div key={g.group} className="nav-group">
            <div className="nav-group-head">{t(g.key as MessageKey)}</div>
            {visible.map(i => (
              <Link key={i.to} to={i.to} className={linkCls('side-link', i)}>
                <NavIcon name={i.icon} />
                <span>{t(i.key as MessageKey)}</span>
              </Link>
            ))}
          </div>
        )
      })}
    </nav>
  )

  // Owner's module controls. Always reachable (even when every module is hidden) so there is
  // always a way back to "show all".
  const ModuleControls = isAdmin && (
    <div className="nav-controls">
      <button type="button" className="btn btn-ghost btn-sm" onClick={focusBusiness} title={t('nav.focusHint')}>
        <Eye size={15} /><span>{t('nav.focus')}</span>
      </button>
      <button type="button" className="btn btn-ghost btn-sm" onClick={showAll}>
        <span>{t('nav.showAll')}</span>
      </button>
      <button type="button" className="btn btn-ghost btn-sm" onClick={() => setCustomize(true)} title={t('nav.customize')} aria-label={t('nav.customize')}>
        <SlidersHorizontal size={15} />
      </button>
    </div>
  )

  return (
    <div className="shell">
      <aside className="sidebar">
        <div className="brand"><span className="brand-mark">订</span><span>Order</span></div>
        {ModuleControls}
        {GroupedNav}
        <div className="side-foot">
          {Prefs}
          <div className="who">
            <div className="who-name">{name}</div>
            <div className="who-meta">
              {role && t(`role.${role}` as MessageKey)}
              {profile?.location && <> · <MapPin size={12} /> {profile.location.name_en}</>}
            </div>
            <button type="button" className="btn btn-ghost btn-sm" onClick={logout}><LogOut size={16} /><span>{t('shell.signOut')}</span></button>
          </div>
        </div>
      </aside>

      <header className="topbar">
        <div className="brand"><span className="brand-mark">订</span><span>Order</span></div>
        <div className="topbar-who">
          {profile?.location && <span className="chip-loc"><MapPin size={12} /> {profile.location.name_en}</span>}
        </div>
      </header>

      <main className="main" id="main">{children}</main>

      <nav className="bottom-nav" aria-label="Main">
        {primary.map(i => (
          <Link key={i.to} to={i.to} className={linkCls('bottom-link', i)}>
            <NavIcon name={i.icon} size={22} />
            <span>{t(i.key as MessageKey)}</span>
          </Link>
        ))}
        <button type="button" className="bottom-link" onClick={() => setMore(true)}>
          <MoreHorizontal size={22} />
          <span>{t('shell.more')}</span>
        </button>
      </nav>

      <Sheet open={more} onClose={() => setMore(false)} title={name || t('shell.more')}>
        {rest.length > 0 && (
          <div className="more-grid">
            {rest.map(i => (
              <Link key={i.to} to={i.to} className={linkCls('more-link', i)} onClick={() => setMore(false)}>
                <NavIcon name={i.icon} size={22} />
                <span>{t(i.key as MessageKey)}</span>
              </Link>
            ))}
          </div>
        )}
        {isAdmin && (
          <div className="prefs-row mt-3">
            <button type="button" className="btn btn-ghost btn-sm" onClick={focusBusiness}><Eye size={15} /><span>{t('nav.focus')}</span></button>
            <button type="button" className="btn btn-ghost btn-sm" onClick={showAll}><span>{t('nav.showAll')}</span></button>
            <button type="button" className="btn btn-ghost btn-sm" onClick={() => { setMore(false); setCustomize(true) }}><SlidersHorizontal size={15} /><span>{t('nav.customize')}</span></button>
          </div>
        )}
        {Prefs}
        <button type="button" className="btn btn-secondary btn-block mt-3" onClick={logout}><LogOut size={16} /><span>{t('shell.signOut')}</span></button>
      </Sheet>

      {isAdmin && (
        <Sheet open={customize} onClose={() => setCustomize(false)} title={t('nav.customizeTitle')}>
          <p className="muted small">{t('nav.customizeHint')}</p>
          <div className="prefs-row" style={{ marginBottom: 8 }}>
            <button type="button" className="btn btn-ghost btn-sm" onClick={focusBusiness}><Eye size={15} /><span>{t('nav.focus')}</span></button>
            <button type="button" className="btn btn-ghost btn-sm" onClick={showAll}><span>{t('nav.showAll')}</span></button>
          </div>
          {groups.map(g => (
            <div key={g.group} className="nav-group">
              <div className="nav-group-head">{t(g.key as MessageKey)}</div>
              {g.items.map(i => (
                <label key={i.to} className="row gap-1" style={{ padding: '6px 2px', cursor: 'pointer' }}>
                  <input
                    type="checkbox"
                    checked={!hidden.has(i.to)}
                    onChange={e => setHidden(prev => {
                      const next = new Set(prev)
                      if (e.target.checked) next.delete(i.to); else next.add(i.to)
                      return next
                    })}
                  />
                  <NavIcon name={i.icon} size={18} />
                  <span>{t(i.key as MessageKey)}</span>
                </label>
              ))}
            </div>
          ))}
        </Sheet>
      )}
    </div>
  )
}
