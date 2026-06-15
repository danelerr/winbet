/* Wallet layer — the friction strategy lives here.
 *
 * The app talks to ONE interface (useWallet) with three interchangeable
 * backends, so the UI never knows or cares how keys are managed:
 *
 *   demo      — in-memory wallet, instant fake txs. Zero friction: lets
 *               anyone feel the full product before touching crypto.
 *   injected  — MetaMask/Rabby/Coinbase via EIP-1193 + viem. Power users.
 *   embedded  — Privy (email/phone/Google login + smart account + sponsored
 *               gas). The mainstream path. Requires VITE_PRIVY_APP_ID; the
 *               adapter slot is below — UI code needs zero changes.
 *
 * On-chain bets use betWithPermit (one signature, no approve tx); with the
 * embedded smart-account path even that signature is bundled and gas is
 * sponsored, so the user just sees "Apostar".
 */
import { createContext, useCallback, useContext, useMemo, useState } from 'react'
import { DEMO_MODE } from './config'
import { DEMO_POSITIONS } from './demoData'

const WalletCtx = createContext(null)

const START_BALANCE = 250_000_000n // 250 USDC of demo balance

export function WalletProvider({ children }) {
  const [session, setSession] = useState(null) // {backend, address, label}
  const [balance, setBalance] = useState(0n)
  const [positions, setPositions] = useState([])

  const connect = useCallback(async (backend) => {
    if (backend === 'demo') {
      setSession({ backend: 'demo', address: '0xDEM0…G0LAZ0', label: 'Cuenta de prueba' })
      setBalance(START_BALANCE)
      setPositions(DEMO_POSITIONS.map((p) => ({ ...p })))
      return
    }
    if (backend === 'injected') {
      if (!window.ethereum) throw new Error('No se encontró una wallet. Instala MetaMask o usa la cuenta de prueba.')
      const [addr] = await window.ethereum.request({ method: 'eth_requestAccounts' })
      setSession({ backend: 'injected', address: addr, label: 'Wallet conectada' })
      // Live balances/positions come from chain reads when POOL_ADDRESS is set.
      setBalance(0n)
      setPositions([])
      return
    }
    if (backend === 'embedded') {
      // Privy adapter slot: initialize PrivyProvider with VITE_PRIVY_APP_ID,
      // login({ loginMethods: ['email','sms','google'] }), then expose the
      // smart-account address here. Gas is sponsored via their paymaster.
      throw new Error('Acceso con email/teléfono disponible muy pronto. Mientras tanto usa la cuenta de prueba.')
    }
  }, [])

  const disconnect = useCallback(() => {
    setSession(null)
    setBalance(0n)
    setPositions([])
  }, [])

  // Demo-mode transaction simulators. In live mode these call viem
  // writeContract(betWithPermit / claimMany) instead; same signatures.
  const debit = useCallback((amount) => {
    setBalance((b) => (b >= amount ? b - amount : b))
  }, [])
  const credit = useCallback((amount) => setBalance((b) => b + amount), [])

  const addPosition = useCallback((pos) => {
    setPositions((ps) => {
      const i = ps.findIndex((p) => p.marketId === pos.marketId && p.outcome === pos.outcome)
      if (i === -1) return [...ps, pos]
      const merged = { ...ps[i], stake: ps[i].stake + pos.stake, shares: ps[i].shares + pos.shares }
      return ps.map((p, j) => (j === i ? merged : p))
    })
  }, [])

  const removePositions = useCallback((marketId) => {
    setPositions((ps) => ps.filter((p) => p.marketId !== marketId))
  }, [])

  const value = useMemo(
    () => ({
      demoMode: DEMO_MODE,
      session,
      balance,
      positions,
      connect,
      disconnect,
      debit,
      credit,
      addPosition,
      removePositions,
    }),
    [session, balance, positions, connect, disconnect, debit, credit, addPosition, removePositions],
  )

  return <WalletCtx.Provider value={value}>{children}</WalletCtx.Provider>
}

// eslint-disable-next-line react-refresh/only-export-components
export function useWallet() {
  const ctx = useContext(WalletCtx)
  if (!ctx) throw new Error('useWallet fuera de WalletProvider')
  return ctx
}
