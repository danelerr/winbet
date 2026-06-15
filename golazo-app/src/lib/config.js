// Network & contract configuration.
//
// With VITE_POOL_ADDRESS unset the app runs in DEMO mode: full UX against
// local in-memory markets, no chain required. Point it at a deployment
// (Arbitrum Sepolia or One) to go live — the UI is identical.

export const CHAIN = {
  id: Number(import.meta.env.VITE_CHAIN_ID ?? 421614), // Arbitrum Sepolia
  name: import.meta.env.VITE_CHAIN_NAME ?? 'Arbitrum Sepolia',
  rpcUrl: import.meta.env.VITE_RPC_URL ?? 'https://sepolia-rollup.arbitrum.io/rpc',
}

export const POOL_ADDRESS = import.meta.env.VITE_POOL_ADDRESS ?? null
export const USDC_ADDRESS = import.meta.env.VITE_USDC_ADDRESS ?? null

export const DEMO_MODE = !POOL_ADDRESS

export const USDC_DECIMALS = 6
export const FEE_BPS = 200 // mirror of on-chain default, display only
