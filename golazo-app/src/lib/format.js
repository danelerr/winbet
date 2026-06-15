const USDC = 1_000_000n

export function fmtUSDC(raw, { compact = false } = {}) {
  const n = Number(raw) / 1e6
  if (compact && n >= 1000) {
    return n >= 1_000_000 ? `${(n / 1e6).toFixed(1)}M` : `${(n / 1e3).toFixed(1)}k`
  }
  return n.toLocaleString('es-BO', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
}

export function parseUSDC(text) {
  const n = Number(String(text).replace(',', '.'))
  if (!Number.isFinite(n) || n <= 0) return null
  return BigInt(Math.round(n * 1e6))
}

export function fmtOdds(payout, stake) {
  if (!stake || stake === 0n) return '—'
  const x = Number(payout) / Number(stake)
  return `${x.toFixed(2)}x`
}

export function fmtPct(num, den) {
  if (!den || den === 0n) return '—'
  return `${((Number(num) / Number(den)) * 100).toFixed(0)}%`
}

export function timeLeft(ts) {
  const s = Math.floor(ts - Date.now() / 1000)
  if (s <= 0) return 'cerrado'
  const d = Math.floor(s / 86400)
  if (d >= 1) return `${d}d ${Math.floor((s % 86400) / 3600)}h`
  const h = Math.floor(s / 3600)
  if (h >= 1) return `${h}h ${Math.floor((s % 3600) / 60)}m`
  return `${Math.floor(s / 60)}m`
}

export function shortAddr(a) {
  return a ? `${a.slice(0, 6)}…${a.slice(-4)}` : ''
}

export function dayLabel(ts) {
  const d = new Date(ts * 1000)
  const now = new Date()
  const startToday = new Date(now.getFullYear(), now.getMonth(), now.getDate())
  const startThat = new Date(d.getFullYear(), d.getMonth(), d.getDate())
  const diff = Math.round((startThat - startToday) / 86400000)
  if (diff <= 0) return 'Hoy'
  if (diff === 1) return 'Mañana'
  const label = d.toLocaleDateString('es-BO', { weekday: 'long', day: 'numeric', month: 'long' })
  return label.charAt(0).toUpperCase() + label.slice(1)
}

export function fmtHour(ts) {
  return new Date(ts * 1000).toLocaleTimeString('es-BO', { hour: '2-digit', minute: '2-digit' })
}

export { USDC }
