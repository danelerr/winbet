# Golazo — Mercados de apuestas SB-DPM para el Mundial 2026

Mercados de apuestas **totalmente colateralizados** en USDC sobre Arbitrum, para
partidos del Mundial 2026 (1X2: local / empate / visita). Construido con Foundry.

El mecanismo es un **Stake-Back Dynamic Pari-Mutuel (SB-DPM)**: un refinamiento del
*Dynamic Pari-mutuel Market maker* de Pennock (2004) con dos mejoras que lo hacen
estrictamente más seguro y atractivo que el pari-mutuel clásico, manteniendo su
propiedad central: **el contrato nunca debe más de lo que tiene** y el operador
no necesita aportar capital jamás.

## Por qué SB-DPM y no otro modelo

| Modelo | Capital del operador | Problema |
| --- | --- | --- |
| Fixed-odds (casa tradicional) | Alto, riesgo de quiebra | Eliminado: viola la restricción |
| LMSR | Pérdida garantizada hasta `b·ln(n)` | Subsidio real + `exp/ln` en Solidity |
| LS-LMSR | ~0 (vig cubre pérdida) | `exp/ln` en Solidity: enorme superficie de auditoría |
| Pari-mutuel vainilla | 0 | **Roto estratégicamente**: apostar al último segundo es dominante → pools vacíos → arranque en frío |
| **SB-DPM (este protocolo)** | **0** | Resuelve el arranque en frío con solo `mul/div` |

El defecto fatal del pari-mutuel vainilla: tu cuota se diluye con cada apuesta
posterior a tu mismo resultado, así que lo racional es esperar al cierre. SB-DPM
invierte ese incentivo: **apostar temprano emite más shares por dólar**.

> 📐 **Especificación matemática formal** (definiciones, demostraciones de las 8
> propiedades, ejemplo numérico y guía de calibración):
> [`docs/MECANISMO-SBDPM.md`](docs/MECANISMO-SBDPM.md)
>
> 🧭 **Decisiones de diseño** (evaluación de batches, commit-reveal, seeds con
> decaimiento, fee dinámica — qué se aceptó y qué se rechazó y por qué):
> [`docs/DECISIONES-DISENO.md`](docs/DECISIONES-DISENO.md)

## El mecanismo

### 1. Emisión de shares a precio dinámico

Apostar `x` al resultado `i` emite:

```
Δq = x · (D + x) / (B + x)
```

donde `B = S_i + v_i` (pool del resultado + semilla virtual) y `D = T + V`
(pool total + semillas totales). Propiedades demostradas en tests:

- `B ≤ D` siempre → `Δq ≥ x` (precio ≤ 1).
- Apostar antes, o contra la corriente, emite estrictamente más shares por dólar
  → recompensa la información temprana y arranca la liquidez.
- El precio *post-trade* hace que trocear una apuesta se acerque, pero **nunca
  supere**, la integral de precio continuo (`testFuzz_NoFreeLunchFromChunking`):
  no hay free lunch.
- Las semillas `v_i` son priors **solo para pricing**: nunca se depositan ni se
  pagan. Una semilla mal calibrada solo sesga el reparto relativo entre
  apostadores del mismo resultado — jamás amenaza la solvencia.

### 2. Liquidación stake-back con fee solo sobre perdedores

Si gana el resultado `k`:

```
L          = T − S_k                  (dinero perdedor)
fee        = L · feeBps / 10 000      (cap duro 5%)
profitPool = L − fee
payout(u)  = s_u + q_u · profitPool / Q_k
```

- **El ganador nunca pierde** (`payout ≥ stake`). En el pari-mutuel vainilla con
  fee sobre el total, si todos apuestan al ganador ¡pierden la fee!
- Conservación exacta: `Σ payouts + fee = T` (módulo polvo de división entera,
  que queda dentro del mercado y se barre a tesorería a los 180 días).
- El caso "sin perdedores" degenera automáticamente en reembolso total con fee
  cero — sin casos especiales.
- Wash-betting (apostar a todos los resultados) pierde exactamente la fee sobre
  las propias apuestas perdedoras: la manipulación siempre cuesta dinero.

## Arquitectura

Un solo contrato inmutable, `src/GolazoPool.sol`, gestiona N mercados.

```
createMarket (owner, con semillas/prior por outcome)
   │
   ▼
 Open ──── bet() hasta bettingCloseTime ────┐
   │                                        │
   │ proposeResult (oracle,                 │ sin propuesta en 30 días
   │ desde earliestResolveTime)             ▼
   ▼                                   Voided ◄── voidMarket (owner)
 ResultProposed                            ▲
   │            │                          │
   │ sin        │ disputeResult            │ ruleDispute(void) /
   │ disputa    │ (cualquiera + bond)      │ timeout 30 días /
   ▼            ▼                          │ pool ganador vacío
 finalize()   Disputed ── ruleDispute ─────┤
 (cualquiera)   │         (owner)          │
   ▼            ▼                          ▼
        Resolved ── claim()         Voided ── refund()
```

- **Oráculo optimista**: el `oracle` propone el resultado; durante
  `challengePeriod` (default 6 h) cualquiera puede disputar depositando un bond
  en USDC. Sin disputa, `finalize()` es permissionless. Bond devuelto si el
  disputador tenía razón; confiscado a fees si no (anti-griefing).
- **Void = reembolso total**: partido suspendido, mercado ambiguo, oráculo caído
  o resultado sin apostadores → todos recuperan el 100%, sin fee.
- **Failsafe sin confianza**: si oráculo u owner desaparecen, `voidTimedOut()`
  permite a cualquiera anular el mercado tras 30 días. Los fondos nunca quedan
  bloqueados.

### Mitigaciones de riesgo

| Riesgo | Mitigación |
| --- | --- |
| Insolvencia | Conservación exacta por construcción; solo `mul/div`, sin `exp/ln` |
| Drenaje cruzado entre mercados | Contabilidad `remaining` por mercado = tope duro de pago |
| Reentrancy | `nonReentrant` + checks-effects-interactions en todo flujo de fondos |
| Resultado erróneo | Challenge period + bond + fallo del owner (multisig) |
| Apostar con el partido empezado | `bettingCloseTime` estricto antes del kickoff |
| Oráculo/owner desaparecen | `voidTimedOut` permissionless (30 días) → refunds |
| Rug del operador | Owner no toca pools; solo fees (cap 5%); claims/refunds **no pausables** |
| Cambio de reglas a mercados vivos | `feeBps`, `challengePeriod` y semillas congelados al crear |
| Manipulación de precios (wash betting) | Costo = fee sobre stakes perdedores propios (test dedicado) |
| Troceo de apuestas para mejorar precio | Acotado por la integral continua; nunca supera el límite `x·D/B` |
| Pool ganador vacío | Auto-void y reembolso total |
| Dust / fondos huérfanos | `sweepUnclaimed` tras 180 días, solo a tesorería |

### Supuestos de confianza

1. El `owner` debería ser un **multisig** (p. ej. Safe 3/5). Decide disputas y
   puede anular mercados no resueltos. No puede robar pools ni alterar
   resultados ya finales.
2. El `oracle` es intercambiable. Integración Chainlink CRE implementada en
   `src/oracle/GolazoCREAdapter.sol` (ver [`docs/ORACULO.md`](docs/ORACULO.md):
   hallazgos, runbook y planes B/C con UMA o multisig). Cualquier oráculo
   solo *propone*: el challenge period siempre aplica.
3. Colateral: ERC20 estándar sin fee-on-transfer ni rebasing (USDC ✓).

## Desarrollo

```bash
git clone --recurse-submodules <repo>   # deps: forge-std + openzeppelin (submódulos)
forge build
forge test                              # 81 tests: unitarios + fuzz + invariantes con handler
FOUNDRY_PROFILE=fork forge test         # integración contra el USDC REAL de Arbitrum One
```

El fork test (`test/fork/GolazoPoolFork.t.sol`) corre el ciclo completo contra el
FiatTokenProxy canónico de Circle en un fork de mainnet — ningún contrato simulado
en la ruta de producción. (`test/tokens/TestUSDC.sol` existe solo porque el USDC
real no se puede mintear en una chain local para fuzzing; jamás se despliega.)

Tests clave:
- `test_ExampleSettlement` — shares, conservación, stake-back y ventaja del madrugador.
- `testFuzz_ConservationAndStakeBack` — para cualquier distribución:
  `Σ pagos + fee + dust == pool` y todo ganador recibe ≥ su stake.
- `testFuzz_NoFreeLunchFromChunking` — trocear apuestas no genera ventaja ilimitada.
- `testFuzz_VoidAlwaysMakesWhole` — todo void devuelve el 100%.

## Despliegue (Arbitrum)

```bash
export USDC=0xaf88d065e77c8cC2239327C5EDb3A432268e5831   # Arbitrum One
export OWNER=<multisig> ORACLE=<reporter> TREASURY=<fees>
forge script script/Deploy.s.sol --rpc-url $ARB_RPC --account deployer --broadcast --verify
```

Defaults: fee 2% sobre perdedores (cap 5%), challenge 6 h, bond 500 USDC, apuesta mínima 1 USDC.

### Creación de mercados

- Outcomes **mutuamente excluyentes y exhaustivos**. Para 1X2 especifica:
  *"Resultado a los 90' + descuento; prórroga y penales no cuentan"*.
- Semillas = prior razonable por outcome, p. ej. `[400e6, 300e6, 300e6]` para un
  favorito local suave. Magnitud recomendada: 1–5% del volumen esperado del
  mercado (las semillas grandes amortiguan el price impact inicial; las pequeñas
  premian más al primer apostador).

## Estado del proyecto (12-jun-2026)

| Componente | Estado |
| --- | --- |
| Núcleo SB-DPM (apuestas, resolución, claims, voids) | ✅ Completo, 8 propiedades demostradas |
| Protección slippage (`minSharesOut`/`deadline`) + `rulesHash` | ✅ |
| `betWithPermit` (una sola transacción con EIP-2612) | ✅ |
| `claimMany` (cobro multi-mercado en una tx) | ✅ |
| Roles separados (`marketCreator` ≠ owner) + timelock opcional en deploy | ✅ |
| Mercados de hasta 64 outcomes (campeón con 48 equipos) | ✅ |
| Transferencia de posiciones + wrapper ERC-1155 (`GolazoPositions`) | ✅ |
| Referidos on-chain (share de fee sobre stakes perdedores referidos) | ✅ |
| Oráculos: adaptadores UMA OOv3 (desplegable hoy) y Chainlink CRE | ✅ |
| Deploy determinista CREATE2 + TimelockController opcional | ✅ |
| Tests: 81 unitarios/fuzz/invariantes + fork contra USDC real | ✅ |
| Paquete de pre-auditoría | ✅ [`docs/AUDITORIA.md`](docs/AUDITORIA.md) |
| **Auditoría externa** | ⬜ Pendiente (bloqueante para mainnet) |
| Bot asertor UMA / workflow CRE (off-chain) | ⬜ Pendiente |
| Frontend + paymaster gasless + licencias/KYC | ⬜ Fuera de este repo |

## Hoja de ruta restante

- Auditoría externa + bug bounty (lo único bloqueante on-chain).
- Off-chain: bot asertor de resultados, workflow CRE (Early Access), subgraph.
- Fase 3: cuotas bloqueadas al apostar (requiere AMM con riesgo de inventario).

## Avisos

- Sin auditoría externa todavía: **no desplegar a mainnet con fondos reales sin auditoría**.
- Apuestas deportivas con cripto pueden requerir licencias de juego, KYC/AML y
  restricciones por jurisdicción. Esto es código, no asesoría legal.
