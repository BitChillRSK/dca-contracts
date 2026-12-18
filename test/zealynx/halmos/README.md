# Halmos checks of the money math

Symbolic checks, with [Halmos](https://github.com/a16z/halmos) 0.3.3, of the arithmetic that moves user value:
lending share conversion and batch retrieval (P1), per-row rBTC crediting (P2), the fee curve (P3), and the decimal
scaling of the Dex oracle floor and the caller minimum (P4). The harnesses inherit the production contracts and only
expose internal functions, so Halmos runs on the production bytecode.

## Files

| File | Covers |
|---|---|
| `HalmosLendingMath.t.sol` | P1a–P1e: `_stablecoinToShares` / `_sharesToStablecoin` round trips and bounds |
| `HalmosLendingBatch.t.sol` | P1g–P1k: `_batchRetrieveStablecoin` with distinct and repeated buyers, single withdrawals, share exits |
| `HalmosCredit.t.sol` | P2a–P2e: crediting of up to three rows plus the fee row, flat and variable fee |
| `HalmosFees.t.sol` | P3a–P3e: `_calculateFeeAndNetWeights` tier selection, closed form, bounds, monotonicity, per-row fees |
| `HalmosScaling.t.sol` | P4a–P4c: `_getAmountOutLowerBound` on 6- and 18-decimal leaves, and `minRbtcOut` scaling |
| `HalmosFuzzCompanion.t.sol` | 32 Foundry fuzz tests that sample every property above on the same harnesses; they run in the CI lanes |
| `HalmosHarnesses.sol`, `HalmosMocks.sol` | Exposing harnesses and the venue mocks |
| `lemmas/` | z3 proofs of the integer lemmas that the composed properties use |

## What Halmos proves directly, and what rests on a lemma

Halmos proves these checks directly at `--loop 4` (three rows unrolled):
`check_P1g_spec`, `check_P1h_spec`, `check_P1i_spec`, `check_P2a_exact1..3`, `check_P2b_exactRepeated3`,
`check_P2e_variableExact3`, `check_P3b_cfg`, `check_P3b_any`, `check_P3c_cfg`, `check_P3c_any`, `check_P3e_any`,
`check_P4a_decimalInvariance` and `check_P4a3_scaleSpec`.

The other `check_` functions state nonlinear inequalities over symbolic products and quotients, which Halmos 0.3.3 does
not finish with its default solver. Each of those properties rests on a z3 lemma in `lemmas/` that proves the
documented formula has the property over unbounded integers. The link from the bytecode to that formula is a direct
check above for P2c, P2d, P3a, P3d, P4a2 and P4b. For P1a–P1e, P1j, P1k and P4c it is the one-line source expression
(`Math.ceilDiv`, a checked product, `Math.mulDiv(..., Ceil)`). `HalmosFuzzCompanion` samples every property on the
bytecode.

Every property fails on at least one planted bug in the code it covers (for example, rounding `toShares` down, or
computing the fee on the batch sum).

## Setup

- Halmos 0.3.3: `pipx install halmos==0.3.3`. It runs `forge build` itself, so `forge` must be on `PATH`.
- The lemma scripts need the z3 Python bindings: `pip install z3-solver` (written against 4.12.6; 5.5.0 gives the same verdicts and also closes L9 and L10 in one step).
- If another build shares `out/`, give Halmos its own with `FOUNDRY_OUT=out-halmos FOUNDRY_CACHE_PATH=cache-halmos`
  and `--forge-build-out out-halmos`.

## Run

From the project root. `FOUNDRY_TEST` narrows the build to this directory.

```bash
export FOUNDRY_TEST=test/zealynx/halmos FOUNDRY_SCRIPT=test/zealynx/halmos
halmos --contract HalmosLendingBatchTest --loop 4 --solver-timeout-assertion 600s --match-test '^check_P1[ghi]_spec\('
halmos --contract HalmosCreditTest --loop 4 --solver-timeout-assertion 600s \
  --match-test '^check_P2(a_exact[123]|b_exactRepeated3|e_variableExact3)\('
halmos --contract HalmosFeesTest --loop 4 --solver-timeout-assertion 900s \
  --match-test '^check_P3([bc]_(cfg|any)|e_any)\('
halmos --contract HalmosScalingTest --loop 4 --solver-timeout-assertion 900s \
  --match-test '^check_P4a(3_scaleSpec|_decimalInvariance)\('

# Lemmas (needs the z3-solver Python package)
python3 test/zealynx/halmos/lemmas/lemmas_z3.py
python3 test/zealynx/halmos/lemmas/lemmas_z3_fee.py
python3 test/zealynx/halmos/lemmas/lemmas_z3_oracle.py
```

`lemmas_z3.py` reports L9 and L10 as `unknown` when z3 tries them in one step; `lemmas_z3_fee.py` proves both in
smaller steps. Likewise, `lemmas_z3_oracle.py` proves L12b in steps after its one-step attempt.

Most direct checks finish in seconds; `check_P2a_exact3` and `check_P2b_exactRepeated3` take about a minute, and
`check_P2e_variableExact3` 15 to 30 minutes, depending on the machine. The lemma scripts take about 8, 2 and 1 minutes.

## Reading the output

- Halmos prints `[PASS]` per check, or `[FAIL]` with a counterexample: concrete inputs that break the assertion.
  `[TIMEOUT]`, `[ERROR]`, or a warning that paths were not fully explored mean no result, not a pass.
- The lemma scripts print, per lemma, `PROVED (negation unsat)`, `REFUTED (model below)` followed by the values that
  break it, or `UNKNOWN` when z3 gives up.

## When to rerun

After changing any of: the share conversion and `_batchRetrieveStablecoin` in `LendingHandler`, `_creditPurchases` or
`_creditFee` in `PurchaseRbtc`, `_calculateFeeAndNetWeights` in `PurchaseFees`, `_getAmountOutLowerBound` in
`PurchaseUniswap`, or the `minRbtcOut` scaling in `PurchaseRbtc`. If a documented formula itself changes, update the
matching `check_` spec and lemma with it; the companion fuzz tests in CI will usually fail first.

## Limits

- Bounds: share indices below 2^100 and share amounts below 2^120. Real LayerBank indices are far below that.
- Crediting is proven for up to three rows plus the fee row. The per-row structure extends to more rows by induction,
  which is not machine-checked.
- LayerBank, MoC, the swap router and the oracle are test doubles; the pool double burns with Aave's half-up
  `rayDiv`. The swap itself is not modelled, only the floor and the caller minimum. The oracle is taken as valid (a
  zero price panics, PASHOV-L23).
- A Halmos pass means no assertion-violating path within these bounds. Halmos does not count reverting paths as
  failures, so no-revert checks wrap the call in `try`/`catch` with `assert(false)` in the catch.
