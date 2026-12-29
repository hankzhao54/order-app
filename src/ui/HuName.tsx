// Shared display component for Hungarian domain names with optional Chinese (zh) translation
// and admin-only inline editing.
// - In hu / en: renders raw `text` directly with zero extra DOM or network calls.
// - In zh: renders `text` + subtle `(中文)` when a translation exists and `text` does not already
//   contain Chinese. Active admins see a subtle pencil icon to edit/save/clear immediately.
import { useEffect, useRef, useState, type KeyboardEvent, type MouseEvent, type PointerEvent } from 'react'
import { createPortal } from 'react-dom'
import { Check, Pencil, Trash2, X } from 'lucide-react'
import { useI18n } from '@/lib/i18n'
import { useAuth } from '@/lib/auth'
import {
  MAX_NAME_ZH_LEN,
  deleteTranslation,
  hasChinese,
  lookupTranslation,
  normalizeHuKey,
  resolveEditKey,
  upsertTranslation,
  useTranslations,
  type TranslationEntityType,
} from '@/lib/translations'
import { useFeedback } from './feedback'

export interface HuNameProps {
  /** Visible text (usually Hungarian; or English for manual catalog items). */
  text: string | null | undefined
  /** Optional Hungarian key when `text` differs (e.g. CatalogItem displays name_en while key is name_hu). */
  sourceHu?: string | null
  entityType: TranslationEntityType
  /** Allow cross-entity fallback lookup (default true). */
  allowCrossType?: boolean
  /** Allow admin inline editing (default true). */
  editable?: boolean
  className?: string
}

function mapSaveErrorZh(err: unknown): string {
  const e = err as { code?: string; message?: string } | null
  const msg = e?.message ?? ''
  if (e?.code === '42501' || /only active admins|permission denied|row-level security/i.test(msg)) {
    return '仅有效管理员可修改译名'
  }
  if (/must not be empty|译名不能为空/i.test(msg)) return '译名不能为空'
  if (/at most 120|不能超过/i.test(msg)) return `译名不能超过 ${MAX_NAME_ZH_LEN} 字`
  if (/failed to fetch|network|timeout/i.test(msg)) return '网络异常，保存失败，请重试'
  return '保存译名失败，请稍后重试'
}

export function HuName({
  text,
  sourceHu,
  entityType,
  allowCrossType = true,
  editable = true,
  className,
}: HuNameProps) {
  const { lang } = useI18n()
  const { role, profile } = useAuth()
  const { index, applyUpsert, applyDelete } = useTranslations()
  const fb = useFeedback()

  const [open, setOpen] = useState(false)
  const [draft, setDraft] = useState('')
  const [busy, setBusy] = useState(false)
  const [errMsg, setErrMsg] = useState<string | null>(null)
  const [pos, setPos] = useState<{ top: number; left: number } | null>(null)

  const triggerRef = useRef<HTMLSpanElement | null>(null)
  const popRef = useRef<HTMLDivElement | null>(null)
  const inputRef = useRef<HTMLInputElement | null>(null)

  // Always close popover on outside click / scroll / Escape
  useEffect(() => {
    if (!open) return
    const onDocDown = (e: globalThis.MouseEvent) => {
      const target = e.target as Node | null
      if (popRef.current?.contains(target) || triggerRef.current?.contains(target)) return
      setOpen(false)
    }
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation()
        setOpen(false)
      }
    }
    document.addEventListener('mousedown', onDocDown, true)
    document.addEventListener('keydown', onKey, true)
    return () => {
      document.removeEventListener('mousedown', onDocDown, true)
      document.removeEventListener('keydown', onKey, true)
    }
  }, [open])

  useEffect(() => {
    if (open) {
      requestAnimationFrame(() => {
        inputRef.current?.focus()
        inputRef.current?.select()
      })
    }
  }, [open])

  const display = text ?? ''
  // hu / en: completely untouched — render plain text only
  if (lang !== 'zh' || !display) return <>{display}</>
  // Never duplicate Chinese if the text already contains Chinese characters
  if (hasChinese(display)) return <>{display}</>

  const lookupKey = normalizeHuKey(sourceHu) || normalizeHuKey(display)
  const zh = lookupTranslation(index, entityType, lookupKey, { allowCrossType })
  const canEdit = editable && role === 'admin' && profile?.is_active !== false && lookupKey.length > 0

  const stop = (e: MouseEvent | PointerEvent | KeyboardEvent) => {
    e.preventDefault()
    e.stopPropagation()
  }

  function openEditor(e: MouseEvent | KeyboardEvent) {
    stop(e)
    const rect = triggerRef.current?.getBoundingClientRect()
    const popW = Math.min(320, window.innerWidth - 20)
    const popH = 112
    const left = rect
      ? Math.max(10, Math.min(rect.left, window.innerWidth - popW - 10))
      : Math.max(10, (window.innerWidth - popW) / 2)
    const below = rect ? rect.bottom + 6 : window.innerHeight / 2
    const top = rect && below + popH > window.innerHeight - 10
      ? Math.max(10, rect.top - popH - 6)
      : Math.max(10, below)
    setPos({ top, left })
    setDraft(zh ?? '')
    setErrMsg(null)
    setOpen(true)
  }

  async function save() {
    const trimmed = draft.trim()
    if (!trimmed) {
      setErrMsg(zh ? '译名不能为空；如需移除请点击右侧清除按钮' : '译名不能为空')
      return
    }
    if (trimmed.length > MAX_NAME_ZH_LEN) {
      setErrMsg(`译名不能超过 ${MAX_NAME_ZH_LEN} 字`)
      return
    }
    const target = resolveEditKey(index, entityType, lookupKey)
    setBusy(true)
    setErrMsg(null)
    try {
      const saved = await upsertTranslation(target.entityType, target.sourceKey, trimmed)
      applyUpsert(saved)
      setOpen(false)
      fb.ok('译名已更新')
    } catch (err) {
      const msg = mapSaveErrorZh(err)
      setErrMsg(msg)
      fb.toast(msg, 'bad')
    } finally {
      setBusy(false)
    }
  }

  async function remove() {
    const target = resolveEditKey(index, entityType, lookupKey)
    setBusy(true)
    setErrMsg(null)
    try {
      await deleteTranslation(target.entityType, target.sourceKey)
      applyDelete(target.entityType, target.sourceKey)
      setOpen(false)
      fb.ok('已移除译名')
    } catch (err) {
      const msg = mapSaveErrorZh(err)
      setErrMsg(msg)
      fb.toast(msg, 'bad')
    } finally {
      setBusy(false)
    }
  }

  function onInputKey(e: KeyboardEvent<HTMLInputElement>) {
    e.stopPropagation()
    if (e.key === 'Enter') {
      e.preventDefault()
      if (!busy) void save()
    } else if (e.key === 'Escape') {
      e.preventDefault()
      setOpen(false)
    }
  }

  return (
    <span className={`hu-zh-wrap${className ? ` ${className}` : ''}`}>
      <span className="hu-zh-src">{display}</span>
      {zh && <span className="hu-zh-tr"> ({zh})</span>}
      {canEdit && (
        <span
          ref={triggerRef}
          role="button"
          tabIndex={0}
          className="hu-zh-edit-btn"
          title={zh ? '修改中文译名' : '添加中文译名'}
          aria-label={zh ? `修改 ${display} 的中文译名` : `添加 ${display} 的中文译名`}
          onPointerDown={e => e.stopPropagation()}
          onMouseDown={e => e.stopPropagation()}
          onClick={openEditor}
          onKeyDown={e => {
            if (e.key === 'Enter' || e.key === ' ') openEditor(e)
          }}
        >
          <Pencil size={12} aria-hidden />
        </span>
      )}
      {open && pos && createPortal(
        <div
          ref={popRef}
          className="hu-zh-pop"
          style={{ top: pos.top, left: pos.left }}
          role="dialog"
          aria-label="编辑中文译名"
          onClick={e => e.stopPropagation()}
          onMouseDown={e => e.stopPropagation()}
          onPointerDown={e => e.stopPropagation()}
        >
          <div className="hu-zh-pop-head">
            <span className="hu-zh-pop-src" title={lookupKey}>{lookupKey}</span>
            <button
              type="button"
              className="hu-zh-pop-icon"
              aria-label="取消"
              onClick={() => setOpen(false)}
            >
              <X size={14} />
            </button>
          </div>
          <div className="hu-zh-pop-row">
            <input
              ref={inputRef}
              type="text"
              className="input hu-zh-pop-input"
              maxLength={MAX_NAME_ZH_LEN + 10}
              placeholder="输入中文译名…"
              value={draft}
              disabled={busy}
              onChange={e => { setDraft(e.target.value); if (errMsg) setErrMsg(null) }}
              onKeyDown={onInputKey}
            />
            <button
              type="button"
              className="btn btn-primary btn-sm hu-zh-pop-save"
              disabled={busy}
              aria-label="保存译名"
              title="回车保存"
              onClick={() => void save()}
            >
              <Check size={14} />
            </button>
            {zh && (
              <button
                type="button"
                className="btn btn-ghost btn-sm text-bad hu-zh-pop-del"
                disabled={busy}
                aria-label="清除译名"
                title="清除译名（可随时重新填写或导入恢复）"
                onClick={() => void remove()}
              >
                <Trash2 size={14} />
              </button>
            )}
          </div>
          {errMsg && <div className="hu-zh-pop-err" role="alert">{errMsg}</div>}
          <div className="hu-zh-pop-hint">回车保存 · Esc 取消</div>
        </div>,
        document.body,
      )}
    </span>
  )
}
