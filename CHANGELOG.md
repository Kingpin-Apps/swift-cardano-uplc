## 0.10.1 (2027-01-01)

### Fix

- **deps**: require swift-cardano-core 0.13.1
- **deps**: drop the unused swift-log dependency
- build for Wasm again

## 0.10.0 (2026-12-28)

### Feat

- bound the work of evaluating a stranger's transaction

## 0.9.0 (2026-12-27)

### BREAKING CHANGE

- children of terms, contexts and values are wrapped in
Nested and NestedArray and read through .value. List constants are a
ConstantList, and BLS points have their own types.

### Fix

- show guardrails scripts every cost model of a parameter update
- resolve the findings of the 0.8.4 security audit

## 0.8.4 (2026-11-18)

### Fix

- build against swift-secp256k1 0.25

## 0.8.3 (2026-11-07)

### Fix

- reject validity bounds whose POSIX time does not fit

## 0.8.2 (2026-11-06)

## 0.8.1 (2026-10-30)

### Fix

- **builtins**: fail writeBits on an out-of-range index instead of trapping
- build against swift-cardano-core 0.10
- **data**: treat indefinite Plutus maps as maps

## 0.8.0 (2026-10-05)

### Feat

- **machine**: steppable CEK session with checkpoints and breakpoints

## 0.7.1 (2026-09-26)

### Fix

- **parser**: parse terms and data literals without recursion
- **debruijn**: convert terms without recursion
- **flat**: encode and decode terms without recursion
- **pretty**: print terms without recursion

### Perf

- **parser**: consume tokens by index

## 0.7.0 (2026-09-26)

### Feat

- **phase-two**: expose script preparation and consumed budget
- **machine**: keep traces and budget on failure, add step observer

## 0.6.2 (2026-09-24)

## 0.6.1 (2026-09-24)

### Fix

- build PlutusV1 and V2 contexts and validity intervals as the ledger does
- price PlutusV1 and V2 builtins by the Chang semantics variant

## 0.6.0 (2026-09-23)

### Feat

- evaluate certificate, vote and proposal redeemers

### Refactor

- let equalsData use the value equality core now provides

## 0.5.0 (2026-09-23)

### Feat

- evaluate reward withdrawal redeemers and emit canonical script context data

### Fix

- compare Plutus Data by value in equalsData, ignoring how it is represented

## 0.4.0 (2026-09-23)

### Feat

- build the chain's real cost model from protocol parameters and charge builtins
- build the PlutusV3 script context and populate reference inputs, withdrawals and redeemers

### Fix

- cost each script with its own Plutus version and surface setup failures
- always write and consume the flat preAligned filler, even when byte-aligned

## 0.3.4 (2026-09-22)

### Fix

- allow BigInt 6.x and refresh dependency pins

## 0.3.3 (2026-07-08)

### Fix

- **resources**: remove stray Sources/.../Resources/cz.json (unhandled-file warning)

## 0.3.2 (2026-06-10)

### Fix

- lowercase conformance resource path for Linux

## 0.3.1 (2026-06-10)

### Fix

- update dependencies and add tests

## 0.3.0 (2026-05-28)

### Feat

- rename SwiftNcal import to SwiftNaCl

## 0.2.0 (2026-05-26)

## 0.1.7 (2026-05-15)

### Fix

- use from instead of exact

## 0.1.6 (2026-05-15)

### Fix

- improve swift version compatibility

## 0.1.5 (2026-05-12)

### Fix

- improve cross platform compatibility

## 0.1.4 (2026-05-01)

## 0.1.3 (2026-04-28)

### Fix

- pass protocol params/costmodels to PhaseTwoResult to remove dependency on swift-cardano-chain

## 0.1.2 (2026-04-07)

### Fix

- improve ScriptContext

## 0.1.1 (2026-04-07)

### Fix

- handle missing input and add test

## 0.1.0 (2026-04-01)
