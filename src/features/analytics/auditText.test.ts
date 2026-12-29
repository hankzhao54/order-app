import { describe, expect, it } from 'vitest'
import { formatAuditDetail } from './auditText'
import { num } from '@/lib/format'

describe('num() thousand grouping for 5+ digit numbers', () => {
  it('adds NBSP thousand separators to 5+ digit integers and decimals while keeping 1-4 digits clean', () => {
    expect(num(0)).toBe('0')
    expect(num(42)).toBe('42')
    expect(num(8438)).toBe('8438')
    expect(num(16576)).toBe('16\u00A0576')
    expect(num(134300)).toBe('134\u00A0300')
    expect(num(3229728.679)).toBe('3\u00A0229\u00A0728.679')
    expect(num(-53942)).toBe('-53\u00A0942')
  })
})

describe('formatAuditDetail() — localized, thousand-grouped daily audit strings', () => {
  it('formats R1 revenue check in zh/hu/en', () => {
    expect(formatAuditDetail('R1', '0 Ft gross', 'zh')).toBe('含税营业额 0\u00A0Ft')
    expect(formatAuditDetail('R1', '125000 Ft gross', 'hu')).toBe('125\u00A0000\u00A0Ft bruttó')
    expect(formatAuditDetail('R1', '125000 Ft gross', 'en')).toBe('125\u00A0000\u00A0Ft gross')
  })

  it('formats R2 price-surge check with thousand separators and localized 90d suffix', () => {
    const raw = '2450 -> 2990 Ft/kg (+22.0%, +292669 Ft/90d)'
    expect(formatAuditDetail('R2', raw, 'zh')).toBe('2450 → 2990\u00A0Ft/kg (+22.0%, +292\u00A0669\u00A0Ft/90天)')
    expect(formatAuditDetail('R2', raw, 'hu')).toBe('2450 → 2990\u00A0Ft/kg (+22.0%, +292\u00A0669\u00A0Ft/90n)')
    expect(formatAuditDetail('R2', raw, 'en')).toBe('2450 → 2990\u00A0Ft/kg (+22.0%, +292\u00A0669\u00A0Ft/90d)')
  })

  it('formats R3 stock health check with localized labels and thousand separators', () => {
    const raw = 'Citrus Dressing_KK: qty 13600, value 3477367 Ft'
    expect(formatAuditDetail('R3', raw, 'zh')).toBe('Citrus Dressing_KK：数量 13\u00A0600，账面值 3\u00A0477\u00A0367\u00A0Ft')
    expect(formatAuditDetail('R3', raw, 'hu')).toBe('Citrus Dressing_KK: menny. 13\u00A0600, érték 3\u00A0477\u00A0367\u00A0Ft')
    expect(formatAuditDetail('R3', raw, 'en')).toBe('Citrus Dressing_KK: qty 13\u00A0600, value 3\u00A0477\u00A0367\u00A0Ft')
  })

  it('formats R4 menu without recipe/cost cleanly', () => {
    expect(formatAuditDetail('R4', 'Ramen @ 12500 Ft', 'zh')).toBe('Ramen · 12\u00A0500\u00A0Ft')
  })
})
