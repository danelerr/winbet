# Golazo — Prompt de continuidad (handoff para otro agente)

> **Cómo usar este archivo:** entrégalo entero como contexto inicial a otro
> agente. Contiene todo lo necesario para continuar el proyecto sin haber
> presenciado la conversación original. Está escrito como briefing técnico,
> en español (idioma del proyecto), con código/Solidity en inglés.
>
> **Nota sobre el nombre:** el repo se llama `winnow` y la app `golazo-app`;
> el producto se llama **Golazo**. El usuario mencionó "avasettle" al pedir
> este handoff — confirmar con él si es un rebranding pretendido antes de
> renombrar nada. Por ahora todo el código usa "Golazo".

---

## 1. Qué es el proyecto

Plataforma de **apuestas descentralizadas para los partidos del Mundial FIFA
2026**. Las apuestas son transacciones en **Arbitrum**, liquidadas en **USDC**.
Al apostar se registra la dirección; cuando el partido termina y se resuelve,
los ganadores cobran automáticamente del pozo. 

**Restricción dura del usuario (la más importante):** el operador NO debe
arriesgar capital propio. Nada de actuar como "la casa". El sistema es
**totalmente colateralizado**: el contrato nunca debe más de lo que custodia;
todo pago sale del pozo ya bloqueado.

Stack: Foundry (contratos) + React/Vite (frontend). Directorio raíz:
`/Users/daniel/Desktop/test/winnow`.

---

## 2. El mecanismo matemático: SB-DPM (Stake-Back Dynamic Pari-Mutuel)

Variante propia desarrollada en esta conversación, refinando el *Dynamic
Pari-mutuel Market* de Pennock (2004). **El núcleo matemático está cerrado y
demostrado; NO se debe cambiar, solo endurecer.** Spec formal completa con
demostraciones en `docs/MECANISMO-SBDPM.md`.

Notación: `S_i` = apostado al resultado `i`; `T = ΣS_i` pozo total; `v_i` =
semilla virtual (solo pricing, nunca se deposita ni se paga); `V = Σv_i`;
`B_i = S_i + v_i`; `D = T + V`; `Q_i` = shares totales del resultado `i`;
`f` = fee (feeBps/10000); `k` = resultado ganador.

**Emisión de shares al apostar `x` al resultado `i`:**
```
Δq = x · (D + x) / (B_i + x)
```
Usa precio post-trade → apostar temprano o contracorriente da más shares por
dólar (resuelve el arranque en frío del pari-mutuel clásico). Trocear apuestas
nunca supera la integral continua (sin free lunch). Solo `mul/div`, sin
`exp/ln` (a diferencia de LMSR) → barato y auditable en Solidity.

**Liquidación si gana `k` (stake-back):**
```
L          = T − S_k                 (stakes perdedores)
fee        = L · f                    (FEE SOLO SOBRE PERDEDORES)
profitPool = L − fee
payout(u)  = s_{u,k} + q_{u,k} · profitPool / Q_k
```

8 propiedades demostradas: (P1) conservación exacta `Σpayouts+fee+dust=T`;
(P2) el ganador nunca pierde su stake; (P3) sin perdedores → reembolso total
sin fee; (P4) ventaja del madrugador; (P5) sin free lunch por troceo; (P6) la
manipulación cuesta dinero; (P7) las semillas jamás amenazan la solvencia;
(P8) el polvo de redondeo está acotado y custodiado.

---

## 3. Contratos (`src/`)

### `GolazoPool.sol` (núcleo, ~700 LoC, custodia fondos)
Gestiona N mercados. Estados: `None, Open, ResultProposed, Disputed,
Resolved, Voided`.

Funciones principales (firmas exactas):
- `createMarket(string description, bytes32 rulesHash, uint8 outcomeCount, uint64 bettingCloseTime, uint64 earliestResolveTime, uint256[] seeds)` — solo owner o `marketCreator`. `rulesHash` ≠ 0 obligatorio.
- `bet(uint256 marketId, uint8 outcome, uint256 amount, uint256 minSharesOut, uint256 deadline)` — slippage + deadline protection.
- `betWithPermit(...same..., uint256 permitValue, uint256 permitDeadline, uint8 v, bytes32 r, bytes32 s)` — apuesta en 1 tx (EIP-2612). El `permit` va en try/catch (anti-griefing).
- `claim(uint256 marketId)`, `claimMany(uint256[] marketIds)`, `refund(uint256 marketId)`.
- `proposeResult(marketId, outcome)` — solo `oracle`, desde `earliestResolveTime`.
- `disputeResult(marketId)` — permissionless, deposita `disputeBond`, durante `challengePeriod`.
- `ruleDispute(marketId, bool voidMarket_, uint8 finalOutcome)` — solo owner.
- `finalize(marketId)` — permissionless, tras challenge period sin disputa.
- `voidMarket(marketId, reason)` (owner), `voidTimedOut(marketId)` (permissionless, 30d failsafe), `sweepUnclaimed(marketId)` (180d → treasury).
- Referidos: `setReferrer(address)` (inmutable, una vez, no self), `claimReferralReward(marketId)`.
- Posiciones: `transferPosition(marketId, outcome, from, to, stakeAmount, shareAmount)`, `setPositionOperator(operator, approved)`.
- Vistas: `quoteBet`, `previewPayout`, `getMarket`, `estimatedOdds`, `impliedProbability`, `getOutcomePools`, `getOutcomeShares`.
- Admin: `setOracle`, `setMarketCreator`, `setReferralShare`, `setTreasury`, `setParams`, `withdrawFees` (permissionless, va a treasury), `pause`/`unpause` (NO pausa claims/refunds).

Constantes clave: `MAX_FEE_BPS=500` (5%), `MAX_OUTCOMES=64` (cubre campeón
48 equipos), `MIN/MAX_CHALLENGE_PERIOD` (10min–7d), `TIMEOUT=30d`,
`SWEEP_DELAY=180d`, `MAX_REFERRAL_SHARE_BPS=5000`.

Roles: `owner` (multisig + timelock opcional; falla disputas, params, voids —
NO toca pools ni resultados finales), `oracle` (solo PROPONE), `marketCreator`
(solo crea), `treasury` (recibe fees). Parámetros se snapshotean por mercado
al crearlo (cambiarlos no afecta mercados vivos).

Seguridad: `ReentrancyGuard` + checks-effects-interactions; pagos pull;
`remaining` por mercado como tope duro (aislamiento entre mercados);
`referralReserve` apartado en `_resolve` para que `withdrawFees` no deje sin
fondos a los referidos.

### `GolazoPositions.sol` (wrapper ERC-1155, mercado secundario)
Tokeniza posiciones en 2 tokens fungibles por (mercado, outcome): STAKE
(paga 1:1 si gana o void) y SHARE (paga profitPool/winningShares si gana, 0
en void). `wrap`/`unwrap`/`redeem`. Requiere `setPositionOperator(wrapper,
true)` antes. Wrap solo con mercado Open.

### `src/oracle/GolazoUMAAdapter.sol` — **ORÁCULO PRINCIPAL**
Puente a **UMA Optimistic Oracle V3**. `assertResult(marketId, outcome)` es
**permissionless**: cualquiera afirma el resultado posteando el bond mínimo de
UMA en USDC. El texto de la aserción ata `marketId + rulesHash + outcome`.
Callbacks `assertionResolvedCallback`/`assertionDisputedCallback` (con
try/catch para no bloquear la liquidación de UMA si el mercado fue anulado).
**Dirección OOv3 en Arbitrum One: `0xa6147867264374F324524E30C02C331cF28aa879`**
(registro oficial UMA `networks/42161.json`).

### `src/oracle/GolazoCREAdapter.sol` — Chainlink CRE (DESPRIORIZADO)
El usuario decidió **no usar CRE** por ahora (UMA es suficiente). El adaptador
queda en el repo como opción futura, sin mantenimiento activo. Implementa
`IReceiver.onReport`. CRE está en Early Access; Chainlink Functions se
descontinúa (mainnet 01-sep-2026). No invertir esfuerzo aquí salvo que el
usuario lo reactive.

**Defensa en profundidad (clave):** cualquier oráculo SOLO propone. Todo
resultado pasa por el challenge period + bond + fallo del multisig antes de
mover fondos. Dos capas optimistas independientes (UMA liveness + challenge
period de Golazo).

---

## 4. Estado de los tests: 81 pasando ✅

```bash
forge test                       # 79 unit/fuzz/invariantes (local, rápido)
FOUNDRY_PROFILE=fork forge test  # 1 test de integración vs USDC REAL en fork de Arbitrum One
```
Suites: `GolazoPool.t.sol` (43), `GolazoFeatures.t.sol` (17), `GolazoUMAAdapter.t.sol`
(10), `GolazoCREAdapter.t.sol` (9), `GolazoPoolInvariant.t.sol` (2 invariantes
con handler), `fork/GolazoPoolFork.t.sol` (1). `test/tokens/TestUSDC.sol` es
ERC20Permit de 6 decimales solo para tests (NUNCA se despliega).

La invariante maestra (`invariant_ExactAccountingIdentity`) verifica una
**igualdad exacta** tras secuencias aleatorias de todas las acciones:
`balance(pool) = Σ held(m) + Σ bonds + Σ referralReserve + accruedFees`.

---

## 5. Despliegue

`script/Deploy.s.sol` — CREATE2 determinista, despliega `GolazoPool` +
`GolazoPositions`, con `TimelockController` opcional delante del owner.
Env vars: `USDC`, `OWNER` (multisig), `ORACLE`, `TREASURY`, `SALT`,
`TIMELOCK_DELAY`, y opcionales `FEE_BPS`/`CHALLENGE_PERIOD`/`DISPUTE_BOND`/`MIN_BET`.

USDC canónico: Arbitrum One `0xaf88d065e77c8cC2239327C5EDb3A432268e5831`,
Arbitrum Sepolia `0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d`.

```bash
export USDC=0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d OWNER=<multisig> \
  ORACLE=<umaAdapter o multisig> TREASURY=<fees> SALT=golazo-v1 TIMELOCK_DELAY=86400
forge script script/Deploy.s.sol --rpc-url $ARB_RPC --account deployer --broadcast --verify
```

---

## 6. Frontend (`golazo-app/`)

Vite + React 19. `npm install && npm run dev` (corre en demo sin chain).
Build y lint en verde. UI minimalista oscura con acento verde cancha, 100% en
español, mobile-first responsive (rediseñada: listado agrupado por día,
resultados en filas legibles, header sticky con blur).

Archivos clave:
- `src/lib/sbdpm.js` — **espejo exacto en BigInt de la matemática del contrato** (cotizaciones idénticas a on-chain).
- `src/lib/wallet.jsx` — capa de wallet con 3 backends intercambiables (la UI no sabe cuál): `demo` (cuenta de prueba, 250 USDC, cero registro), `injected` (MetaMask/Rabby), `embedded` (**slot Privy preparado**: email/teléfono/Google + smart account + gas patrocinado; falta `VITE_PRIVY_APP_ID` y enchufar el SDK).
- `src/lib/markets.jsx`, `demoData.js`, `config.js`, `format.js`.
- `src/lib/GolazoPoolABI.json` — ABI recortado, listo para viem en modo live.
- `src/components/` — Header, MarketCard, BetSheet, LoginSheet, Positions.

Modo live: setear `VITE_POOL_ADDRESS`, `VITE_USDC_ADDRESS`, `VITE_CHAIN_ID`,
`VITE_RPC_URL` → la misma UI lee on-chain con viem (falta cablear las escrituras
reales; `betWithPermit` para 1 firma, `claimMany` para "Cobrar todo").

**Estrategia anti-fricción acordada:** Web2 por fuera, Web3 invisible. Nivel 0:
probar sin registrarse (cuenta demo, ya implementada). Mainstream: Privy
embedded wallet + gas patrocinado. Avanzado: wallet propia. La UI NUNCA dice
"cuota garantizada" → siempre "shares fijas, payout estimado variable" y
riesgo explícito. **La fricción real no es la wallet (gas en Arbitrum ~$0.01),
es el on/off-ramp local Bolivia→USDC** — ahí está el trabajo de producto (P2P,
partner de rampa).

---

## 7. Decisiones de diseño tomadas (no relitigar sin motivo)

Documentado en `docs/DECISIONES-DISENO.md`. Se evaluó y **rechazó** una
propuesta "SB-DPM++" (ejecución por batches, commit-reveal, fee dinámica
anti-sniping, semillas con decaimiento, impact caps). Razones: Arbitrum **no
tiene mempool pública** (el sequencer ordena FCFS) → el front-running clásico
de L1 no aplica; **sin mercado secundario no hay MEV atómico**; varias de esas
defensas el mecanismo ya las tiene endógenamente. **Re-evaluar batches/
commit-reveal SOLO cuando el mercado secundario ERC-1155 haga posible el MEV
atómico.**

Se **aceptó e implementó**: protección slippage (`minSharesOut`/`deadline`),
`rulesHash` (compromiso inmutable de las reglas — el mayor riesgo es la
ambigüedad del resultado, no la matemática), y la suite de invariantes.

Posicionamiento vs Polymarket (por si surge): pool vs order book (siempre
ejecuta, sin spread, funciona en mercados chicos); modelo mental "apuesta" vs
"trading"; stake-back (acertar nunca te deja peor); foco fútbol + español +
Bolivia + referidos on-chain. No competimos por el trader de NY, sino contra
el bookie de WhatsApp (contra el cual la ventaja es: nadie puede negarte el
pago ni cerrarte la cuenta por ganar).

---

## 8. Documentación (⚠️ `docs/` está en `.gitignore`)

Existen en disco pero NO están en git. Contenido valioso — si el otro agente
no los ve, están aquí:
- `docs/MECANISMO-SBDPM.md` — spec matemática formal, 8 propiedades con demostraciones, ejemplo numérico, guía de calibración.
- `docs/DECISIONES-DISENO.md` — propuestas evaluadas/rechazadas con justificación.
- `docs/ORACULO.md` — panorama de oráculos (Pyth no sirve = solo precios; Azuro discontinuó Arbitrum; UMA principal), runbook, planes A/B/C.
- `docs/AUDITORIA.md` — paquete de pre-auditoría (alcance, invariantes a romper, supuestos de confianza).

Considerar sacar `docs/` del `.gitignore` para versionarlos.

---

## 9. Qué falta (próximos pasos, on-chain ya está completo)

**Bloqueante para mainnet:**
1. **Auditoría externa + bug bounty.** Único punto que no se puede hacer internamente. Paquete listo en `docs/AUDITORIA.md`.

**Operativo (off-chain, necesario para que funcione):**
2. **Bot asertor de UMA.** UMA verifica lo que alguien afirma; NO empuja datos. Falta un script off-chain que, tras cada partido (~2h después), consulte 2-3 APIs deportivas y llame `assertResult(marketId, outcome)` con el bond. Sin esto los mercados no se resuelven solos. Mejora opcional on-chain: recompensar al asertor con una porción de fees.

**Producto:**
3. Integración Privy (crear cuenta + API key → enchufar en el slot de `wallet.jsx`).
4. Cablear escrituras live con viem en el frontend (ABI ya extraído).
5. On/off-ramp local Bolivia (P2P / partner) — la fricción real.
6. Desplegar a **Arbitrum Sepolia** y probar el ciclo completo en testnet.
7. Frente regulatorio: apuestas + cripto en Bolivia caen bajo la Autoridad de Fiscalización del Juego (AJ); KYC/AML. Que sea descentralizado no descentraliza la responsabilidad legal del operador. Asesoría legal antes del lanzamiento.

---

## 10. Entorno y comandos

- Foundry `forge 1.5.1`, Solidity `^0.8.24`, OpenZeppelin **v5.6.1** (submódulo en `lib/`), forge-std.
- `remappings.txt`: `openzeppelin-contracts/=lib/openzeppelin-contracts/`, `forge-std/=lib/forge-std/src/`.
- Tras clonar: `git clone --recurse-submodules` (o `forge install`).
- Contratos: `forge build`, `forge test`, `FOUNDRY_PROFILE=fork forge test`, `forge fmt`.
- Frontend: `cd golazo-app && npm install && npm run dev` / `npm run build` / `npx eslint src`.
- Git: rama `main`, todo el código fuente/tests está committeado en `be5c6e4 "add landing"`; árbol limpio. **`docs/`, `out/`, `cache/`, `lib/openzeppelin-contracts` (submódulo) no se versionan como archivos normales.** No commitear ni pushear salvo que el usuario lo pida; si lo pide, crear rama (no commitear directo a main).

---

## 11. Reglas de trabajo que el usuario valora

- Pensar como experto (matemático, blockchain, apuestas/DeFi, riesgos), no solo ejecutar. El usuario pide opinión crítica: rebatir cuando algo está mal, no validar por validar (lo hizo varias veces con propuestas de otra IA — el rigor técnico fue bienvenido).
- Verificar siempre con tests/builds antes de afirmar que algo funciona. 81 tests + fork + build/lint del frontend es el estándar establecido.
- Honestidad sobre límites: el contrato no puede dar "cuota fija al apostar" sin asumir riesgo de inventario (excluido por la restricción capital-cero); la auditoría debe ser externa; el oráculo es el punto de confianza restante.
- Mantener la calidad de comentarios y estilo del código existente (NatSpec en contratos, comentarios que explican el "por qué").
