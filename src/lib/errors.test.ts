import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { humanizeError, humanizeAuthError } from './errors'
import type { TFn } from './i18n'

// a fake translator that echoes the chosen key, so we can assert the mapping without the real dicts
const t = ((k: string) => k) as unknown as TFn

beforeEach(() => vi.spyOn(console, 'error').mockImplementation(() => {}))
afterEach(() => vi.restoreAllMocks())

describe('humanizeError — never leaks raw text; maps common errors', () => {
  it('maps Postgres SQLSTATE codes to err keys', () => {
    expect(humanizeError({ code: '23505', message: 'duplicate key value violates unique constraint "x"' }, t)).toBe('err.duplicate')
    expect(humanizeError({ code: '23503', message: 'update or delete on table violates foreign key' }, t)).toBe('err.referenced')
    expect(humanizeError({ code: '42501', message: 'permission denied for table orders' }, t)).toBe('err.not_allowed')
    expect(humanizeError({ code: '40001', message: 'could not serialize access' }, t)).toBe('err.conflict')
  })

  it('maps common app raise-exception messages by substring', () => {
    expect(humanizeError({ code: 'P0001', message: 'Not enough stock of "Rice": available 2, need 5' }, t)).toBe('err.no_stock')
    expect(humanizeError({ code: 'P0001', message: 'Only kitchen staff can confirm production' }, t)).toBe('err.not_allowed')
    expect(humanizeError({ code: 'P0001', message: '"X": already handled (now done) — reload' }, t)).toBe('err.conflict')
  })

  it('falls back to a generic key for unknown errors (and logs the raw text to console only)', () => {
    expect(humanizeError({ code: 'XX999', message: 'some weird internal thing' }, t)).toBe('err.generic')
    expect(humanizeError('a bare string error', t)).toBe('err.generic')
    expect(console.error).toHaveBeenCalled()
  })

  it('never returns the raw backend message', () => {
    const raw = 'duplicate key value violates unique constraint "pkey"'
    expect(humanizeError({ code: '23505', message: raw }, t)).not.toContain('constraint')
  })
})

describe('humanizeAuthError', () => {
  it('detects bad credentials', () => {
    expect(humanizeAuthError({ message: 'Invalid login credentials' }, t)).toBe('err.auth_invalid')
    expect(humanizeAuthError({ status: 400, message: 'x' }, t)).toBe('err.auth_invalid')
  })
  it('detects network trouble and otherwise returns the auth generic', () => {
    expect(humanizeAuthError({ message: 'Failed to fetch' }, t)).toBe('err.network')
    expect(humanizeAuthError({ message: 'something else' }, t)).toBe('err.auth_generic')
  })
})
