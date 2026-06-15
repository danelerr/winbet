import { useEffect, useState } from 'react'
import Header from './components/Header'
import MarketCard from './components/MarketCard'
import BetSheet from './components/BetSheet'
import LoginSheet from './components/LoginSheet'
import Positions from './components/Positions'
import { useMarkets } from './lib/markets'
import { useWallet } from './lib/wallet'
import { fmtUSDC, dayLabel } from './lib/format'
import { DEMO_MODE } from './lib/config'

export default function App() {
  const { markets } = useMarkets()
  const { session, positions } = useWallet()
  const [view, setView] = useState('markets')
  const [pick, setPick] = useState(null) // {market, outcome}
  const [loginOpen, setLoginOpen] = useState(false)
  const [toast, setToast] = useState(null)

  useEffect(() => {
    if (!toast) return
    const t = setTimeout(() => setToast(null), 4200)
    return () => clearTimeout(t)
  }, [toast])

  const open = [...markets.filter((m) => m.state === 'open')].sort(
    (a, b) => a.bettingCloseTime - b.bettingCloseTime,
  )
  const totalPool = open.reduce((acc, m) => acc + m.totalPool, 0n)
  const days = open.reduce((acc, m) => {
    const label = dayLabel(m.bettingCloseTime)
    const last = acc[acc.length - 1]
    if (last && last.label === label) last.markets.push(m)
    else acc.push({ label, markets: [m] })
    return acc
  }, [])
  const openPositions = positions.filter((p) => {
    const m = markets.find((x) => x.id === p.marketId)
    return m && m.state === 'open'
  }).length

  return (
    <>
      {DEMO_MODE && (
        <p className="demo-banner">
          Vista previa con datos de demostración — los contratos reales viven en Arbitrum.
        </p>
      )}

      <Header
        view={view}
        setView={setView}
        openLogin={() => setLoginOpen(true)}
        openPositionsCount={openPositions}
      />

      {view === 'markets' && (
        <>
          {!session && (
            <section className="hero">
              <h1>
                El pozo es de los que juegan.
                <br />
                <em>No hay casa. No hay límites.</em>
              </h1>
              <p>
                Apuesta al Mundial 2026 sobre pools transparentes en blockchain. Tu dinero queda
                bloqueado en un contrato público, los ganadores se reparten el pozo y el pago es
                automático. Nadie puede negarte el cobro ni cerrarte la cuenta por ganar.
              </p>
              <div className="hero-stats">
                <div className="hero-stat">
                  <div className="v">{fmtUSDC(totalPool, { compact: true })} USDC</div>
                  <div className="k">en juego ahora</div>
                </div>
                <div className="hero-stat">
                  <div className="v">2%</div>
                  <div className="k">única comisión, solo a perdedores</div>
                </div>
                <div className="hero-stat">
                  <div className="v">100%</div>
                  <div className="k">reembolso si se suspende</div>
                </div>
              </div>
            </section>
          )}

          <p className="section-note">
            Toca un resultado para apostar. Las cuotas son estimadas y flotan hasta el cierre del
            mercado; tus shares quedan fijas al apostar.
          </p>

          {days.map(({ label, markets: dayMarkets }) => (
            <section className="day-group" key={label}>
              <div className="day-head">
                <h2>{label}</h2>
                <span className="count">
                  {dayMarkets.length} {dayMarkets.length === 1 ? 'partido' : 'partidos'}
                </span>
              </div>
              <div className="market-grid">
                {dayMarkets.map((m) => (
                  <MarketCard
                    key={m.id}
                    market={m}
                    onPick={(market, outcome) => setPick({ market, outcome })}
                  />
                ))}
              </div>
            </section>
          ))}
        </>
      )}

      {view === 'positions' && (
        <>
          <div className="section-title">
            <h2>Mis jugadas</h2>
          </div>
          <Positions onToast={setToast} requireLogin={() => setLoginOpen(true)} />
        </>
      )}

      <footer className="footer">
        <p>
          <b>Cómo funciona:</b> cada partido es un pool. Al apostar recibes shares —esas sí quedan
          fijas—. Si aciertas, recuperas tu monto y los ganadores se reparten el dinero de los que
          fallaron, proporcional a sus shares. Quien apuesta antes recibe más shares por el mismo
          monto. Comisión: 2% solo sobre apuestas perdedoras.
        </p>
        <p style={{ marginTop: 8 }}>
          Golazo es un protocolo experimental sin auditoría externa todavía. Apostar implica riesgo
          de pérdida total del monto jugado. Solo mayores de 18 años. Juega responsablemente.
        </p>
      </footer>

      {pick && (
        <BetSheet
          market={pick.market}
          outcome={pick.outcome}
          onClose={() => setPick(null)}
          onToast={setToast}
          requireLogin={() => {
            setPick(null)
            setLoginOpen(true)
          }}
        />
      )}
      {loginOpen && <LoginSheet onClose={() => setLoginOpen(false)} onToast={setToast} />}
      {toast && <div className="toast">{toast}</div>}
    </>
  )
}
