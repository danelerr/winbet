# El mecanismo SB-DPM de Golazo

**Stake-Back Dynamic Pari-Mutuel** — especificación matemática formal.

Versión 1.0 · Implementado en `src/GolazoPool.sol` · Verificado en `test/GolazoPool.t.sol`

---

## 1. Notación

Un mercado tiene `n` resultados mutuamente excluyentes y exhaustivos,
indexados `i ∈ {0, …, n−1}` (para 1X2: 0 = local, 1 = empate, 2 = visita).
Todas las cantidades monetarias están en unidades de USDC (6 decimales).

| Símbolo | Significado | En el contrato |
| --- | --- | --- |
| `S_i` | Dinero real apostado al resultado `i` | `outcomePools[id][i]` |
| `T = Σ S_i` | Pool total del mercado | `market.totalPool` |
| `v_i` | Semilla virtual del resultado `i` (solo pricing) | `virtualSeed[id][i]` |
| `V = Σ v_i` | Semilla virtual total | `market.totalSeed` |
| `B_i = S_i + v_i` | Pool efectivo de pricing del resultado `i` | calculado en `bet()` |
| `D = T + V` | Pool efectivo total de pricing | calculado en `bet()` |
| `q_{u,i}` | Shares del usuario `u` en el resultado `i` | `shares[id][i][u]` |
| `Q_i = Σ_u q_{u,i}` | Shares totales del resultado `i` | `outcomeShares[id][i]` |
| `s_{u,i}` | Stake del usuario `u` en el resultado `i` | `stakes[id][i][u]` |
| `f` | Fee en fracción (`feeBps / 10 000`, cap 5%) | `market.feeBps` |
| `k` | Resultado ganador | `market.finalOutcome` |

Las semillas `v_i` se fijan al crear el mercado, dentro de
`[MIN_SEED, MAX_SEED] = [1, 1 000 000]` USDC, y representan un **prior de
probabilidad**: `p_i^{(0)} = v_i / V`. **Nunca se depositan ni se pagan.**

---

## 2. Emisión de shares (la apuesta)

Cuando un usuario apuesta `x ≥ minBet` al resultado `i`, recibe:

```
        ┌─────────────────────────────┐
        │  Δq = x · (D + x) / (B_i + x)  │
        └─────────────────────────────┘
```

y los estados se actualizan: `S_i ← S_i + x`, `T ← T + x`,
`q_{u,i} ← q_{u,i} + Δq`, `Q_i ← Q_i + Δq`.

La firma on-chain incluye protección de slippage estándar:
`bet(marketId, outcome, amount, minSharesOut, deadline)` — si apuestas que
llegaron antes empeoraron el precio por debajo de `minSharesOut`, la
transacción revierte en vez de ejecutarse peor que lo cotizado
(ver `docs/DECISIONES-DISENO.md`).

### 2.1 Interpretación

El **precio marginal** del resultado `i` es su probabilidad implícita
suavizada por semillas:

```
p_i = B_i / D
```

La fórmula de emisión usa el precio **post-trade** `p_i' = (B_i + x)/(D + x)`,
es decir, el apostador compra todas sus shares al precio que su propia apuesta
deja en el mercado: `Δq = x / p_i'`.

### 2.2 Por qué post-trade y no pre-trade

El precio justo de una apuesta de tamaño finito es la integral del precio
marginal a lo largo de la ejecución:

```
Δq* = ∫₀ˣ (D + u)/(B_i + u) du  =  x + (D − B_i) · ln(1 + x/B_i)
```

- **Pricing pre-trade** (`Δq = x·D/B_i`) **sobre-acredita**: una apuesta
  grande única recibiría más shares que la integral → explotable.
- **Pricing post-trade** (el nuestro) **sub-acredita**: `Δq ≤ Δq*` siempre
  (ver P5). Trocear la apuesta en pedazos converge a `Δq*` desde abajo pero
  nunca lo supera, y cada pedazo extra cuesta gas. No hay free lunch, y
  evitamos `ln()` en Solidity por completo.

### 2.3 Cotas de la emisión

Como `B_i ≤ D` (el pool de un resultado nunca excede el total):

```
x  ≤  Δq  ≤  Δq*  ≤  x · D/B_i  ≤  x · (T+V)/v_i
```

- Cota inferior: toda apuesta emite al menos `x` shares (precio ≤ 1).
- Cota superior global: acotada por la semilla mínima — sin overflow posible
  con valores realistas (`x·(D+x) < 2^256` requiere pools > 10^31 USDC).

---

## 3. Liquidación stake-back (el pago)

Si el oráculo finaliza el resultado `k` con `S_k > 0`:

```
L          = T − S_k                    (stakes perdedores)
fee        = ⌊L · f⌋                    (fee SOLO sobre perdedores)
profitPool = L − fee
```

```
        ┌──────────────────────────────────────────────┐
        │  payout(u) = s_{u,k} + ⌊q_{u,k} · profitPool / Q_k⌋  │
        └──────────────────────────────────────────────┘
```

Cada ganador recupera su stake íntegro más una fracción del dinero perdedor
proporcional a sus **shares** (no a su stake). Los perdedores no reciben nada.

Si `S_k = 0` (nadie apostó al ganador), el mercado se **anula** y todos
reembolsan el 100%.

---

## 4. Propiedades demostradas

### P1 — Conservación exacta (solvencia perfecta)

```
Σ_u payout(u) + fee + dust = T,    con  0 ≤ dust < #ganadores
```

*Demostración.* `Σ_u s_{u,k} = S_k` y
`Σ_u ⌊q_u·profitPool/Q_k⌋ ≤ profitPool` con déficit menor a 1 unidad por
ganador (piso de división entera). Entonces
`Σ payouts ≤ S_k + profitPool = S_k + L − fee = T − fee`. ∎

El contrato **nunca** promete más de lo que custodia; el operador nunca
aporta capital. Además `market.remaining` decrece con cada claim y actúa
como tope duro independiente: un error en un mercado no puede drenar otro.
Verificado por fuzzing en `testFuzz_ConservationAndStakeBack`.

### P2 — Stake-back: el ganador nunca pierde

`payout(u) ≥ s_{u,k}` trivialmente, porque el término de profit es no
negativo. Compárese con el pari-mutuel clásico con fee sobre el total, donde
si `S_k → T` el ganador recibe `s·(1−f) < s`: pierde dinero por ganar.

### P3 — Sin perdedores ⇒ reembolso exacto sin fee

Si `S_k = T`: `L = 0`, `fee = 0`, `profitPool = 0`, `payout(u) = s_{u,k}`.
El caso degenerado se maneja solo, sin ramas especiales en el código.

### P4 — Ventaja del madrugador (monotonicidad)

Para dos apuestas idénticas de monto `x` al mismo resultado `i`, la primera
recibe estrictamente más shares: tras la primera, `B_i` crece en `x` y `D`
crece en `x`, y como `B_i ≤ D`, el cociente `(D+x)/(B_i+x)` decrece.
Simétricamente, apostar al resultado **menos cargado** (contrarian) emite más
shares por dólar. Las shares ya emitidas **nunca se diluyen retroactivamente**
en cantidad; el flujo tardío hacia tu resultado compra shares más caras.
Verificado en `testFuzz_EarlyBirdMonotonicity` y
`test_ContrarianGetsMoreSharesPerDollar`.

Esto invierte el incentivo perverso del pari-mutuel vainilla (donde esperar
al último segundo es dominante) y resuelve el arranque en frío de liquidez.

### P5 — No free lunch por troceo

Sea `g(u) = (D+u)/(B_i+u)` el precio marginal inverso, decreciente en `u`
cuando `B_i < D`. El pricing post-trade valora toda la apuesta al precio
final: `Δq = x·g(x) ≤ ∫₀ˣ g(u)du = Δq*`. Trocear en `m` pedazos da
`Σ Δq_j ≤ Δq*` (suma inferior de Riemann), convergiendo a `Δq*` cuando
`m → ∞` — pero cada pedazo paga gas y `minBet` acota `m`. La ventaja máxima
obtenible está acotada por `Δq* − x·g(x)`, que a su vez está acotada por
`x·D/B_i`. Verificado en `testFuzz_NoFreeLunchFromChunking`.

### P6 — La manipulación cuesta dinero

**Wash betting** (apostar a todos los resultados): el atacante recupera su
stake del ganador y cobra profit de un pool que incluye sus propios stakes
perdedores menos la fee. Resultado neto: pierde exactamente
`f · (stakes perdedores propios)` más lo transferido a otros ganadores.
Con `f > 0` es estrictamente perdedor. Verificado en
`test_WashBettingAllOutcomesLosesFee`.

**Inflar el precio rival para comprar barato**: requiere stakear dinero real
en resultados que probablemente pierden; ese dinero pasa al profit pool de
TODOS los ganadores, no solo del atacante. La manipulación subsidia al
mercado.

### P7 — Las semillas no amenazan la solvencia

Las semillas entran solo en la fórmula de emisión (§2), jamás en la de pago
(§3). Una semilla mal calibrada distorsiona únicamente el reparto **relativo**
del profit pool entre ganadores del mismo resultado; P1 y P2 se cumplen para
cualquier `v_i > 0`. El riesgo de mis-calibración es de equidad fina, no de
fondos.

### P8 — El polvo está acotado y custodiado

El déficit por redondeo es `< 1` unidad (10⁻⁶ USDC) por ganador, queda en
`market.remaining` y solo puede ir a tesorería tras 180 días
(`sweepUnclaimed`). Nunca infla pagos.

---

## 5. Ejemplo numérico completo

Mercado 1X2 con semillas uniformes `v = (100, 100, 100)`, `V = 300`, fee 2%.

| Paso | Acción | Cálculo | Shares |
| --- | --- | --- | --- |
| 1 | Alice apuesta 1 000 a B | `1000·(300+1000)/(100+1000)` | **1 181.82** |
| 2 | Bob apuesta 1 000 a B | `1000·(1300+1000)/(1100+1000)` | **1 095.24** |
| 3 | Carol apuesta 8 000 a A | — | (pierde) |

Gana B: `T = 10 000`, `S_B = 2 000`, `L = 8 000`, `fee = 160`,
`profitPool = 7 840`, `Q_B = 2 277.06`.

| Usuario | Stake | Shares | Payout | Cuota efectiva |
| --- | ---: | ---: | ---: | ---: |
| Alice (temprana) | 1 000 | 1 181.82 | `1000 + 0.5190·7840` = **5 069.07** | 5.07x |
| Bob (tardío) | 1 000 | 1 095.24 | `1000 + 0.4810·7840` = **4 770.93** | 4.77x |
| Carol | 8 000 | — | 0 | — |

Verificación: `5 069.07 + 4 770.93 + 160 = 10 000` ✓ (pari-mutuel vainilla
habría pagado 4 900 a ambos; SB-DPM transfiere ~169 del tardío al temprano).
Este ejemplo es exactamente `test_ExampleSettlement`.

---

## 6. Cuotas y probabilidades para el frontend

- **Probabilidad implícita** (suavizada por semillas): `p_i = B_i / D`
  → `impliedProbability(id, i)`, escala 1e18.
- **Cotización exacta de una apuesta**: `quoteBet(id, i, x)` devuelve las
  shares a emitir y el payout estimado si `i` gana **con los pools actuales**.
- **Cuota decimal estimada**: `estimatedOdds(id, i, x) = payout/x`, escala
  1e18 (9.8x → `9.8e18`).

Las cuotas son **indicativas**: apuestas posteriores cambian el profit pool y
la distribución de shares. Lo que SÍ es inmutable desde el momento de apostar
es tu cantidad de shares — tu fracción del profit pool solo puede cambiar por
emisión nueva a precios más caros que los tuyos (P4). La cotización de la
última apuesta antes del cierre es exacta
(`test_QuotePayoutMatchesSettlement_WhenLastBet`).

---

## 7. Guía de calibración de parámetros

| Parámetro | Default | Guía |
| --- | --- | --- |
| `v_i` (semillas) | — | Proporcionales a un prior razonable (cuotas de mercado de referencia). Magnitud total `V` ≈ 1–5% del volumen esperado: semillas grandes amortiguan el price impact inicial; pequeñas premian más al primer apostador. Ej. favorito claro: `(600, 250, 150)` |
| `feeBps` | 200 (2%) | Sobre perdedores. Cap duro 500. Es la única fuente de ingresos del protocolo: `ingreso = f·L` por mercado |
| `challengePeriod` | 6 h | Entre 10 min y 7 días. Suficiente para detectar un resultado mal reporteado sin retrasar pagos en exceso |
| `disputeBond` | 500 USDC | Debe doler lo bastante para evitar griefing y ser accesible para un disputador honesto |
| `minBet` | 1 USDC | Anti-spam de polvo |
| `bettingCloseTime` | — | SIEMPRE antes del kickoff (sin apuestas en vivo en v1) |
| `earliestResolveTime` | — | ≥ kickoff + ~2 h (duración del partido) |

---

## 8. Comparación final de mecanismos

| Propiedad | PM vainilla | DPM (Pennock) | LMSR | **SB-DPM** |
| --- | :-: | :-: | :-: | :-: |
| Capital del operador | 0 | 0 | `b·ln(n)` | **0** |
| Solvencia garantizada | ✓ | ✓ | ✓ (con subsidio) | **✓** |
| Incentivo a apostar temprano | ✗ (castigado) | ✓ | ✓ | **✓** |
| Ganador nunca pierde | ✗ (fee) | ✗ | ✗ | **✓** |
| Solo aritmética racional | ✓ | según variante | ✗ (`exp/ln`) | **✓** |
| Caso "sin perdedores" sano | ✗ | ✗ | n/a | **✓ (automático)** |
| Cuota conocida al apostar | ✗ | parcial (shares fijas) | ✓ | **parcial (shares fijas)** |

La única propiedad que SB-DPM no ofrece es cuota absoluta bloqueada al
apostar — eso exige un AMM con riesgo de inventario (LMSR/CPMM) y por tanto
capital. Es el trade-off correcto bajo la restricción de capital cero; la
Fase 3 puede añadirlo sobre los mismos mercados.
