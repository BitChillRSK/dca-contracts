# Zealynx fork tests

Fork tests of the launch configuration (`DeployFinal` mainnet config) against live Money on Chain, LayerBank and
Uniswap, written during the Zealynx audit. Expected values come from independent ledgers and from each venue's own
records, not from the handlers' formulas.

Not part of `make check`, `make fork-*`, or CI (`test/mainnet-debug/**`). Needs `RSK_MAINNET_RPC_URL` in `.env`.

## Run

```bash
make probe-zealynx
```

Each file rolls the fork to its own block (`FORK_BLOCK`), so the results do not depend on the tip. The keeper gas-margin
test measures whole transactions, so the target runs it separately with `--isolate --disable-block-gas-limit`.

## What they check

| File | Block | Claim |
|---|---|---|
| `ZealynxLaunchBundle.t.sol` | 9,487,320 | One `batchBuyRbtcAcrossHandlers` call over the six launch handlers books exactly what the same six batches book when sent alone. Also checked: reverse order, a late failing batch restoring everything, and claims paying the credits exactly. Each case is compared with an independent ghost and with the venues' own records (Swap, Withdraw and DOC burn events, aToken supply, reserve cash) |
| `ZealynxDegradedVenues.t.sol` | 9,487,320 | Every user and keeper path on every launch handler, with the oracle, MoC, LayerBank or a Uniswap pool in a degraded state. A success must pay what is owed and keep the books; a worse fill is accepted only inside the documented bounds (PASHOV-L21, PASHOV-L03) |
| `ZealynxKeeperRunBreakers.t.sol` | 9,487,320 | An outsider who owns no row in the batch cannot break, reprice or out-gas the keeper's weekly run on the two DOC handlers, before the keeper reads the rows or between its simulation and inclusion. Also: MoC free-DOC capacity cannot be drained by an outsider, and a supply-cap fill blocks deposits but not purchases |
| `ZealynxLayerBankDrainContainment.t.sol` | 9,485,700 | An unprivileged borrower takes all of the live USDT0 reserve's cash. Cash paths stop only until cash returns; `withdrawLendingShares` needs no cash and delivers the booked shares minus at most one; nobody is worse off once cash returns (`AUDIT_GUIDE.md` containment) |
| `ZealynxMocOutsiderState.t.sol` | 9,485,760 | An outsider fires every live MoC and MoCExchange selector and its state is kept. The next purchase on both DOC handlers and every user exit match a replay on an untouched fork. Two controls show that the comparison detects a real change |
| `ZealynxLayerBankLiveBooks.t.sol` | 9,484,547 | The real LayerBank handler logic against the live Pool for DOC, USDRIF and 6-decimal USDT0, over seeded sequences of users, amounts and time gaps. Booked shares never exceed the handler's aToken scaled balance, and no user loses more than rounding |
| `ZealynxLayerBankLiveRounding.t.sol` | 9,484,547 | The half-up burn and transfer checks of `LayerBankLivePoolProbe` (DOC), repeated on the USDRIF and USDT0 markets |

## Caveats

- The files write `INITIAL_SWAPPER` and `LENDING_PROTOCOL` with `vm.setEnv`, as `DeployFinal` requires. Run them
  through the target, not in the same command as the lane suites (`HarnessLaneTest` R24).
- The pinned blocks are recent. If the RPC no longer serves their state, use an archive node.
- Everything runs on a local fork; nothing is sent to the network.
