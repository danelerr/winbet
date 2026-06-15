# Decisiones de diseño: evaluación de la propuesta "SB-DPM++"

Registro de qué propuestas de mejora se aceptaron, cuáles se difirieron y
cuáles se rechazaron, con su justificación técnica. Contexto: la propuesta
SB-DPM++ (batches + commit-reveal + seeds con decaimiento + fee dinámica +
impact caps + slippage protection) fue evaluada contra el modelo de amenazas
REAL del despliegue: **Arbitrum One, sin mercado secundario en v1**.

## Resumen

| Propuesta | Decisión | Razón corta |
| --- | --- | --- |
| `minSharesOut` + `deadline` | ✅ **Aceptada e implementada** | Correcta, barata, estándar DeFi |
| `marketRulesHash` | ✅ **Aceptada e implementada** | Ata apuestas, oráculo y disputas al mismo texto de reglas |
| Simulación económica fuerte | ✅ **Aceptada e implementada** | Suite de invariantes con handler (identidad contable exacta) |
| Oráculo optimista con disputa | ✅ Ya implementado desde v1 | `proposeResult`/`dispute`/`finalize` |
| Ejecución por batches | ❌ Rechazada para v1/v2 | Ataca un problema inexistente en Arbitrum; alto costo |
| Commit-reveal en ventana final | ❌ Rechazada | Crea una opción gratis; 2 tx en hora pico; sin mempool del que esconderse |
| Fee dinámica creciente (anti-sniping) | ❌ Rechazada | Lógicamente incapaz de disuadir al informado |
| Seeds con decaimiento `λ/(λ+T)` | ❌ Rechazada | Redundante: las seeds ya decaen solas |
| Impact cap por batch (`X_i ≤ ρ·B_i`) | ❌ Rechazada | Sin ataque identificado; el impacto ya es auto-penalizante |
| Re-evaluar batches/commit-reveal | ⏳ Cuando exista mercado secundario | El modelo de amenazas cambia con posiciones vendibles |

---

## 1. Aceptada: protección de slippage

`bet(marketId, outcome, amount, minSharesOut, deadline)`.

Entre la cotización (`quoteBet`) y la inclusión de la transacción, otras
apuestas pueden empeorar el precio de shares. `minSharesOut` hace que la
apuesta revierta en vez de ejecutarse peor que lo cotizado; `deadline` mata
transacciones rancias. Costo: dos comparaciones. Es el equivalente exacto del
`amountOutMin` de Uniswap y no tiene contras. Tests:
`test_SlippageProtection`, `test_DeadlineEnforced`.

## 1b. Aceptada: `marketRulesHash`

Cada mercado almacena al crearse el `keccak256` del documento completo de
reglas (definición de outcomes, cláusula 90'+descuento, política de
suspensión/postergación, fuentes de datos). El riesgo principal de Golazo no
es matemático sino semántico — "¿qué cuenta como resultado?" — y el hash hace
que apostadores, oráculo y fallos de disputa queden atados inmutablemente al
mismo texto. Costo: un `bytes32`. Tests: `test_CreateMarketRequiresRulesHash`,
`test_RulesHashStoredImmutably`.

## 1c. Aceptada: simulación económica como suite de invariantes

`test/GolazoPoolInvariant.t.sol`: un handler ejecuta secuencias aleatorias de
TODAS las acciones del protocolo (apuestas desde polvo hasta ballenas de 5M,
disputas, fallos, voids por owner y por timeout, claims, refunds, retiros de
fees, sweeps) sobre mercados con configuraciones extremas (fee 0%/2%/5%,
seeds mínimas de 1 USDC y seeds sesgadas 900 000:50:1). Tras **cada** acción
se verifica una identidad contable **exacta** (igualdad, no desigualdad):

```
balance(pool) = Σ_m held(m) + Σ_m bond(m) + accruedFees
```

donde `held(m)` = `totalPool` si el mercado no liquidó y `remaining` si
liquidó. Cualquier bug de matemática de pagos, doble claim o fuga entre
mercados rompe la identidad de inmediato.

## 2. Rechazada: ejecución por batches

La justificación de la propuesta es "un bot puede ver tu apuesta en la mempool
y adelantarse". **En Arbitrum One no existe mempool pública**: las
transacciones van directo al sequencer y se ordenan first-come-first-served;
solo son visibles cuando ya están secuenciadas. El front-running clásico de
L1 no es ejecutable. (Timeboost subasta un carril expreso con ~200 ms de
ventaja para *back-running*, irrelevante a escala humana de apuestas.)

Más fundamental: **sin mercado secundario no existe MEV atómico**. Un
sandwich requiere ida y vuelta (comprar antes, vender después). En v1 las
shares no se pueden vender: quien "se adelanta" a una apuesta informada solo
está... apostando antes, asumiendo riesgo completo del partido hasta su
resolución. Eso no es extracción, es una apuesta. Y quien copia DESPUÉS de
ver una apuesta confirmada paga un precio peor por construcción (P4) — el
mecanismo ya penaliza la imitación.

Contra esos beneficios marginales, los costos de batching son concretos:
- Alguien debe ejecutar cada batch (keeper + gas perpetuo) o se necesita
  liquidación perezosa (apuestas pendientes, escrow, reembolsos si
  `minSharesOut` falla dentro del batch — complejidad de estado considerable).
- La UX empeora: "tu apuesta se confirma en ~18 segundos, quizás" vs
  confirmación inmediata con precio garantizado por `minSharesOut`.
- **No elimina el troceo**: dividir entre batches *adyacentes* conserva
  exactamente la misma ventaja acotada que el troceo de v1 (suma inferior de
  Riemann); el batching solo lo discretiza.
- Cada línea extra es superficie de auditoría, y el riesgo #1 real para los
  fondos es un bug, no MEV.

## 3. Rechazada: commit-reveal en la ventana final

Tres defectos:

1. **Opción gratis o escrow ciego.** Si el commit no bloquea fondos, el
   usuario comete y solo revela si el mercado se movió a su favor: una opción
   gratuita contra el pool. Si el commit bloquea fondos sin revelar outcome,
   el usuario compra a precio desconocido y hay que diseñar reembolsos por
   no-reveal — griefing y complejidad.
2. **Dos transacciones en el peak de volumen.** En apuestas deportivas la
   mayor parte del dinero llega en los últimos minutos antes del kickoff;
   exigir commit+reveal exactamente ahí castiga al usuario normal (el de
   WhatsApp/QR que queremos captar) para defenderse de un bot que en Arbitrum
   no puede ver nada pendiente de todos modos.
3. El secreto protegido (a qué outcome apuestas) deja de ser secreto segundos
   después y copiar al revelador ya cuesta precio peor (P4).

Re-evaluar solo si Golazo migra a una cadena con mempool pública.

## 4. Rechazada: fee dinámica creciente cerca del cierre

Esta es la pieza con el **error lógico** más claro: la fee de Golazo se cobra
solo sobre stakes perdedores (de ahí sale stake-back, P2). Una sobre-fee
tardía sobre perdedores **no puede disuadir al apostador tardío informado,
porque el informado no espera perder** — su stake esperado no paga la fee.
Castiga exactamente al equivocado tardío (el recreativo que apuesta camino al
estadio) y no toca al sniper con información de alineaciones.

El impuesto correcto a la información tardía ya existe y opera del lado
correcto: la curva de emisión da menos shares por dólar a quien llega tarde a
un resultado cargado, **gane o pierda**. Añadir `f_b(t)` duplica el concepto,
rompe la fórmula cerrada de `profitPool` (habría que acumular `Σ X_i^b·f_b`
por batch y por outcome) y complica el statement de conservación. Además,
penalizar el volumen tardío es penalizar donde está la liquidez en deportes.

## 5. Rechazada: seeds con decaimiento `v_eff = v⁰·λ/(λ+T)`

Redundante: **las seeds ya decaen naturalmente en influencia relativa**. El
precio es `p_i = (S_i + v_i)/(T + V)`; cuando `T ≫ V`, los términos de
semilla son ruido — exactamente el comportamiento de "prior bayesiano que se
desvanece" buscado, sin función extra. Con `V` = 300 USDC y un pool de
30 000, la seed ya pesa < 1%.

El decaimiento explícito sí tiene costos: `B_i` deja de ser función simple
del estado (depende de `T` en cada lectura), las demostraciones de
no-free-lunch y monotonicidad (P4, P5) dejan de ser inmediatas y habría que
rehacerlas con `g(u)` no racional simple, y aparecen nuevas rutas de
redondeo. Pagar eso para acelerar un efecto que ocurre solo es mala economía
de auditoría. La defensa correcta contra seeds mal calibradas ya existe: P7
(las seeds jamás tocan la solvencia, solo el reparto relativo) más la guía de
calibración (`V` ≈ 1–5% del volumen esperado).

## 6. Rechazada: impact cap por batch

Una apuesta enorme no rompe la solvencia (P1) y su impacto de precio lo paga
el propio ballena: recibe shares al precio post-trade que él mismo empeoró
(§2.2 del mecanismo), y deja los demás outcomes baratos, invitando a la
corrección — que es como un mercado debe responder. Sin mercado secundario no
hay "flash crash" explotable. El cap, en cambio, rechaza al apostador grande
legítimo (justo el cliente que los bookies informales no pueden atender) o lo
obliga a fragmentarse, que es lo que decíamos querer evitar. Sin un ataque
concreto que lo justifique, es fricción pura.

## 7. Criterio general

El núcleo matemático de un protocolo de dinero debe optimizar
**demostrabilidad por encima de sofisticación**. Cada mecanismo añadido se
paga tres veces: en gas, en UX y en superficie de auditoría. Las cuatro
propuestas rechazadas comparten el mismo patrón: defienden contra amenazas
inexistentes en el entorno real de despliegue (Arbitrum FCFS, sin mercado
secundario) o duplican defensas que el mecanismo ya tiene de forma endógena
(la curva de precios ES el anti-sniping; la dilución relativa ES el
decaimiento de seeds; el price impact ES el impact cap).

La única condición que invalida este análisis está identificada: **cuando las
posiciones se tokenicen (ERC-1155) y exista mercado secundario, el MEV
atómico se vuelve posible** y batching/commit-reveal deben re-evaluarse con
ese modelo de amenazas. Esa re-evaluación está en la hoja de ruta de Fase 2.
