import { useMemo, useState } from 'react'
import { quotePayout } from '../lib/sbdpm'
import { fmtUSDC, parseUSDC } from '../lib/format'
import { useWallet } from '../lib/wallet'
import { useMarkets } from '../lib/markets'

const QUICK = ['5', '10', '25', '50']

export default function BetSheet({ market, outcome, onClose, onToast, requireLogin }) {
  const { session, balance, debit, addPosition } = useWallet()
  const { applyBet } = useMarkets()
  const [text, setText] = useState('10')
  const [busy, setBusy] = useState(false)

  const amount = parseUSDC(text)
  const quote = useMemo(
    () => (amount ? quotePayout(market, outcome, amount) : null),
    [market, outcome, amount],
  )

  const pick = market.outcomes[outcome]
  const insufficient = session && amount && amount > balance

  async function confirm() {
    if (!session) {
      requireLogin()
      return
    }
    if (!amount || insufficient) return
    setBusy(true)
    // Demo: instant. Live: betWithPermit via wallet layer (one signature,
    // sponsored gas on the embedded path) — same flow, same screen.
    await new Promise((r) => setTimeout(r, 450))
    debit(amount)
    applyBet(market.id, outcome, amount, quote.sharesOut)
    addPosition({ marketId: market.id, outcome, stake: amount, shares: quote.sharesOut })
    setBusy(false)
    onClose()
    onToast(
      <>
        Jugada confirmada: <b>{fmtUSDC(amount)} USDC</b> a <b>{pick}</b>
      </>,
    )
  }

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-head">
          <h3>
            {market.flagH} {market.home} vs {market.away} {market.flagA}
          </h3>
          <button className="sheet-close" onClick={onClose} aria-label="Cerrar">
            ×
          </button>
        </div>
        <p className="sheet-sub">
          Tu elección: <b style={{ color: 'var(--green)' }}>{pick}</b> · {market.group}
        </p>

        <div className="amount-box">
          <input
            inputMode="decimal"
            value={text}
            onChange={(e) => setText(e.target.value)}
            placeholder="0.00"
            autoFocus
          />
          <span className="unit">USDC</span>
        </div>
        <div className="chips">
          {QUICK.map((q) => (
            <button key={q} onClick={() => setText(q)}>
              {q}
            </button>
          ))}
        </div>

        <div className="quote">
          <div className="quote-row">
            <span className="k">Shares que recibes (fijas)</span>
            <span className="v">{quote ? fmtUSDC(quote.sharesOut) : '—'}</span>
          </div>
          <div className="quote-row highlight">
            <span className="k">Pago estimado si aciertas</span>
            <span className="v">{quote ? `${fmtUSDC(quote.payout)} USDC` : '—'}</span>
          </div>
          <div className="quote-row">
            <span className="k">Cuota estimada</span>
            <span className="v">
              {quote && amount ? `${(Number(quote.payout) / Number(amount)).toFixed(2)}x` : '—'}
            </span>
          </div>
        </div>

        <p className="fineprint">
          Tus shares quedan fijas al apostar. El pago estimado puede variar hasta el cierre del
          mercado según entren más apuestas. Si tu resultado pierde, pierdes tu monto. Si el
          partido se suspende, recuperas el 100%.
        </p>

        <button className="btn btn-primary btn-big" onClick={confirm} disabled={busy || !amount || insufficient}>
          {busy
            ? 'Confirmando…'
            : !session
              ? 'Entrar para apostar'
              : insufficient
                ? 'Saldo insuficiente'
                : `Apostar ${amount ? fmtUSDC(amount) : ''} USDC`}
        </button>
      </div>
    </div>
  )
}
