// Client-side mirror of GolazoPool's SB-DPM math (BigInt, exact).
// Used for instant quotes in demo mode and optimistic previews on-chain
// (the authoritative quote is always pool.quoteBet on the contract).

const BPS = 10_000n

// shares minted: Δq = x · (D + x) / (B + x)
export function quoteShares(market, outcome, amount) {
  const b = market.pools[outcome] + market.seeds[outcome]
  const d = market.totalPool + market.totalSeed
  return (amount * (d + amount)) / (b + amount)
}

// estimated payout if `outcome` wins, given current pools
export function quotePayout(market, outcome, amount) {
  const sharesOut = quoteShares(market, outcome, amount)
  const losing = market.totalPool - market.pools[outcome]
  const profit = losing - (losing * BigInt(market.feeBps)) / BPS
  const q = market.shares[outcome] + sharesOut
  const payout = amount + (q === 0n ? 0n : (sharesOut * profit) / q)
  return { sharesOut, payout }
}

// seed-smoothed implied probability, in [0,1] as a float (display only)
export function impliedProb(market, outcome) {
  const b = market.pools[outcome] + market.seeds[outcome]
  const d = market.totalPool + market.totalSeed
  return d === 0n ? 0 : Number(b) / Number(d)
}

// settlement payout for a held position (resolved market)
export function settledPayout(market, position) {
  if (market.state === 'voided') return position.stake
  if (market.state !== 'resolved' || position.outcome !== market.finalOutcome) return 0n
  const losing = market.totalPool - market.pools[market.finalOutcome]
  const profit = losing - (losing * BigInt(market.feeBps)) / BPS
  const qTotal = market.shares[market.finalOutcome]
  return position.stake + (qTotal === 0n ? 0n : (position.shares * profit) / qTotal)
}
