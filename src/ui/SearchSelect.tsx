import { useEffect, useMemo, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { Check, ChevronDown, Search, X } from 'lucide-react'

export interface SSOption { value: string; label: string; alt?: string | null }

/**
 * Searchable single-select for long lists (e.g. 800+ catalog items).
 * Opens a full-screen selection page (portalled to <body>, so it is never
 * clipped by a parent Sheet's scroll area): an auto-focused search box pinned
 * to the top, and full English + Hungarian names below. Filters on both names.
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
  const [q, setQ] = useState('')
  const inputRef = useRef<HTMLInputElement>(null)

  const selected = options.find(o => o.value === value) || null

  const filtered = useMemo(() => {
    const ql = q.trim().toLowerCase()
    if (!ql) return options.slice(0, 300)
    return options.filter(o =>
      o.label.toLowerCase().includes(ql) || (o.alt ? o.alt.toLowerCase().includes(ql) : false),
    ).slice(0, 300)
  }, [q, options])

  // Autofocus the search box, lock background scroll, and close on Escape while open.
  useEffect(() => {
    if (!open) return
    const raf = requestAnimationFrame(() => inputRef.current?.focus())
    function onKey(e: KeyboardEvent) { if (e.key === 'Escape') setOpen(false) }
    document.addEventListener('keydown', onKey)
    document.body.classList.add('ss-lock')
    return () => {
      cancelAnimationFrame(raf)
      document.removeEventListener('keydown', onKey)
      document.body.classList.remove('ss-lock')
    }
  }, [open])

  function pick(v: string) { onChange(v); setOpen(false); setQ('') }
  function close() { setOpen(false); setQ('') }

  return (
    <div className="ss">
      <button type="button" className="ss-control" aria-label={ariaLabel} aria-haspopup="listbox" aria-expanded={open}
        onClick={() => setOpen(true)}>
        <span className={selected ? 'ss-val' : 'ss-val ss-ph'}>{selected ? selected.label : (placeholder || '—')}</span>
        <ChevronDown size={16} className="ss-caret" />
      </button>
      {open && createPortal(
        <div className="ss-overlay" role="dialog" aria-modal="true" aria-label={ariaLabel || placeholder}>
          <div className="ss-ov-head">
            <div className="ss-ov-search">
              <Search size={18} />
              <input ref={inputRef} inputMode="search" value={q} placeholder={searchPlaceholder || ''}
                onChange={e => setQ(e.target.value)} />
              {q && <button type="button" className="ss-clear" aria-label="clear" onClick={() => { setQ(''); inputRef.current?.focus() }}><X size={16} /></button>}
            </div>
            <button type="button" className="ss-ov-close" aria-label="close" onClick={close}><X size={22} /></button>
          </div>
          <div className="ss-ov-list" role="listbox">
            {filtered.length === 0 ? (
              <div className="ss-empty">{emptyText || '—'}</div>
            ) : filtered.map(o => (
              <button key={o.value} type="button" role="option" aria-selected={o.value === value}
                className={`ss-opt${o.value === value ? ' on' : ''}`} onClick={() => pick(o.value)}>
                <span className="ss-opt-main">
                  <span className="ss-opt-label">{o.label}</span>
                  {o.alt && <span className="ss-opt-alt">{o.alt}</span>}
                </span>
                {o.value === value && <Check size={18} className="ss-opt-tick" />}
              </button>
            ))}
          </div>
        </div>,
        document.body,
      )}
    </div>
  )
}
