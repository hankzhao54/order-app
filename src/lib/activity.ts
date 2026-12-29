import { useMemo } from 'react'
import { useQuery } from '@tanstack/react-query'
import * as api from './api'

// Inactive-inventory activity (018). Status is derived on the server from ordering.stock_moves and
// is never stored, so a fresh receipt/count/produce/transfer flips an item back to active at once.
//   * is_inactive   — last real movement is at least `threshold_days` old (Budapest calendar)
//   * determinable=false — no movement record at all; shown by default, never auto-hidden
export type ItemActivity = Pick<api.StockActivity, 'last_change' | 'determinable' | 'days_inactive' | 'is_inactive'>

export const QK_ACTIVITY = ['inventory', 'activity'] as const

/** Activity for one location, keyed by catalog_item_id. */
export function useStockActivity(locId: string | null | undefined) {
  const q = useQuery({
    queryKey: [...QK_ACTIVITY, locId ?? 'all'],
    enabled: !!locId,
    queryFn: () => api.listStockActivity(locId!),
    staleTime: 60_000,
  })
  const map = useMemo(() => {
    const m = new Map<string, ItemActivity>()
    for (const r of q.data ?? []) m.set(r.catalog_item_id, r)
    return m
  }, [q.data])
  return { ...q, map }
}

/** Activity across every location the caller may see, keyed by `${location_id}:${catalog_item_id}`. */
export function useAllStockActivity(enabled = true) {
  const q = useQuery({
    queryKey: [...QK_ACTIVITY, 'all'],
    enabled,
    queryFn: () => api.listStockActivity(null),
    staleTime: 60_000,
  })
  const map = useMemo(() => {
    const m = new Map<string, ItemActivity>()
    for (const r of q.data ?? []) m.set(`${r.location_id}:${r.catalog_item_id}`, r)
    return m
  }, [q.data])
  return { ...q, map }
}

/** A row the UI should visually weaken (inactive) — but still render when searching. */
export const isInactive = (a: ItemActivity | undefined): boolean => !!a?.is_inactive
