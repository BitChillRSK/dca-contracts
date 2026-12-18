# Six-decimal USDT0 harness

A stateful Echidna/Medusa harness for the 6-decimal USDT0 Dex routes. The Fizz suite uses 18-decimal tokens only, so
the oracle-floor scale `10^(18 − decimals)` is always 1 there.

It deploys the real `DcaManager`, `OperationsAdmin`, `IdleHandlerDex` (route 0) and `LayerBankHandlerDex` (route 1)
on `MockStablecoinWithDecimals(6)`, with the launch USDT0 settings: minimum purchase 25e6, fee 20–100 bps with lower
bound 250e6, floor 97%. `ZealynxRouter6` is a decimal-aware router; the repository's router mock assumes 18 decimals.

Expected values are derived independently of the contracts: the literal 10^12 scale, the router's price, observed
balances, the LayerBank index, the `AUDIT_GUIDE.md` ceil-share rule per row, and the fee curve of
`docs/PURCHASE_FEES.md`.

## Files

- `ZealynxSixBase.sol`: deployment, actors and ghost state
- `ZealynxSixHandlers.sol`: actions and the properties checked after each call
- `ZealynxSixTester.sol`: Echidna/Medusa entry point
- `ZealynxRouter6.sol`: decimal-aware swap router
- `ZealynxSixControl.t.sol`: deterministic Foundry tests of each batch shape, including the cases where the floor and
  the keeper's quote bind

## Run

From the project root (`zealynxsix` only narrows the compiled test tree to this directory):

```bash
FOUNDRY_PROFILE=zealynxsix medusa fuzz --config zealynx-medusa-six.json
FOUNDRY_PROFILE=zealynxsix echidna . --contract ZealynxSixTester --config zealynx-echidna-six.yaml
```

## Properties

| ID | Statement |
|---|---|
| SIX-VENUE | Measured rBTC out equals the sum of the router's output per batch (± 1 wei per batch) |
| SIX-FLOOR | Output ≥ input · 10^12 · 97% / oracle price (− 1 wei per batch) |
| SIX-LIVE | A batch of due, funded, unclamped rows succeeds when the venue beats the floor by 0.1% |
| SIX-MINOUT | A successful batch delivers at least the keeper's `minRbtcOut`, scaled by what was retrieved |
| SIX-CASH | Idle spends exactly the sum of the amounts; LayerBank retrieves the sum plus less than one share per row |
| SIX-DEBIT | Each bought row is debited exactly its purchase amount |
| SIX-SHARES | Each LayerBank buyer's share drop equals Σ ceil(amount · RAY / index) over its rows |
| SIX-CREDIT | Each account's credit ≈ q · net / g (3 wei per row plus 3; the collector, 2 wei per batch) |
| SIX-G1..G5 | Books ≤ receipt shares ≤ books + share exits; no USDT0 left on LayerBank; idle cash equals principal; per-user LayerBank value ≥ principal − rounding; rBTC claims ≤ holdings |
| SIX-U1..U8 | Exact create, deposit, withdraw, delete, interest, claim, share exit and top-up |
