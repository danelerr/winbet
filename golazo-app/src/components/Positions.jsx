import { settledPayout } from '../lib/sbdpm'
import { fmtUSDC } from '../lib/format'
import { useWallet } from '../lib/wallet'
import { useMarkets } from '../lib/markets'

export default function Positions({ onToast, requireLogin }) {
  const { session, positions, credit, removePositions } = useWallet()
  const { markets } = useMarkets()

  if (!session) {
    return (
      <div className="empty">
        <p>Entra para ver tus jugadas.</p>
        <button className="btn btn-primary" style={{ marginTop: 14 }} onClick={requireLogin}>
          Entrar
        </button>
      </div>
    )
  }

  if (positions.length === 0) {
    return (
      <div className="empty">
        <p>Todavía no tienes jugadas. Elige un partido y haz la primera.</p>
      </div>
    )
  }

  const rows = positions
    .map((p) => {
      const market = markets.find((m) => m.id === p.marketId)
      if (!market) return null
      let status, main, sub
      if (market.state === 'open') {
        status = 'open'
        main = `${fmtUSDC(p.stake)} USDC en juego`
        sub = `${fmtUSDC(p.shares)} shares fijas`
      } else {
        const payout = settledPayout(market, p)
        if (payout > 0n) {
          status = market.state === 'voided' ? 'won' : 'won'
          main = `Cobras ${fmtUSDC(payout)} USDC`
          sub = market.state === 'voided' ? 'partido anulado — reembolso' : `apostaste ${fmtUSDC(p.stake)}`
        } else {
          status = 'lost'
          main = `−${fmtUSDC(p.stake)} USDC`
          sub = 'no fue esta vez'
        }
      }
      return { p, market, status, main, sub }
    })
    .filter(Boolean)

  const claimable = rows.filter((r) => r.status === 'won')
  const totalClaim = claimable.reduce((acc, r) => acc + settledPayout(r.market, r.p), 0n)

  async function claimAll() {
    // Demo: instant credit. Live: pool.claimMany(ids) — one tx, one transfer.
    await new Promise((r) => setTimeout(r, 400))
    credit(totalClaim)
    claimable.forEach((r) => removePositions(r.market.id))
    onToast(
      <>
        Cobraste <b>{fmtUSDC(totalClaim)} USDC</b>. Ya están en tu saldo.
      </>,
    )
  }

  return (
    <>
      {claimable.length > 0 && (
        <button className="btn btn-primary btn-big" style={{ marginBottom: 16 }} onClick={claimAll}>
          Cobrar todo · {fmtUSDC(totalClaim)} USDC
        </button>
      )}

      <div className="pos-list">
        {rows.map(({ p, market, status, main, sub }) => (
          <div className="pos-card" key={`${p.marketId}-${p.outcome}`}>
            <div className="pos-info">
              <div className="pos-match">
                {market.flagH} {market.home} vs {market.away} {market.flagA}
              </div>
              <div className="pos-pick">
                Tu elección: <b>{market.outcomes[p.outcome]}</b>
              </div>
            </div>
            <span className={`pos-status ${status}`}>
              {status === 'open' ? 'EN JUEGO' : status === 'won' ? 'GANASTE' : 'PERDISTE'}
            </span>
            <div className="pos-amounts">
              <div className="main">{main}</div>
              <div className="sub">{sub}</div>
            </div>
          </div>
        ))}
      </div>
    </>
  )
}
