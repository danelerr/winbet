import { useState } from 'react'
import { useWallet } from '../lib/wallet'

export default function LoginSheet({ onClose, onToast }) {
  const { connect } = useWallet()
  const [error, setError] = useState(null)

  async function go(backend) {
    try {
      setError(null)
      await connect(backend)
      onClose()
      if (backend === 'demo') {
        onToast(
          <>
            Cuenta de prueba lista: <b>250 USDC</b> de saldo demo. ¡A jugar!
          </>,
        )
      }
    } catch (e) {
      setError(e.message)
    }
  }

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-head">
          <h3>Entrar a Golazo</h3>
          <button className="sheet-close" onClick={onClose} aria-label="Cerrar">
            ×
          </button>
        </div>
        <p className="sheet-sub">Sin instalaciones, sin frases secretas. Elige cómo entrar.</p>

        <div className="login-options">
          <button className="login-btn" onClick={() => go('demo')}>
            <span className="ico">🎟️</span>
            <span>
              <div className="t">Probar con cuenta demo</div>
              <div className="d">250 USDC de prueba, sin registro. Siente el juego primero.</div>
            </span>
          </button>

          <button className="login-btn" disabled onClick={() => go('embedded')}>
            <span className="ico">📱</span>
            <span>
              <div className="t">Email, teléfono o Google</div>
              <div className="d">Cuenta automática, sin gas, sin wallet. Como cualquier app.</div>
            </span>
            <span className="soon">PRONTO</span>
          </button>

          <button className="login-btn" onClick={() => go('injected')}>
            <span className="ico">🦊</span>
            <span>
              <div className="t">Wallet propia (avanzado)</div>
              <div className="d">MetaMask, Rabby o Coinbase Wallet en Arbitrum.</div>
            </span>
          </button>
        </div>

        {error && (
          <p className="fineprint" style={{ color: 'var(--red)' }}>
            {error}
          </p>
        )}

        <p className="fineprint">
          Tu dinero queda bloqueado en un contrato público que nadie —ni nosotros— puede tocar.
          Los pagos a ganadores son automáticos y verificables.
        </p>
      </div>
    </div>
  )
}
