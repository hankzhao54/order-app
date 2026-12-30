import type {
  AttachStoreRow,
  CoPairRow,
  MenuMatrixItem,
  MenuQuadrant,
  MenuReconciliation,
  MenuUnverifiedItem,
} from '@/lib/analytics'

export type AttachBucketKey = 'drink' | 'side' | 'addon'
export type PairSortKey = 'co_receipts' | 'lift'

export const QUADRANT_ORDER: readonly MenuQuadrant[] = [
  'star',
  'plowhorse',
  'puzzle',
  'dog',
  'insufficient_data',
]

/** Distinct non-color symbol per quadrant for color-blind & monochrome accessibility. */
export const QUADRANT_SYMBOL: Record<MenuQuadrant, string> = {
  star: '★',
  plowhorse: '■',
  puzzle: '◆',
  dog: '▲',
  insufficient_data: '○',
}

export type ScatterMode = 'raw' | 'relative'

export interface ScatterPoint {
  item: MenuMatrixItem
  cx: number
  cy: number
  r: number
  labelX: number
  labelY: number
  showLabel: boolean
  shortLabel: string
}

export interface ScatterLayout {
  mode: ScatterMode
  width: number
  height: number
  padLeft: number
  padRight: number
  padTop: number
  padBottom: number
  maxQty: number
  minMargin: number
  maxMargin: number
  medianX: number | null
  medianY: number | null
  xTicks: { value: number; x: number }[]
  yTicks: { value: number; y: number }[]
  /** Points ordered largest-first so smaller dots render on top and stay clickable. */
  points: ScatterPoint[]
}

function niceCeil(v: number): number {
  if (v <= 0) return 10
  if (v <= 3) return Math.ceil(v * 2) / 2
  const exp = Math.floor(Math.log10(v))
  const mag = Math.pow(10, exp)
  const norm = v / mag
  const step = norm <= 1.2 ? 1.2 : norm <= 2 ? 2 : norm <= 2.5 ? 2.5 : norm <= 5 ? 5 : 10
  return Math.ceil(step * mag)
}

function niceFloor(v: number): number {
  if (v >= 0) return 0
  return -niceCeil(Math.abs(v))
}

function truncateLabel(name: string, maxChars = 16): string {
  const s = name.trim()
  if (s.length <= maxChars) return s
  return `${s.slice(0, maxChars - 1)}…`
}

function itemRelX(i: MenuMatrixItem): number {
  if (i.rel_qty != null) return i.rel_qty
  if (i.store_median_qty && i.store_median_qty > 0) return i.qty / i.store_median_qty
  return 1
}

function itemRelY(i: MenuMatrixItem): number {
  if (i.rel_unit_margin != null) return i.rel_unit_margin
  if (i.store_median_unit_margin && i.store_median_unit_margin > 0) {
    return i.unit_margin_net / i.store_median_unit_margin
  }
  return 1
}

/**
 * Compute SVG coordinates + collision-free label placements for the 4-quadrant scatter plot.
 * - `raw` mode (single store): X = qty sold, Y = unit net margin (Ft), crosshairs at store medians.
 * - `relative` mode (multi-store group): X = qty / own store median, Y = unit margin / own store
 *   median, crosshairs at 1.0x / 1.0x so every dish visually matches its store-scoped quadrant.
 * Points are ordered largest-first so smaller dots always draw on top of larger dots.
 */
export function computeScatterLayout(
  items: readonly MenuMatrixItem[],
  medianQty: number | null,
  medianMargin: number | null,
  opts?: { width?: number; height?: number; maxLabels?: number; mode?: ScatterMode },
): ScatterLayout {
  const mode: ScatterMode = opts?.mode ?? 'raw'
  const width = opts?.width ?? 760
  const height = opts?.height ?? 380
  const padLeft = 68
  const padRight = 24
  const padTop = 26
  const padBottom = 42
  const maxLabels = opts?.maxLabels ?? 12

  const plotW = width - padLeft - padRight
  const plotH = height - padTop - padBottom

  const getXVal = (i: MenuMatrixItem) => (mode === 'relative' ? itemRelX(i) : i.qty)
  const getYVal = (i: MenuMatrixItem) => (mode === 'relative' ? itemRelY(i) : i.unit_margin_net)

  const effMedX = mode === 'relative' ? 1 : medianQty
  const effMedY = mode === 'relative' ? 1 : medianMargin

  const rawMaxQty =
    mode === 'relative'
      ? Math.max(2, ...items.map(getXVal))
      : Math.max(10, effMedX ?? 0, ...items.map(getXVal))
  const maxQty = niceCeil(rawMaxQty * 1.08)

  const rawMinMargin = Math.min(0, effMedY ?? 0, ...items.map(getYVal))
  const rawMaxMargin =
    mode === 'relative'
      ? Math.max(2, ...items.map(getYVal))
      : Math.max(500, effMedY ?? 0, ...items.map(getYVal))
  const minMargin = mode === 'relative' ? (rawMinMargin < 0 ? Math.floor(rawMinMargin * 2) / 2 : 0) : niceFloor(rawMinMargin * 1.08)
  const maxMargin = niceCeil(rawMaxMargin * 1.12)
  const marginSpan = Math.max(0.1, maxMargin - minMargin)

  const xOf = (v: number) => padLeft + (Math.max(0, v) / maxQty) * plotW
  const yOf = (v: number) => padTop + plotH - ((v - minMargin) / marginSpan) * plotH

  const maxRev = Math.max(1, ...items.map(i => Math.max(0, i.revenue)))
  const rOf = (rev: number) => 5 + Math.sqrt(Math.max(0, rev) / maxRev) * 11

  const xTicks = [0, 0.25, 0.5, 0.75, 1].map(f => {
    const val = mode === 'relative' ? Math.round(maxQty * f * 10) / 10 : Math.round(maxQty * f)
    return { value: val, x: xOf(val) }
  })
  const yTicks = [0, 0.25, 0.5, 0.75, 1].map(f => {
    const val =
      mode === 'relative'
        ? Math.round((minMargin + marginSpan * f) * 10) / 10
        : Math.round(minMargin + marginSpan * f)
    return { value: val, y: yOf(val) }
  })

  // Sort by revenue descending so top revenue dishes get priority for collision-free labels
  // AND larger dots render first so smaller dots sit on top and remain clickable.
  const sorted = [...items].sort((a, b) => b.revenue - a.revenue)
  const dotBoxes = sorted.map(item => {
    const cx = xOf(getXVal(item))
    const cy = yOf(getYVal(item))
    const r = rOf(item.revenue) + 3
    return { x1: cx - r, y1: cy - r, x2: cx + r, y2: cy + r }
  })
  const placedBoxes: { x1: number; y1: number; x2: number; y2: number }[] = []
  let labelCount = 0

  const overlapsAny = (
    box: { x1: number; y1: number; x2: number; y2: number },
    boxes: readonly { x1: number; y1: number; x2: number; y2: number }[],
  ) => boxes.some(b => !(box.x2 < b.x1 || box.x1 > b.x2 || box.y2 < b.y1 || box.y1 > b.y2))

  const points: ScatterPoint[] = sorted.map(item => {
    const cx = xOf(getXVal(item))
    const cy = yOf(getYVal(item))
    const r = rOf(item.revenue)
    const shortLabel = truncateLabel(item.display_name, 16)
    const estW = Math.max(48, shortLabel.length * 6.8 + 10)
    const estH = 16

    let showLabel = false
    let labelX = cx
    let labelY = cy - r - 6

    if (labelCount < maxLabels) {
      const candidates = [
        { lx: cx, ly: cy - r - 6, x1: cx - estW / 2, y1: cy - r - 6 - estH, x2: cx + estW / 2, y2: cy - r - 2 },
        { lx: cx, ly: cy + r + 14, x1: cx - estW / 2, y1: cy + r + 2, x2: cx + estW / 2, y2: cy + r + 16 },
        { lx: cx + r + 6 + estW / 2, ly: cy + 4, x1: cx + r + 5, y1: cy - 8, x2: cx + r + 7 + estW, y2: cy + 8 },
        { lx: cx - r - 6 - estW / 2, ly: cy + 4, x1: cx - r - 7 - estW, y1: cy - 8, x2: cx - r - 5, y2: cy + 8 },
      ]
      for (const c of candidates) {
        if (c.x1 >= padLeft && c.x2 <= width - padRight + 8 && c.y1 >= padTop - 4 && c.y2 <= height - padBottom) {
          if (!overlapsAny(c, placedBoxes) && !overlapsAny(c, dotBoxes)) {
            placedBoxes.push({ x1: c.x1 - 3, y1: c.y1 - 3, x2: c.x2 + 3, y2: c.y2 + 3 })
            showLabel = true
            labelX = c.lx
            labelY = c.ly
            labelCount++
            break
          }
        }
      }
    }

    return { item, cx, cy, r, labelX, labelY, showLabel, shortLabel }
  })

  return {
    mode,
    width,
    height,
    padLeft,
    padRight,
    padTop,
    padBottom,
    maxQty,
    minMargin,
    maxMargin,
    medianX: effMedX != null ? xOf(effMedX) : null,
    medianY: effMedY != null ? yOf(effMedY) : null,
    xTicks,
    yTicks,
    points,
  }
}

/**
 * Find all scatter points overlapping or sitting within clickable proximity of `target`,
 * with `target` first and remaining neighbors sorted by revenue descending so every
 * overlapping dot can be individually selected in the Dish Detail sheet.
 */
export function findOverlappingPoints(
  points: readonly ScatterPoint[],
  target: ScatterPoint,
  minRadiusPx = 14,
): MenuMatrixItem[] {
  const hits = points.filter(p => {
    if (p.item.item_key === target.item.item_key) return true
    const dist = Math.hypot(p.cx - target.cx, p.cy - target.cy)
    const threshold = Math.max(minRadiusPx, (p.r + target.r) * 0.85)
    return dist <= threshold
  })
  hits.sort((a, b) => {
    if (a.item.item_key === target.item.item_key) return -1
    if (b.item.item_key === target.item.item_key) return 1
    return b.item.revenue - a.item.revenue
  })
  return hits.map(p => p.item)
}

/** Exact sum of visible matrix rows so footer total always equals the sum of displayed rows. */
export function sumMatrixRows(items: readonly MenuMatrixItem[]): {
  qty: number
  revenue: number
  revenueNet: number
  totalMarginNet: number
} {
  return items.reduce(
    (acc, it) => ({
      qty: acc.qty + it.qty,
      revenue: acc.revenue + it.revenue,
      revenueNet: acc.revenueNet + it.revenue_net,
      totalMarginNet: acc.totalMarginNet + it.total_margin_net,
    }),
    { qty: 0, revenue: 0, revenueNet: 0, totalMarginNet: 0 },
  )
}

/** Exact sum of visible unverified rows so footer total always equals the sum of displayed rows. */
export function sumUnverifiedRows(items: readonly MenuUnverifiedItem[]): {
  qty: number
  revenue: number
  revenueSharePct: number
} {
  return items.reduce(
    (acc, it) => ({
      qty: acc.qty + it.qty,
      revenue: acc.revenue + it.revenue,
      revenueSharePct: acc.revenueSharePct + it.revenue_share_pct,
    }),
    { qty: 0, revenue: 0, revenueSharePct: 0 },
  )
}

/** Verify reconciliation waterfall invariant: sum of regular components === regular_total. */
export function reconciliationRegularSum(r: MenuReconciliation): number {
  return (
    r.verified_dishes +
    r.unverified_dishes +
    r.service_fee +
    r.pos_tips +
    r.packaging_deposit +
    r.merch_voucher_other +
    r.unallocated_discount +
    r.rounding_and_unparsed
  )
}

/**
 * Low-sample attach bars (< 30 main receipts) must never draw a full-width solid bar;
 * return 0 so UI displays a hatched low-sample indicator instead of a misleading full bar.
 */
export function attachBarWidthPct(ratePct: number | null, lowSample: boolean): number {
  if (lowSample || ratePct == null || ratePct <= 0) return 0
  return Math.min(100, Math.max(2, ratePct))
}

export function sortCoPairs(pairs: readonly CoPairRow[], by: PairSortKey): CoPairRow[] {
  return [...pairs].sort((a, b) => {
    if (by === 'lift') {
      if (b.lift !== a.lift) return b.lift - a.lift
      return b.co_receipts - a.co_receipts
    }
    if (b.co_receipts !== a.co_receipts) return b.co_receipts - a.co_receipts
    return b.lift - a.lift
  })
}

export function filterAttachRowsByChannel(
  rows: readonly AttachStoreRow[],
  channel: 'dine_in' | 'delivery',
): AttachStoreRow[] {
  return rows.filter(r => r.channel === channel)
}
