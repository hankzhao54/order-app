import { describe, expect, it } from 'vitest'
import {
  buildTranslationIndex,
  fetchAllTranslations,
  hasChinese,
  lookupTranslation,
  matchesWithZh,
  normalizeHuKey,
  resolveEditKey,
  stripSalesUnit,
  type HuZhRow,
} from './translations'

describe('normalizeHuKey & hasChinese', () => {
  it('trims edges and collapses internal whitespace identically to SQL normalize_hu_key', () => {
    expect(normalizeHuKey('  Garnéla   pucolt\t 26/30 \n ')).toBe('Garnéla pucolt 26/30')
    expect(normalizeHuKey('Dining City ')).toBe('Dining City')
    expect(normalizeHuKey(null)).toBe('')
    expect(normalizeHuKey(undefined)).toBe('')
  })

  it('detects existing Chinese characters so UI never duplicates Chinese', () => {
    expect(hasChinese('牛腱肉')).toBe(true)
    expect(hasChinese('Marhalábszár (牛腱肉)')).toBe(true)
    expect(hasChinese('Marhalábszár')).toBe(false)
    expect(hasChinese('PULLED DUCK BAO adag')).toBe(false)
  })

  it('strips FruitSys trailing sales unit suffixes cleanly', () => {
    expect(stripSalesUnit('PULLED DUCK BAO adag')).toBe('PULLED DUCK BAO')
    expect(stripSalesUnit('101 Chili Oil db')).toBe('101 Chili Oil')
    expect(stripSalesUnit('Asahi üveges 0,33l 0,33l')).toBe('Asahi üveges 0,33l')
    expect(stripSalesUnit('Szervizdíj 15%')).toBe('Szervizdíj 15%')
  })
})

describe('lookupTranslation & matchesWithZh', () => {
  const sample: HuZhRow[] = [
    { entity_type: 'ingredient', source_text_hu: 'Marhalábszár', name_zh: '牛腱肉', is_manual: false },
    { entity_type: 'ingredient', source_text_hu: 'Garnéla pucolt 26/30', name_zh: '去壳虾仁 26/30', is_manual: true },
    { entity_type: 'product', source_text_hu: 'PULLED DUCK BAO', name_zh: '手撕鸭刈包', is_manual: false },
    { entity_type: 'ingredient_group', source_text_hu: 'Ételek Alapanyagok', name_zh: '食品原料', is_manual: false },
    { entity_type: 'ingredient_group', source_text_hu: 'Központi Félkészételek', name_zh: '中央半成品', is_manual: false },
    { entity_type: 'catalog_item', source_text_hu: 'Kesu dió', name_zh: '腰果', is_manual: false },
  ]
  const index = buildTranslationIndex(sample)

  it('matches exact, whitespace-normalized, and case-insensitive keys', () => {
    expect(lookupTranslation(index, 'ingredient', 'Marhalábszár')).toBe('牛腱肉')
    expect(lookupTranslation(index, 'ingredient', '  marhalábszár  ')).toBe('牛腱肉')
    expect(lookupTranslation(index, 'ingredient', 'Garnéla   pucolt 26/30')).toBe('去壳虾仁 26/30')
  })

  it('matches sales product items with trailing unit suffix', () => {
    expect(lookupTranslation(index, 'product', 'PULLED DUCK BAO adag')).toBe('手撕鸭刈包')
  })

  it('falls back to segment translation for compound ingredient groups', () => {
    expect(lookupTranslation(index, 'ingredient_group', 'Ételek Alapanyagok - Központi Félkészételek')).toBe('食品原料 - 中央半成品')
  })

  it('returns null when text already contains Chinese or has no match', () => {
    expect(lookupTranslation(index, 'ingredient', '牛腱肉')).toBeNull()
    expect(lookupTranslation(index, 'ingredient', 'Ismeretlen tétel')).toBeNull()
  })

  it('resolves canonical edit key for sales items and existing rows', () => {
    expect(resolveEditKey(index, 'product', 'PULLED DUCK BAO adag')).toEqual({
      entityType: 'product',
      sourceKey: 'PULLED DUCK BAO',
    })
    expect(resolveEditKey(index, 'ingredient', '  Marhalábszár ')).toEqual({
      entityType: 'ingredient',
      sourceKey: 'Marhalábszár',
    })
  })

  it('matches search queries by both Hungarian/English and Chinese translation', () => {
    expect(matchesWithZh(['Cashew Nuts', 'Kesu dió'], '腰果', index, 'catalog_item')).toBe(true)
    expect(matchesWithZh(['Marhalábszár'], '牛腱', index, 'ingredient')).toBe(true)
    expect(matchesWithZh(['Marhalábszár'], '鸡肉', index, 'ingredient')).toBe(false)
    expect(matchesWithZh(['Cashew Nuts', 'Kesu dió'], 'cashew', index, 'catalog_item')).toBe(true)
  })

  it('falls back to channel-prefixed product translations with Chinese channel prefix stripped without overriding manual base rows', () => {
    const idx = buildTranslationIndex([
      { entity_type: 'product', source_text_hu: 'TA Tyúkleves', name_zh: '外带 老母鸡汤面', is_manual: false },
      { entity_type: 'product', source_text_hu: 'Elvitel Kung Pao Padlizsán', name_zh: '外带 宫保茄子', is_manual: false },
      { entity_type: 'product', source_text_hu: 'EBÉD Fehér Leves', name_zh: '午市 白汤面', is_manual: false },
      { entity_type: 'product', source_text_hu: 'DC Sült Karfiol', name_zh: '美食节 烤花菜', is_manual: false },
      { entity_type: 'product', source_text_hu: 'Delivery Shou Pa Csirke', name_zh: '外卖 鸡肉饭', is_manual: false },
      { entity_type: 'product', source_text_hu: 'Shou Pa Csirke', name_zh: '招牌手扒鸡', is_manual: true },
    ])
    expect(lookupTranslation(idx, 'product', 'Tyúkleves')).toBe('老母鸡汤面')
    expect(lookupTranslation(idx, 'product', 'Kung Pao Padlizsán')).toBe('宫保茄子')
    expect(lookupTranslation(idx, 'product', 'Fehér Leves')).toBe('白汤面')
    expect(lookupTranslation(idx, 'product', 'Sült Karfiol')).toBe('烤花菜')
    // Manual direct translation MUST win over prefixed fallback
    expect(lookupTranslation(idx, 'product', 'Shou Pa Csirke')).toBe('招牌手扒鸡')
    // Editing a fallback dish resolves to the clean base key, not the prefixed source row
    expect(resolveEditKey(idx, 'product', 'Tyúkleves')).toEqual({
      entityType: 'product',
      sourceKey: 'Tyúkleves',
    })
  })
})

describe('fetchAllTranslations pagination', () => {
  it('fetches multiple 1000-row pages until all rows are retrieved', async () => {
    const total = 2450
    const dataset: HuZhRow[] = Array.from({ length: total }, (_, i) => ({
      entity_type: 'ingredient',
      source_text_hu: `Item ${i + 1}`,
      name_zh: `物料 ${i + 1}`,
      is_manual: false,
    }))
    const calls: Array<[number, number]> = []
    const rows = await fetchAllTranslations(async (from, to) => {
      calls.push([from, to])
      return { data: dataset.slice(from, to + 1), error: null, count: total }
    })
    expect(rows).toHaveLength(total)
    expect(calls).toEqual([[0, 999], [1000, 1999], [2000, 2999]])
  })
})
