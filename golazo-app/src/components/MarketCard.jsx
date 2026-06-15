import { impliedProb, quotePayout } from '../lib/sbdpm'
import { fmtUSDC, fmtHour, timeLeft } from '../lib/format'

const REF_AMOUNT = 100_000_000n // 100 USDC reference quote for displayed odds

export default function MarketCard({ market, onPick }) {
  const rows = market.outcomes.map((label, i) => {
    const { payout } = quotePayout(market, i, REF_AMOUNT)
    return {
      i,
      label,
      flag: i === 0 ? market.flagH : i === 2 ? market.flagA : null,
      odds: Number(payout) / Number(REF_AMOUNT),
      prob: impliedProb(market, i),
    }
  })

  return (
    <article className="market-card">
      <div className="market-meta">
        <span className="chip">{market.group}</span>
        <span className="meta-time" title={`Cierra en ${timeLeft(market.bettingCloseTime)}`}>
          {fmtHour(market.bettingCloseTime)} · cierra en {timeLeft(market.bettingCloseTime)}
        </span>
      </div>

      <div className="outcome-list">
        {rows.map(({ i, label, flag, odds, prob }) => (
          <button key={i} className="outcome-line" onClick={() => onPick(market, i)}>
            <span className="o-side">
              <span className="o-flag" aria-hidden="true">
                {flag ?? '·'}
              </span>
              <span className="o-name">{label}</span>
            </span>
            <span className="o-nums">
              <span className="o-prob">{(prob * 100).toFixed(0)}%</span>
              <span className="o-odds">{odds.toFixed(2)}x</span>
            </span>
          </button>
        ))}
      </div>

      <div className="market-pool">
        <span>
          Pozo <b>{fmtUSDC(market.totalPool, { compact: true })}</b> USDC
        </span>
        <span className="pool-hint">cuotas estimadas</span>
      </div>
    </article>
  )
}
