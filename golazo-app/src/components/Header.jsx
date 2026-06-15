import { useWallet } from '../lib/wallet'
import { fmtUSDC } from '../lib/format'

export default function Header({ view, setView, openLogin, openPositionsCount }) {
  const { session, balance, disconnect } = useWallet()

  return (
    <header className="header">
      <div className="brand">
        <span className="brand-name">
          G<em>⚽</em>LAZO
        </span>
        <span className="brand-tag">Mundial 2026</span>
      </div>

      <nav className="nav">
        <button className={view === 'markets' ? 'active' : ''} onClick={() => setView('markets')}>
          Partidos
        </button>
        <button className={view === 'positions' ? 'active' : ''} onClick={() => setView('positions')}>
          Mis jugadas
          {openPositionsCount > 0 && <span className="badge">{openPositionsCount}</span>}
        </button>
      </nav>

      <div className="wallet-chip">
        {session ? (
          <>
            <div className="wallet-balance">
              <div className="amount">{fmtUSDC(balance)} USDC</div>
              <div className="label">{session.label}</div>
            </div>
            <button className="btn btn-ghost" onClick={disconnect}>
              Salir
            </button>
          </>
        ) : (
          <button className="btn btn-primary" onClick={openLogin}>
            Entrar
          </button>
        )}
      </div>
    </header>
  )
}
