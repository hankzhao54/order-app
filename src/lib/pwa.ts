// When a new version of the app is deployed, switch to it without catching anyone mid-task:
//   * the browser checks for a new version every 15 minutes and whenever the app comes back to the front
//   * once one is downloaded it is applied as soon as the app is in the background (another app or tab),
//     or straight away when someone taps "Update" on the bar
// Half-built orders survive the reload (the cart lives in localStorage).
import { useSyncExternalStore } from 'react'
import { registerSW } from 'virtual:pwa-register'

const CHECK_EVERY_MS = 15 * 60_000
let ready = false
let apply: ((reload?: boolean) => Promise<void>) | null = null
const listeners = new Set<() => void>()
const notify = () => listeners.forEach(l => l())

export function startUpdates() {
  if (typeof window === 'undefined' || !('serviceWorker' in navigator) || apply) return
  apply = registerSW({
    immediate: true,
    onNeedRefresh() {
      ready = true
      notify()
      if (document.visibilityState === 'hidden') void applyUpdate()
    },
    onRegisteredSW(_url, reg) {
      if (!reg) return
      const check = () => { if (navigator.onLine) reg.update().catch(() => undefined) }
      setInterval(check, CHECK_EVERY_MS)
      document.addEventListener('visibilitychange', () => {
        if (document.visibilityState === 'visible') check()
      })
    },
  })
  document.addEventListener('visibilitychange', () => {
    if (ready && document.visibilityState === 'hidden') void applyUpdate()
  })
}

let reloading = false
export async function applyUpdate() {
  if (!apply) { window.location.reload(); return }
  // reload once the new version has taken over this page (the library only does this for
  // updates it found itself, not for ones found by the periodic check)
  navigator.serviceWorker.addEventListener('controllerchange', () => {
    if (!reloading) { reloading = true; window.location.reload() }
  }, { once: true })
  await apply(true)
}

/** true once a new version is downloaded and waiting. */
export function useUpdateReady(): boolean {
  return useSyncExternalStore(cb => { listeners.add(cb); return () => listeners.delete(cb) }, () => ready, () => false)
}
