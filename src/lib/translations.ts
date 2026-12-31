// Chinese (zh) display translations for Hungarian (hu) domain names.
// - Loaded ONCE per session and ONLY when lang === 'zh' and the user is signed in.
// - Paginated in 1000-row chunks (with exact total count verification) so PostgREST's
//   default row cap never truncates the dictionary.
// - Normalization rule MUST stay identical to Postgres ordering.normalize_hu_key(text):
//     trim leading/trailing whitespace and collapse internal runs of whitespace to one ASCII space.
import { useMemo } from 'react'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { supabase } from './supabase'
import { useI18n } from './i18n'
import { useAuth } from './auth'
import { matches } from './format'

export type TranslationEntityType =
  | 'ingredient'
  | 'product'
  | 'ingredient_group'
  | 'product_category'
  | 'catalog_item'

export interface HuZhRow {
  entity_type: TranslationEntityType
  source_text_hu: string
  name_zh: string
  is_manual: boolean
}

export interface TranslationIndex {
  rows: HuZhRow[]
  exact: Map<string, HuZhRow>
  ci: Map<string, HuZhRow>
  anyExact: Map<string, HuZhRow>
  anyCi: Map<string, HuZhRow>
  productByStripped: Map<string, HuZhRow>
}

export const TRANSLATIONS_QK = ['hu_zh_translations'] as const
export const MAX_NAME_ZH_LEN = 120
const PAGE_SIZE = 1000
const MAX_PAGES = 25

const CJK_RE = /[\u4e00-\u9fff]/
const TRAILING_UNIT_RE = /\s+(?:adag|db|dl|cl|ml|l|kg|g)$/i
const DUP_VOL_RE = /(\b\d+(?:[.,]\d+)?\s*(?:ml|cl|dl|l))\s+\1$/i
const HU_CHANNEL_PREFIX_RE = /^(?:delivery|elvitel|ta|eb[eé]d|!?dc|hh)\s+/i
const ZH_CHANNEL_PREFIX_RE = /^(?:外卖|外送|自取|打包|外带|午市|午餐|堂食|美食节|Dining City|DC|HH)[\s·:\-]+/i

/** Strip Hungarian POS channel prefix (Delivery/Elvitel/TA/EBÉD/DC/HH) and trailing sales unit. */
export function stripHuChannelPrefix(normalized: string): string {
  return stripSalesUnit(normalized.replace(HU_CHANNEL_PREFIX_RE, '').trim())
}

/** Strip leading Chinese channel prefix (外卖/外带/午市/美食节/etc.) when falling back to a prefixed translation. */
export function stripZhChannelPrefix(zh: string): string {
  const cleaned = zh.replace(ZH_CHANNEL_PREFIX_RE, '').trim()
  return cleaned || zh.trim()
}

/** Identical to Postgres ordering.normalize_hu_key(text). */
export function normalizeHuKey(text: string | null | undefined): string {
  return (text ?? '').trim().replace(/\s+/g, ' ')
}

/** True if the string already contains at least one CJK Han character. */
export function hasChinese(text: string | null | undefined): boolean {
  return CJK_RE.test(text ?? '')
}

/** Strip trailing FruitSys sales unit suffix (e.g. "PULLED DUCK BAO adag" -> "PULLED DUCK BAO"). */
export function stripSalesUnit(normalized: string): string {
  const deduped = normalized.replace(DUP_VOL_RE, '$1')
  const stripped = deduped.replace(TRAILING_UNIT_RE, '').trim()
  return stripped || deduped
}

export function buildTranslationIndex(rows: HuZhRow[]): TranslationIndex {
  const exact = new Map<string, HuZhRow>()
  const ci = new Map<string, HuZhRow>()
  const anyExact = new Map<string, HuZhRow>()
  const anyCi = new Map<string, HuZhRow>()
  const productByStripped = new Map<string, HuZhRow>()

  for (const r of rows) {
    const key = normalizeHuKey(r.source_text_hu)
    if (!key || !r.name_zh) continue
    const lk = key.toLowerCase()
    const tk = `${r.entity_type}\0${key}`
    const tlk = `${r.entity_type}\0${lk}`
    exact.set(tk, r)
    if (!ci.has(tlk) || r.is_manual) ci.set(tlk, r)
    if (!anyExact.has(key) || r.is_manual) anyExact.set(key, r)
    if (!anyCi.has(lk) || r.is_manual) anyCi.set(lk, r)

    // Secondary fallback map for channel-prefixed product translations (Delivery/Elvitel/TA/EBÉD/DC/HH)
    // Used ONLY when no direct translation exists for the merged base dish name.
    if (r.entity_type === 'product' && HU_CHANNEL_PREFIX_RE.test(key)) {
      const stripped = stripHuChannelPrefix(key).toLowerCase()
      if (stripped && stripped !== lk) {
        const prev = productByStripped.get(stripped)
        const isDeliveryOrTa = /^(?:delivery|elvitel|ta)\s+/i.test(key)
        const prevIsDeliveryOrTa = prev ? /^(?:delivery|elvitel|ta)\s+/i.test(prev.source_text_hu) : false
        if (!prev || (r.is_manual && !prev.is_manual) || (isDeliveryOrTa && !prevIsDeliveryOrTa && !prev.is_manual)) {
          productByStripped.set(stripped, r)
        }
      }
    }
  }

  return { rows, exact, ci, anyExact, anyCi, productByStripped }
}

export const EMPTY_INDEX: TranslationIndex = buildTranslationIndex([])

export interface LookupResult {
  nameZh: string
  matchedKey: string
  matchedEntityType: TranslationEntityType
  isManual: boolean
}

function lookupDirect(
  index: TranslationIndex,
  entityType: TranslationEntityType,
  key: string,
  allowCrossType: boolean,
): HuZhRow | undefined {
  const lk = key.toLowerCase()
  const direct = index.exact.get(`${entityType}\0${key}`) ?? index.ci.get(`${entityType}\0${lk}`)
  if (direct) return direct
  if (allowCrossType) {
    return index.anyExact.get(key) ?? index.anyCi.get(lk)
  }
  return undefined
}

/**
 * Look up the Chinese translation for a Hungarian source string.
 * Returns null if the string is empty, already contains Chinese, or has no match.
 */
export function lookupTranslationDetail(
  index: TranslationIndex | null | undefined,
  entityType: TranslationEntityType,
  rawText: string | null | undefined,
  opts?: { allowCrossType?: boolean },
): LookupResult | null {
  if (!index || index.rows.length === 0) return null
  const key = normalizeHuKey(rawText)
  if (!key || hasChinese(key)) return null
  const allowCrossType = opts?.allowCrossType ?? true

  const hit = lookupDirect(index, entityType, key, allowCrossType)
  if (hit) {
    return {
      nameZh: hit.name_zh,
      matchedKey: hit.source_text_hu,
      matchedEntityType: hit.entity_type,
      isManual: hit.is_manual,
    }
  }

  // Sales top-items often append the FruitSys unit ("PULLED DUCK BAO adag")
  if (entityType === 'product') {
    const base = stripSalesUnit(key)
    if (base !== key) {
      const baseHit = lookupDirect(index, 'product', base, allowCrossType)
      if (baseHit) {
        return {
          nameZh: baseHit.name_zh,
          matchedKey: baseHit.source_text_hu,
          matchedEntityType: baseHit.entity_type,
          isManual: baseHit.is_manual,
        }
      }
    }

    // Channel-merged dish fallback: e.g. "Tyúkleves" -> "TA Tyúkleves" ("外带 老母鸡汤面") -> "老母鸡汤面"
    // Direct exact/case-insensitive matches above ALWAYS win, so manual base translations are never overridden.
    const prefHit = index.productByStripped.get((base || key).toLowerCase())
    if (prefHit) {
      return {
        nameZh: stripZhChannelPrefix(prefHit.name_zh),
        matchedKey: base || key,
        matchedEntityType: 'product',
        isManual: false,
      }
    }
  }

  // Compound ingredient groups ("Parent - Child") fall back to translating each segment
  if (entityType === 'ingredient_group' && key.includes(' - ')) {
    const parts = key.split(' - ')
    let anyHit = false
    const translated = parts.map(part => {
      const ph = lookupDirect(index, 'ingredient_group', normalizeHuKey(part), false)
      if (ph) {
        anyHit = true
        return ph.name_zh
      }
      return part.trim()
    })
    if (anyHit) {
      return {
        nameZh: translated.join(' - '),
        matchedKey: key,
        matchedEntityType: 'ingredient_group',
        isManual: false,
      }
    }
  }

  return null
}

export function lookupTranslation(
  index: TranslationIndex | null | undefined,
  entityType: TranslationEntityType,
  rawText: string | null | undefined,
  opts?: { allowCrossType?: boolean },
): string | null {
  return lookupTranslationDetail(index, entityType, rawText, opts)?.nameZh ?? null
}

/**
 * Determine the canonical source_text_hu key to save when an admin edits an item.
 * Preserves the matched key if one exists; for sales products with trailing "adag"/"db"
 * strips the unit suffix so the base product name is edited consistently.
 */
export function resolveEditKey(
  index: TranslationIndex | null | undefined,
  entityType: TranslationEntityType,
  rawText: string | null | undefined,
): { entityType: TranslationEntityType; sourceKey: string } {
  const key = normalizeHuKey(rawText)
  if (!key) return { entityType, sourceKey: '' }
  const detail = lookupTranslationDetail(index, entityType, key, { allowCrossType: false })
  if (detail) return { entityType: detail.matchedEntityType, sourceKey: detail.matchedKey }
  if (entityType === 'product') {
    const base = stripSalesUnit(key)
    return { entityType, sourceKey: base || key }
  }
  return { entityType, sourceKey: key }
}

/**
 * Match search needle against raw names AND (when translation index is active in zh mode)
 * their Chinese translations.
 */
export function matchesWithZh(
  haystack: Array<string | null | undefined>,
  needle: string,
  index?: TranslationIndex | null,
  entityType: TranslationEntityType = 'catalog_item',
): boolean {
  if (matches(haystack, needle)) return true
  if (!index || index.rows.length === 0) return false
  const n = needle.trim().toLowerCase()
  if (!n) return true
  for (const h of haystack) {
    if (!h) continue
    const zh = lookupTranslation(index, entityType, h)
    if (zh && zh.toLowerCase().includes(n)) return true
  }
  return false
}

// ---- Untyped PostgREST wrapper (hu_zh_translations is added by migration 027) -------------------
type QueryRes<T> = Promise<{ data: T | null; error: { message: string; code?: string } | null; count?: number | null }>
interface UntypedOrdering {
  from: (t: string) => {
    select: (cols: string, opts?: { count?: 'exact' }) => {
      order: (col: string, opts?: { ascending?: boolean }) => {
        range: (from: number, to: number) => QueryRes<HuZhRow[]>
      }
    }
  }
  rpc: <T = unknown>(fn: string, args?: Record<string, unknown>) => QueryRes<T>
}
const db = supabase as unknown as UntypedOrdering

/**
 * Fetch ALL rows from ordering.hu_zh_translations in paginated chunks (1000/page)
 * and verify against PostgREST's exact count header.
 */
export async function fetchAllTranslations(fetcher?: (from: number, to: number) => QueryRes<HuZhRow[]>): Promise<HuZhRow[]> {
  const runPage = fetcher ?? ((from: number, to: number) =>
    db.from('hu_zh_translations')
      .select('entity_type, source_text_hu, name_zh, is_manual', { count: 'exact' })
      .order('id', { ascending: true })
      .range(from, to))

  const all: HuZhRow[] = []
  let expectedTotal: number | null = null

  for (let page = 0; page < MAX_PAGES; page++) {
    const from = page * PAGE_SIZE
    const to = from + PAGE_SIZE - 1
    const { data, error, count } = await runPage(from, to)
    if (error) throw new Error(error.message)
    const batch = data ?? []
    if (count != null && expectedTotal == null) expectedTotal = count
    all.push(...batch)
    if (batch.length < PAGE_SIZE) break
    if (expectedTotal != null && all.length >= expectedTotal) break
  }

  if (expectedTotal != null && all.length !== expectedTotal) {
    console.warn(`[translations] fetched ${all.length} rows, expected ${expectedTotal}`)
  }
  return all
}

export async function upsertTranslation(
  entityType: TranslationEntityType,
  sourceTextHu: string,
  nameZh: string,
): Promise<HuZhRow> {
  const src = normalizeHuKey(sourceTextHu)
  const zh = nameZh.trim()
  if (!src) throw new Error('原文不能为空')
  if (!zh) throw new Error('译名不能为空')
  if (zh.length > MAX_NAME_ZH_LEN) throw new Error(`译名不能超过 ${MAX_NAME_ZH_LEN} 字`)

  const { data, error } = await db.rpc<HuZhRow>('upsert_hu_zh_translation', {
    p_entity_type: entityType,
    p_source_text_hu: src,
    p_name_zh: zh,
  })
  if (error) {
    const err = new Error(error.message) as Error & { code?: string }
    err.code = error.code
    throw err
  }
  return data ?? { entity_type: entityType, source_text_hu: src, name_zh: zh, is_manual: true }
}

export async function deleteTranslation(
  entityType: TranslationEntityType,
  sourceTextHu: string,
): Promise<boolean> {
  const src = normalizeHuKey(sourceTextHu)
  if (!src) return false
  const { data, error } = await db.rpc<boolean>('delete_hu_zh_translation', {
    p_entity_type: entityType,
    p_source_text_hu: src,
  })
  if (error) {
    const err = new Error(error.message) as Error & { code?: string }
    err.code = error.code
    throw err
  }
  return Boolean(data)
}

/**
 * Shared React hook: loads the translation dictionary ONCE when lang === 'zh' and signed in.
 * In hu / en modes, the query is completely disabled (zero network calls) and returns EMPTY_INDEX.
 * If loading fails, pages continue rendering normally with EMPTY_INDEX.
 */
export function useTranslations() {
  const { lang } = useI18n()
  const { userId } = useAuth()
  const qc = useQueryClient()
  const enabled = lang === 'zh' && !!userId

  const q = useQuery({
    queryKey: TRANSLATIONS_QK,
    enabled,
    staleTime: 30 * 60_000,
    gcTime: 60 * 60_000,
    retry: 1,
    queryFn: () => fetchAllTranslations(),
  })

  const index = useMemo(
    () => (enabled && q.data ? buildTranslationIndex(q.data) : EMPTY_INDEX),
    [enabled, q.data],
  )

  const applyUpsert = (row: HuZhRow) => {
    qc.setQueryData<HuZhRow[]>(TRANSLATIONS_QK, prev => {
      const list = prev ? [...prev] : []
      const key = normalizeHuKey(row.source_text_hu)
      const idx = list.findIndex(
        r => r.entity_type === row.entity_type && normalizeHuKey(r.source_text_hu) === key,
      )
      if (idx >= 0) list[idx] = { ...row, source_text_hu: key }
      else list.push({ ...row, source_text_hu: key })
      return list
    })
  }

  const applyDelete = (entityType: TranslationEntityType, sourceTextHu: string) => {
    qc.setQueryData<HuZhRow[]>(TRANSLATIONS_QK, prev => {
      if (!prev) return prev
      const key = normalizeHuKey(sourceTextHu)
      return prev.filter(
        r => !(r.entity_type === entityType && normalizeHuKey(r.source_text_hu) === key),
      )
    })
  }

  return {
    enabled,
    index,
    isError: q.isError,
    applyUpsert,
    applyDelete,
  }
}
