# Golazo — frontend

Interfaz web minimalista para los mercados SB-DPM del Mundial 2026
(contratos en el repo raíz, Arbitrum + USDC).

```bash
npm install
npm run dev      # demo completa sin chain (datos de muestra)
npm run build
```

## Modos

- **Demo (default)**: sin variables de entorno, la app corre la UX completa
  contra mercados en memoria usando la misma matemática SB-DPM del contrato
  (`src/lib/sbdpm.js`, espejo exacto en BigInt). Sirve para diseño, demos a
  inversionistas y onboarding sin fricción.
- **Live**: apuntar a un despliegue real:

```bash
VITE_POOL_ADDRESS=0x... VITE_USDC_ADDRESS=0x... VITE_CHAIN_ID=42161 \
VITE_RPC_URL=https://arb1.arbitrum.io/rpc npm run dev
```

## Estrategia anti-fricción (resumen)

La capa de wallet (`src/lib/wallet.jsx`) expone UNA interfaz con tres
backends intercambiables — la UI nunca sabe cómo se manejan las llaves:

1. **Cuenta demo** — saldo de prueba, cero registro. El usuario siente el
   producto completo antes de tocar cripto.
2. **Email/teléfono/Google (Privy)** — slot preparado: embedded wallet +
   smart account + gas patrocinado. Requiere `VITE_PRIVY_APP_ID` (cuenta en
   privy.io). El usuario nunca ve gas, redes ni firmas.
3. **Wallet propia** — MetaMask/Rabby vía EIP-1193 para usuarios avanzados.
   Con `betWithPermit` la apuesta es una sola firma (sin tx de approve).

Principios de la UI: nunca decir "cuota garantizada" (shares fijas, payout
estimado variable — siempre visible); riesgo explícito antes de confirmar;
"Cobrar todo" usa `claimMany` (una transacción).

## Estructura

```
src/lib/config.js      direcciones y modo demo/live
src/lib/sbdpm.js       matemática del mecanismo (espejo del contrato)
src/lib/wallet.jsx     capa de wallet (demo / inyectada / Privy-ready)
src/lib/markets.jsx    estado de mercados (demo local o reads on-chain)
src/lib/GolazoPoolABI.json  ABI recortado del contrato
src/components/        Header, MarketCard, BetSheet, LoginSheet, Positions
```
