// Tiny dependency-free charts (the app ships no chart library). An SVG area/line for trends and a
// column chart for the hour-of-day view; horizontal comparison bars reuse the app's `.bar` CSS.
import { useId } from 'react'

export function AreaChart({ points, height = 160, fmt }: {
  points: { label: string; value: number }[]; height?: number; fmt?: (n: number) => string
}) {
  const gid = useId()
  if (!points.length) return null
  const w = 760, pad = 8
  const max = Math.max(1, ...points.map(p => p.value))
  const n = points.length
  const x = (i: number) => pad + (n === 1 ? (w - 2 * pad) / 2 : (i * (w - 2 * pad)) / (n - 1))
  const y = (v: number) => pad + (1 - v / max) * (height - 2 * pad)
  const line = points.map((p, i) => `${i === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${y(p.value).toFixed(1)}`).join(' ')
  const area = `${line} L${x(n - 1).toFixed(1)},${height - pad} L${x(0).toFixed(1)},${height - pad} Z`
  const last = points[n - 1]
  return (
    <svg viewBox={`0 0 ${w} ${height}`} width="100%" height={height} role="img" preserveAspectRatio="none" aria-label="trend">
      <defs>
        <linearGradient id={`g${gid}`} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="currentColor" stopOpacity="0.28" />
          <stop offset="100%" stopColor="currentColor" stopOpacity="0" />
        </linearGradient>
      </defs>
      <path d={area} fill={`url(#g${gid})`} className="text-accent" />
      <path d={line} fill="none" stroke="currentColor" strokeWidth={2} className="text-accent" />
      <circle cx={x(n - 1)} cy={y(last.value)} r={3} fill="currentColor" className="text-accent" />
      {fmt && <text x={x(n - 1)} y={Math.max(14, y(last.value) - 6)} textAnchor="end" fontSize="12" fill="currentColor" className="muted">{fmt(last.value)}</text>}
    </svg>
  )
}

export function Columns({ points, height = 150, fmt }: {
  points: { label: string; value: number }[]; height?: number; fmt?: (n: number) => string
}) {
  const max = Math.max(1, ...points.map(p => p.value))
  return (
    <div className="an-cols" style={{ height }}>
      {points.map((p, i) => (
        <div key={i} className="an-col" title={`${p.label}: ${fmt ? fmt(p.value) : p.value}`}>
          <div className="an-col-bar" style={{ height: `${(p.value / max) * 100}%` }} />
          <span className="an-col-lbl">{p.label}</span>
        </div>
      ))}
    </div>
  )
}
