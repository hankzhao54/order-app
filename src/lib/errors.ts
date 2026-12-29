// Turn a backend/Postgres/Supabase error into one short, translated sentence.
//
// The app used to toast the raw `.message` (e.g. `duplicate key value violates unique constraint
// "..."`, or an English `raise exception` line) in every language. This maps the common, stable
// error shapes to an err.* i18n key in zh/hu/en; anything unrecognised becomes a generic translated
// line. The raw text is NEVER shown — it goes to the console only, for diagnostics.
import type { TFn } from './i18n'
import type { MessageKey } from './i18n/en'

interface CodedError { message?: string; code?: string; status?: number }

// Postgres SQLSTATE → err key (the robust, language-independent signal).
const BY_SQLSTATE: Record<string, MessageKey> = {
  '23505': 'err.duplicate',       // unique_violation
  '23503': 'err.referenced',      // foreign_key_violation
  '23502': 'err.required',        // not_null_violation
  '23514': 'err.check',           // check_violation
  '23P01': 'err.conflict',        // exclusion_violation
  '42501': 'err.not_allowed',     // insufficient_privilege (RLS/grant)
  '40001': 'err.conflict',        // serialization_failure
  '40P01': 'err.conflict',        // deadlock_detected
  '55P03': 'err.conflict',        // lock_not_available
  '08000': 'err.network', '08003': 'err.network', '08006': 'err.network', '57P01': 'err.network',
  'PGRST301': 'err.not_allowed',  // PostgREST: JWT expired / no role
}

// A few high-frequency app `raise exception` messages (P0001) matched by a stable substring.
// Order matters — first hit wins. Everything else falls through to the generic line.
const BY_SUBSTRING: [RegExp, MessageKey][] = [
  [/not enough stock/i, 'err.no_stock'],
  [/not signed in|not authenticated|jwt/i, 'err.not_allowed'],
  [/not your location|cross-store|may not modify|only .* can |permission denied|only a manager/i, 'err.not_allowed'],
  [/already|reload|try again|no longer exists|out of date|was changed/i, 'err.conflict'],
  [/invalid login credentials|wrong username|invalid email or password/i, 'err.auth_invalid'],
  [/failed to fetch|network|timeout|load failed|connection/i, 'err.network'],
]

/** Humanise any thrown value into a translated, code-free sentence (raw text → console only). */
export function humanizeError(e: unknown, t: TFn): string {
  const err = (e ?? {}) as CodedError
  const code = typeof err.code === 'string' ? err.code : ''
  const msg = typeof err.message === 'string' ? err.message : typeof e === 'string' ? e : ''

  // keep the real detail for developers, never for the user
  if (e) { try { console.error('[humanizeError]', code || '(no code)', msg || e) } catch { /* noop */ } }

  if (code && BY_SQLSTATE[code]) return t(BY_SQLSTATE[code])
  for (const [re, key] of BY_SUBSTRING) if (re.test(msg)) return t(key)
  return t('err.generic')
}

/** Login screen: same mapping but defaults to the auth-specific generic line. */
export function humanizeAuthError(e: unknown, t: TFn): string {
  const err = (e ?? {}) as CodedError
  const msg = typeof err.message === 'string' ? err.message : ''
  if (e) { try { console.error('[humanizeAuthError]', err.code || '', msg || e) } catch { /* noop */ } }
  if (/invalid login credentials|wrong username|invalid email or password|400/i.test(msg) || err.status === 400) {
    return t('err.auth_invalid')
  }
  if (/failed to fetch|network|timeout|load failed|connection/i.test(msg)) return t('err.network')
  return t('err.auth_generic')
}
