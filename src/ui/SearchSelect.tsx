import { useEffect, useMemo, useRef, useState } from 'react'
import { Check, ChevronDown, Search, X } from 'lucide-react'

export interface SSOption { value: string; label: string; alt?: string | null }

/**
 * Searchable single-select for long lists (e.g. 800+ catalog items).
 * Filters on label + alt (English + Hungarian names). Opens an inline
 * search panel so it works on mobile and inside a Sheet.
 */
export function SearchSelect({
  value, options, onChange, placeholder, searchPlaceholder, emptyText, ariaLabel,
}: {
  value: string
  options: SSOption[]
  onChange: (v: string) => void
  placeholder?: string
  searchPlaceholder?: string
  emptyText?: string
  ariaLabel?: string
}) {
  const [open, setOpen] = useState(false)
  const [dropUp, setDropUp] = useState(false)
  const [q, setQ] = useState('')
  const wrapRef = useRef<HTMLDivElement>(null)
  const inputRef = useRef<HTMLInputElement>(null)

  const selected = options.find(o => o.value === value) || null

  const filtered = useMemo(() => {
    const ql = q.trim().toLowerCase()
    if (!ql) return options.slice(0, 200)
    return options.filter(o =>
      o.label.toLowerCase().includes(ql) || (o.alt ? o.alt.toLowerCase().includes(ql) : false),
    ).slice(0, 200)
  }, [q, options])

  useEffect(() => {
    if (!open) return
    inputRef.current?.focus()
    function onDown(e: MouseEvent) {
      if (wrapRef.current && !wrapRef.current.contains(e.target as Node)) setOpen(false)
    }
    document.addEventListener('mousedown', onDown)
    return () => document.removeEventListener('mousedown', onDown)
  }, [open])

  function pick(v: string) { onChange(v); setOpen(false); setQ('') }

  function toggle() {
    setOpen(o => {
      if (!o) {
        // open upward when there isn't room below (e.g. a picker near the bottom of a sheet)
        const r = wrapRef.current?.getBoundingClientRect()
        if (r) setDropUp(window.innerHeight - r.bottom < 280 && r.top > 300)
      }
      return !o
    })
  }

  return (
    <div className={`ss${open ? ' open' : ''}${dropUp ? ' up' : ''}`} ref={wrapRef}>
      <button type="button" className="ss-control" aria-label={ariaLabel} aria-haspopup="listbox" aria-expanded={open}
        onClick={toggle}>
        <span className={selected ? 'ss-val' : 'ss-val ss-ph'}>{selected ? selected.label : (placeholder || '—')}</span>
        <ChevronDown size={16} className="ss-caret" />
      </button>
      {open && (
        <div className="ss-panel" role="listbox">
          <div className="ss-search">
            <Search size={15} />
            <input ref={inputRef} inputMode="search" value={q} placeholder={searchPlaceholder}
              onChange={e => setQ(e.target.value)} />
            {q && <button type="button" className="ss-clear" aria-label="clear" onClick={() => setQ('')}><X size={14} /></button>}
          </div>
          <div className="ss-list">
            {filtered.length === 0 ? (
              <div className="ss-empty">{emptyText || '—'}</div>
            ) : filtered.map(o => (
              <button key={o.value} type="button" role="option" aria-selected={o.value === value}
                className={`ss-opt${o.value === value ? ' on' : ''}`} onClick={() => pick(o.value)}>
                <span className="ss-opt-main">
                  <span className="ss-opt-label">{o.label}</span>
                  {o.alt && <span className="ss-opt-alt">{o.alt}</span>}
                </span>
                {o.value === value && <Check size={15} />}
              </button>
            ))}
          </div>
        </div>
      )}
    </div>
  )
}
