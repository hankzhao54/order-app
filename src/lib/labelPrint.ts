// Labels drawn straight onto a canvas at 300 dpi (what you see is what prints), the same way the
// noodle factory does it: Brother QL-810W, 62 mm continuous roll (DK-22205).
//   phone / tablet → PNG images via the share sheet → AirPrint
//   computer       → one PDF whose pages are exactly the label size, opened in a new tab
import '@fontsource/barlow-semi-condensed/600.css'
import '@fontsource/barlow-semi-condensed/700.css'

export interface LabelLine { text: string; bold?: boolean }

const DPI = 300
const PX_PER_MM = DPI / 25.4
const FONT = '"Barlow Semi Condensed", "Arial Narrow", Arial, sans-serif'
/** 62 mm continuous roll; labels are at least this long and grow when there is more to say. */
export const LABEL_W = 62
export const LABEL_MIN_H = 31.5
const MARGIN = 3
/** Smallest text a ship label may use before the label gets longer instead (pt). */
const MIN_READABLE_PT = 9

export const isTouch = () => typeof window !== 'undefined' && !!window.matchMedia?.('(pointer: coarse)').matches

export const labelFontsReady = () =>
  Promise.all([600, 700].map(w => document.fonts?.load?.(`${w} 40px "Barlow Semi Condensed"`, 'ÁŐŰáőű0123') ?? Promise.resolve()))
    .catch(() => undefined)

function setFont(g: CanvasRenderingContext2D, bold: boolean, px: number) {
  g.font = `${bold ? 700 : 600} ${px}px ${FONT}`
}

interface Layout { px: number; lh: number; rows: LabelLine[] }

/** Lay out lines at a size; null when they do not fit. Bold lines and quantities never wrap. */
function layout(g: CanvasRenderingContext2D, lines: LabelLine[], px: number, width: number, height: number): Layout | null {
  const lh = px * 1.16
  const rows: LabelLine[] = []
  for (const l of lines) {
    const size = l.bold ? px * 1.05 : px
    setFont(g, !!l.bold, size)
    if (g.measureText(l.text).width <= width) { rows.push(l); continue }
    if (l.bold) return null
    const words = l.text.split(' ')
    let cur = ''
    for (const w of words) {
      const next = cur ? `${cur} ${w}` : w
      if (cur && g.measureText(next).width > width) { rows.push({ ...l, text: cur }); cur = w } else cur = next
    }
    if (cur) rows.push({ ...l, text: cur })
    if (rows.some(r => g.measureText(r.text).width > width)) return null
  }
  return rows.length * lh > height ? null : { px, lh, rows }
}

function fit(g: CanvasRenderingContext2D, lines: LabelLine[], width: number, height: number, minPt = 4.5): Layout | null {
  for (let p = 24; p >= minPt; p = Math.round((p - 0.2) * 10) / 10) {
    const r = layout(g, lines, p * DPI / 72, width, height)
    if (r) return r
  }
  return null
}

/**
 * Draw one label. The text is made as big as fits; when even 9 pt does not fit on the
 * minimum length, the label is made longer (continuous roll) rather than unreadable.
 */
export function drawLabel(lines: LabelLine[], opts: { w?: number; minH?: number; margin?: number } = {}): { canvas: HTMLCanvasElement; w: number; h: number } {
  const w = opts.w ?? LABEL_W
  const pad = (opts.margin ?? MARGIN) * PX_PER_MM
  const W = Math.round(w * PX_PER_MM)
  const probe = document.createElement('canvas').getContext('2d')!
  let h = opts.minH ?? LABEL_MIN_H
  let L = fit(probe, lines, W - 2 * pad, h * PX_PER_MM - 2 * pad, MIN_READABLE_PT)
  if (!L) {
    // grow: lay out at the readable size with unlimited height, then size the label to it
    const px = MIN_READABLE_PT * DPI / 72
    L = layout(probe, lines, px, W - 2 * pad, Number.POSITIVE_INFINITY)
      ?? { px, lh: px * 1.16, rows: lines }
    h = Math.max(h, Math.ceil((L.rows.length * L.lh + 2 * pad) / PX_PER_MM))
    L = fit(probe, lines, W - 2 * pad, h * PX_PER_MM - 2 * pad) ?? L
  }
  const H = Math.round(h * PX_PER_MM)
  const c = document.createElement('canvas')
  c.width = W; c.height = H
  const g = c.getContext('2d')!
  g.fillStyle = '#fff'; g.fillRect(0, 0, W, H)
  g.fillStyle = '#000'; g.textBaseline = 'middle'
  let y = (H - L.rows.length * L.lh) / 2 + L.lh / 2
  for (const r of L.rows) {
    setFont(g, !!r.bold, r.bold ? L.px * 1.05 : L.px)
    g.fillText(r.text, pad, y)
    y += L.lh
  }
  return { canvas: c, w, h }
}

async function pdfFromLabels(labels: { canvas: HTMLCanvasElement; w: number; h: number }[]): Promise<Blob> {
  const { jsPDF } = await import('jspdf') // only loaded when someone prints on a computer
  const first = labels[0]
  const orient = (l: { w: number; h: number }) => (l.w > l.h ? 'landscape' : 'portrait') as 'landscape' | 'portrait'
  const pdf = new jsPDF({ unit: 'mm', format: [first.w, first.h], orientation: orient(first), compress: true })
  labels.forEach((l, i) => {
    if (i) pdf.addPage([l.w, l.h], orient(l))
    pdf.addImage(l.canvas.toDataURL('image/png'), 'PNG', 0, 0, l.w, l.h, undefined, 'FAST')
  })
  return pdf.output('blob')
}

async function shareImages(labels: { canvas: HTMLCanvasElement }[], baseName: string) {
  const files: File[] = []
  for (let i = 0; i < labels.length; i++) {
    const blob = await new Promise<Blob | null>(r => labels[i].canvas.toBlob(r, 'image/png'))
    if (blob) files.push(new File([blob], `${baseName}-${String(i + 1).padStart(2, '0')}.png`, { type: 'image/png' }))
  }
  if (navigator.canShare?.({ files })) { await navigator.share({ files }); return }
  for (const f of files) download(f)
}

function download(f: File) {
  const a = document.createElement('a')
  a.href = URL.createObjectURL(f); a.download = f.name; a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 5000)
}

function openBlob(blob: Blob) {
  const url = URL.createObjectURL(blob)
  const win = window.open(url, '_blank')
  if (!win) window.location.href = url
  setTimeout(() => URL.revokeObjectURL(url), 60000)
}

/** Print a set of labels: share sheet on phones, a label-sized PDF on computers. */
export async function printLabels(sets: LabelLine[][], baseName: string) {
  if (!sets.length) return
  await labelFontsReady()
  const labels = sets.map(lines => drawLabel(lines))
  if (isTouch()) { await shareImages(labels, baseName); return }
  openBlob(await pdfFromLabels(labels))
}
