# Oráculo de resultados: hallazgos e integración Chainlink CRE

Investigación realizada el 12 de junio de 2026 (el Mundial empezó el 11 de junio).

## Qué existe hoy

1. **Sí existe un oráculo Chainlink de los partidos del Mundial 2026 — pero es
   exclusivo.** ADI Predictstreet (el prediction market oficial de la FIFA)
   usa Chainlink como su infraestructura de oráculo exclusiva, con datos
   oficiales de FIFA/Genius Sports sobre el Chainlink Runtime Environment
   (CRE). No es un feed público consultable por otros protocolos.
2. **Myriad (Dastan)** también liquida sus +75 mercados del Mundial con
   Chainlink, usando datos del proveedor 55 Tech — de nuevo, integración
   propia, no un feed público.
3. **No existe un feed público on-chain** de resultados del Mundial en el
   catálogo de Chainlink (los feeds públicos son de precios). Los resultados
   deportivos se entregan vía integraciones a medida.
4. **Chainlink Functions está siendo descontinuado**: testnet cerró el 2 de
   junio de 2026 y mainnet cierra el **1 de septiembre de 2026** — en plena
   ventana post-torneo. Integrar Functions hoy sería construir sobre un
   producto muerto. El reemplazo oficial es **CRE** (en Early Access:
   `app.chain.link/cre/request-access`).
5. **Polymarket** liquida deportes con el **UMA Optimistic Oracle** (Polygon +
   conditional tokens). UMA OO está desplegado en Arbitrum y es permissionless
   — es la alternativa real si CRE no da acceso a tiempo.

## Arquitectura implementada

`src/oracle/GolazoCREAdapter.sol` — contrato consumidor CRE real, según la
[spec de consumer contracts](https://docs.chain.link/cre/guides/workflow/using-evm-client/onchain-write/building-consumer-contracts):

```
API deportiva (55 Tech / Sportmonks / SportsDataIO / Sportradar)
        │  (workflow CRE en TypeScript/Go, consenso del DON)
        ▼
KeystoneForwarder (dirección oficial por red, Forwarder Directory)
        │  onReport(metadata, report)
        ▼
GolazoCREAdapter  ── verifica forwarder + workflow author (+ workflowId opcional)
        │  proposeResult(marketId, outcome)
        ▼
GolazoPool ── challenge period → disputa con bond → finalize() → claims
```

Decisiones de seguridad:

- **El adaptador solo PROPONE.** Aunque el feed entregue un resultado erróneo,
  el challenge period + bond + fallo del multisig siguen delante de cualquier
  pago (test: `test_DisputeStillWorksAfterCREProposal`). El oráculo
  automatiza; no manda.
- Verificación por **workflow owner** (el nombre solo tiene 40 bits — colisionable,
  como advierte la doc de Chainlink) con pin opcional de `workflowId`.
- **Replay inofensivo**: `proposeResult` solo procede con el mercado Open; la
  re-entrega del mismo reporte revierte sin efectos.
- Payload del reporte: `abi.encode(uint256 marketId, uint8 outcome)`.

## Runbook de despliegue

1. Solicitar Early Access a CRE: `cre account access` o
   `app.chain.link/cre/request-access`.
2. Contratar la fuente de datos (los que ya operan on-chain: 55 Tech,
   Sportmonks, SportsDataIO; ideal dos fuentes y exigir acuerdo).
3. Escribir el workflow CRE (SDK TS o Go): trigger por cron tras
   `earliestResolveTime` de cada mercado → consulta las APIs → consenso →
   `WriteReport` al adaptador con `(marketId, outcome)`.
4. Desplegar `GolazoCREAdapter` con el KeystoneForwarder de Arbitrum One
   (tomar de la
   [Forwarder Directory](https://docs.chain.link/cre/guides/workflow/using-evm-client/forwarder-directory))
   y la address del dueño del workflow.
5. `pool.setOracle(adapter)`.
6. Mapear `marketId → partido` en la configuración del workflow usando el
   `rulesHash` del mercado como ancla (el workflow debe leer las mismas
   reglas que los apostadores).

## Panorama completo de oráculos evaluados (junio 2026)

| Oráculo | ¿Sirve para resultados del Mundial? | Estado |
| --- | --- | --- |
| **Chainlink CRE** | Sí (workflow propio + API deportiva) | Early Access; adaptador implementado |
| **UMA Optimistic Oracle V3** | Sí (aserciones humanas + DVM; es lo que usa Polymarket) | **Permissionless hoy en Arbitrum; adaptador implementado** |
| Chainlink Functions | Era la vía clásica | **Descontinuado** (testnet 02-jun-2026, mainnet 01-sep-2026) |
| **Pyth** | **No** — solo datos financieros (1 300+ feeds de precios: cripto, acciones, FX, commodities). No tiene producto de resultados deportivos | Descartado |
| Azuro | Oráculo deportivo real, pero acoplado a su propio protocolo de apuestas | Su despliegue en **Arbitrum fue discontinuado** (hoy: Polygon/Gnosis/Chiliz) |
| API3 / RedStone / Tellor | dAPIs/feeds de precios; Tellor admite datos arbitrarios pero con seguridad cripto-económica débil para montos altos | Descartados |
| Feed de ADI Predictstreet (FIFA oficial) | Datos oficiales FIFA vía Chainlink | **Exclusivo** de su plataforma; no consumible |

## Plan B implementado: UMA Optimistic Oracle V3

`src/oracle/GolazoUMAAdapter.sol` — desplegable **hoy**, sin permiso de nadie:

- **OOv3 en Arbitrum One: `0xa6147867264374F324524E30C02C331cF28aa879`**
  (registro oficial UMA, `networks/42161.json`).
- `assertResult(marketId, outcome)` es **permissionless**: cualquiera afirma el
  resultado depositando el bond mínimo de UMA en USDC. El texto de la aserción
  ata `marketId + rulesHash + outcome`, así los votantes de UMA verifican
  contra las mismas reglas que vieron los apostadores.
- Si la aserción sobrevive la liveness de UMA (o gana en el DVM tras disputa),
  el callback propone el resultado en el pool — donde **nuestro propio
  challenge period sigue aplicando**: dos capas optimistas independientes
  deben pasar antes de mover fondos (`test_GolazoDisputeStillWorksOnTopOfUMA`).
- El callback usa try/catch: si el mercado fue anulado mientras corría la
  liveness, la liquidación de UMA (y el bond del asertor) jamás se bloquea
  (`test_VoidedMarketDoesNotBlockUMASettlement`).
- Aserción falsa → el slot del mercado se libera y cualquiera puede re-asertar.

### Recomendación operativa

Para llegar a tiempo al torneo: **lanzar con UMA (Plan B) como oráculo
principal** — es permissionless, está vivo en Arbitrum y tiene el precedente
de Polymarket liquidando miles de millones en estos mismos partidos — y
migrar a CRE (Plan A) si el Early Access llega, con `setOracle()` sin
redesplegar nada.

## Plan C (operativo desde el día 1): multisig como oráculo

`setOracle(multisig 2/3)` con el mismo flujo de propuesta + disputa. Es lo
que protege a los usuarios mientras A o B entran en producción: el diseño del
pool hace que CUALQUIER oráculo sea disputable.
