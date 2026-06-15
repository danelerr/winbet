/* Markets store. Demo mode mutates local state with the exact SB-DPM math
 * (src/lib/sbdpm.js mirrors the contract); live mode swaps these functions
 * for viem reads (getMarket/quoteBet) + writes without touching the UI.
 */
import { createContext, useCallback, useContext, useMemo, useState } from 'react'
import { DEMO_MARKETS, DEMO_RESOLVED } from './demoData'

const MarketsCtx = createContext(null)

export function MarketsProvider({ children }) {
  const [markets, setMarkets] = useState(() => [...DEMO_MARKETS, DEMO_RESOLVED])

  // Apply a bet to local market state (demo) — same state transition as the
  // contract's _bet.
  const applyBet = useCallback((marketId, outcome, amount, sharesOut) => {
    setMarkets((ms) =>
      ms.map((m) => {
        if (m.id !== marketId) return m
        const pools = m.pools.map((p, i) => (i === outcome ? p + amount : p))
        const shares = m.shares.map((q, i) => (i === outcome ? q + sharesOut : q))
        return { ...m, pools, shares, totalPool: m.totalPool + amount }
      }),
    )
  }, [])

  const value = useMemo(() => ({ markets, applyBet }), [markets, applyBet])
  return <MarketsCtx.Provider value={value}>{children}</MarketsCtx.Provider>
}

// eslint-disable-next-line react-refresh/only-export-components
export function useMarkets() {
  const ctx = useContext(MarketsCtx)
  if (!ctx) throw new Error('useMarkets fuera de MarketsProvider')
  return ctx
}
