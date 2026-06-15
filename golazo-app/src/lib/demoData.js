// Demo markets: realistic WC2026 group-stage fixtures with live-looking
// pools. All BigInt USDC (6 decimals). Replaced by on-chain reads when
// VITE_POOL_ADDRESS is configured.

const U = (n) => BigInt(Math.round(n * 1e6))
const h = 3600

// approximate share supply for a pool that grew gradually
const q = (stake, seed, total, totalSeed) => {
  const s = U(stake)
  if (s === 0n) return 0n
  const integralish = Number(s) * 1.12 // early bets minted >1 share per USDC
  return BigInt(Math.round(Math.min(integralish, Number(s) * Number(U(totalSeed) + U(total)) / Number(U(seed) + U(stake)))))
}

function market(id, { home, away, flagH, flagA, group, kickoffIn, pools, seeds }) {
  const total = pools[0] + pools[1] + pools[2]
  const totalSeed = seeds[0] + seeds[1] + seeds[2]
  return {
    id,
    home,
    away,
    flagH,
    flagA,
    group,
    outcomes: [home, 'Empate', away],
    state: 'open',
    feeBps: 200,
    bettingCloseTime: Math.floor(Date.now() / 1000) + kickoffIn,
    pools: pools.map(U),
    seeds: seeds.map(U),
    shares: pools.map((p, i) => q(p, seeds[i], total, totalSeed)),
    totalPool: U(total),
    totalSeed: U(totalSeed),
    finalOutcome: null,
    rules: "Resultado a los 90' + descuento. Prórroga y penales no cuentan. Partido suspendido = reembolso total.",
  }
}

export const DEMO_MARKETS = [
  market(1, {
    home: 'México', away: 'Canadá', flagH: '🇲🇽', flagA: '🇨🇦', group: 'Grupo A',
    kickoffIn: 5 * h, pools: [48_200, 21_500, 17_300], seeds: [450, 300, 250],
  }),
  market(2, {
    home: 'Brasil', away: 'Marruecos', flagH: '🇧🇷', flagA: '🇲🇦', group: 'Grupo C',
    kickoffIn: 9 * h, pools: [88_400, 24_100, 15_800], seeds: [550, 250, 200],
  }),
  market(3, {
    home: 'Argentina', away: 'Dinamarca', flagH: '🇦🇷', flagA: '🇩🇰', group: 'Grupo D',
    kickoffIn: 27 * h, pools: [61_000, 18_400, 12_600], seeds: [550, 250, 200],
  }),
  market(4, {
    home: 'Bolivia', away: 'Italia', flagH: '🇧🇴', flagA: '🇮🇹', group: 'Grupo F',
    kickoffIn: 31 * h, pools: [9_800, 16_200, 41_500], seeds: [200, 300, 500],
  }),
  market(5, {
    home: 'España', away: 'Uruguay', flagH: '🇪🇸', flagA: '🇺🇾', group: 'Grupo H',
    kickoffIn: 50 * h, pools: [33_900, 15_700, 14_900], seeds: [450, 300, 250],
  }),
  market(6, {
    home: 'Estados Unidos', away: 'Japón', flagH: '🇺🇸', flagA: '🇯🇵', group: 'Grupo B',
    kickoffIn: 54 * h, pools: [25_600, 14_800, 19_100], seeds: [400, 300, 300],
  }),
]

// One already-resolved market so "Mis jugadas" shows a claimable win.
export const DEMO_RESOLVED = {
  ...market(99, {
    home: 'Ecuador', away: 'Ghana', flagH: '🇪🇨', flagA: '🇬🇭', group: 'Grupo E',
    kickoffIn: -20 * h, pools: [28_000, 11_000, 6_000], seeds: [400, 300, 300],
  }),
  state: 'resolved',
  finalOutcome: 2,
}

export const DEMO_POSITIONS = [
  // user bet 50 USDC on Ghana (outcome 2) early — and Ghana won
  { marketId: 99, outcome: 2, stake: U(50), shares: U(56.4) },
]
