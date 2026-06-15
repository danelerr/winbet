# Paquete de pre-auditoría — Golazo

Material preparado para la firma auditora. La auditoría externa en sí es el
único punto del plan de producción que no puede completarse internamente:
los errores propios son invisibles para el autor — incluido el autor de este
documento.

## Alcance

| Contrato | LoC aprox. | Rol | Custodia fondos |
| --- | ---: | --- | :-: |
| `src/GolazoPool.sol` | ~700 | Núcleo: mercados, apuestas SB-DPM, resolución optimista, claims, referidos, transferencia de posiciones | **Sí** |
| `src/GolazoPositions.sol` | ~150 | Wrapper ERC-1155 (mercado secundario) | Sí (posiciones envueltas) |
| `src/oracle/GolazoUMAAdapter.sol` | ~200 | Puente UMA OOv3 → proposeResult | Bonds en tránsito |
| `src/oracle/GolazoCREAdapter.sol` | ~110 | Receptor Chainlink CRE → proposeResult | No |

Dependencias: OpenZeppelin v5.6.1 (submódulo pineado), sin proxies ni
upgradeabilidad. Colateral: USDC canónico de Arbitrum (sin fee-on-transfer,
sin rebasing — supuesto duro).

## Invariantes que la auditoría debe intentar romper

1. **Identidad contable exacta** (la propiedad maestra):
   `balance(pool) = Σ_m held(m) + Σ_m bond(m) + Σ_m referralReserve(m) + accruedFees`,
   donde `held(m)` = `totalPool` si no liquidó, `remaining` si liquidó.
   Verificada mecánicamente en `invariant_ExactAccountingIdentity`.
2. **Stake-back**: todo ganador recibe ≥ su stake (mientras no transfiera su
   posición voluntariamente).
3. **Aislamiento entre mercados**: `remaining` por mercado es tope duro; un
   bug en un mercado no puede pagar con fondos de otro.
4. **Conservación en transferencias de posición**: `transferPosition` mueve
   stake y shares sin crear ni destruir derechos (Σ stakes y Σ shares por
   outcome constantes).
5. **Solvencia del wrapper**: `GolazoPositions` nunca emite tokens que no
   pueda respaldar (wrap solo en estado Open; settle único por mercado).
6. **Fondos nunca atrapados**: cualquier estado alcanza Resolved o Voided
   (failsafe `voidTimedOut` permissionless a 30 días).
7. **Reserva de referidos**: `Σ rewards ≤ referralReserve ≤ fee`;
   `withdrawFees` no puede dejar sin fondos a los referidos.

## Supuestos de confianza declarados (no son hallazgos)

- `owner` (multisig + timelock opcional) falla disputas, anula mercados no
  resueltos, ajusta parámetros con caps. No puede tocar pools ni resultados
  finales. Claims/refunds no pausables.
- `oracle` solo propone; todo pasa por challenge period + bond.
- `marketCreator` solo crea mercados (parámetros snapshot, no puede alterarlos).
- Semillas virtuales: afectan solo el reparto relativo intra-outcome (P7 del
  documento matemático), jamás la solvencia.

## Áreas que merecen atención especial

1. Aritmética de `_resolve` y `_settleClaim` con valores extremos (seeds
   mínimas 1e6, pools de 9 dígitos, outcomes 64).
2. Interacción `transferPosition` ↔ `claim`/`refund`/`wrap` (posiciones
   parciales, solo-stake, solo-shares, transferencias post-resolución).
3. El try/catch de `GolazoUMAAdapter.assertionResolvedCallback` (no debe
   poder bloquearse la liquidación de UMA) y de `betWithPermit` (griefing).
4. Decodificación de metadata en `GolazoCREAdapter` (longitudes 62/64).
5. Doble contabilidad de `referralReserve` en `sweepUnclaimed`.

## Cómo reproducir la verificación

```bash
git clone --recurse-submodules <repo> && cd golazo
forge test                       # 81 tests: unitarios + fuzz + invariantes
FOUNDRY_PROFILE=fork forge test  # integración vs USDC real (Arbitrum One)
forge coverage                   # cobertura
```

Documentos de contexto para el auditor: `docs/MECANISMO-SBDPM.md`
(demostraciones de las 8 propiedades del mecanismo),
`docs/DECISIONES-DISENO.md` (amenazas evaluadas y descartadas con
justificación), `docs/ORACULO.md` (modelo de confianza del oráculo).

## Checklist de selección de auditor

- Experiencia específica en prediction markets / betting (Polymarket, Azuro,
  Overtime han sido auditados por Chainsecurity, OpenZeppelin, Peckshield).
- Pedir revisión de la matemática del mecanismo, no solo del Solidity.
- Presupuestar re-auditoría del diff tras los fixes.
- Complementar con bug bounty (Immunefi) antes de subir los caps de volumen.
