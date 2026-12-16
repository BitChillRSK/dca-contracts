# R134 - Gas per purchased row, for each handler the release ships

**Status:** measurement only. No `src/` change. Test-only probe, one Makefile target and this record.

**Purpose.** The keeper has to split a weekly batch so that each transaction fits a gas budget. The plan
is 60% of Rootstock's 10,000,000 block gas limit, 6,000,000, and the public node also caps
`eth_estimateGas` at 6,800,000. [R64](./R64-batch-calldata-and-schedule-keying.md) priced the
`DcaManager` side of a row against a stub handler and put its ceiling near 725 rows, but it said in so
many words that the handler leg, 83% of the last live batch, was never measured per row. This record
measures it, for every handler the release deploys.

## Method

`make probe-handler-row-gas` runs [`HandlerRowGasProbe`](../../test/mainnet-debug/handler-row-gas/HandlerRowGasProbe.t.sol)
on a fork of Rootstock mainnet at block 9,500,000 (2026-12-16 01:05 UTC; block gas limit 10,000,000).
Like the other `test/mainnet-debug/` probes it needs `RSK_MAINNET_RPC_URL`, skips cleanly on any other
chain, and is outside `make check`, `make fork-*` and CI.

- **Handlers.** The stack is built by `DeployFinal.deployStack` with the mainnet map `DeployFinal`
  itself carries (a harness only exposes `_mainnetConfig()` and forces the live environment, as
  `FinalDeploymentTest` does), so the constructor arguments, fee settings, Uniswap paths, venue addresses and
  the 97% oracle floor are the release's. Six handlers ship: DOC, USDRIF and USDT0, each as an idle handler
  (route 0) and a LayerBank handler (route 1). DOC buys through Money on Chain; USDRIF and USDT0 buy
  through Uniswap V3. All six were measured; none was skipped.
- **Rows.** `N` schedules from `N` distinct users, one schedule each, at the token's minimum purchase
  amount (25 DOC or USDRIF, 25 USDT0), funded with `deal`, period seven days.
  `N` = 1, 10, 50, 100, 200 and 300. The batch is `batchBuyRbtc` for one handler, sent as the swapper with a
  positive `minRbtcOut` of 1 wei and `quotedStablecoinIn` equal to the batch's input, so the handler runs its
  scaling and check and the venue's own 97% oracle floor is what bounds the fill.
- **Two kinds of purchase.** `first` is a schedule's first purchase, which writes into a slot that was empty and is what the whole book does in its first week. `steady` is every later one, which
  is what a weekly batch is made of. A first purchase costs 81% more per row on an idle handler and 59% more on a LayerBank one, so both are reported.
- **Cold access.** A Foundry test is one transaction, so a slot an earlier step touched is already warm when
  the batch reads it. The probe therefore builds the rows (and, for `steady`, buys once and waits a
  period) in `setUp`, which is a separate transaction from the test, and measures the batch in the test.
  There is one contract per handler, size and kind so each measurement starts from the cold access list a
  swapper's transaction does. (`--isolate` would do the same, but it breaks the deploy script's
  `console.log`.) A run with the warm state, which an earlier version of the probe did by mistake, read
  **58% lower** at ten rows (283,000 against 672,000 execution gas, DOC idle, steady), so this is not a detail.
- **What is recorded.** The gas the call burned (`gasleft()` around a raw `call`, as R64 does) plus
  the transaction's intrinsic cost on Rootstock's schedule (21,000, 4 per zero and 16 per non-zero calldata
  byte, 12 per 32-byte word; see R64). The total is what a transaction's gas limit and `eth_estimateGas`
  must cover, and it is the figure sized against the budgets below. Each row's id is a `uint64`, so the
  calldata adds only about 140 gas a row.
- **Rootstock estimate.** Foundry prices execution on Ethereum's schedule, not Rootstock's (see
  Caveats). For every batch the probe also records the state diff and reprices the storage and account
  accesses on Rootstock's rules from [`ROOTSTOCK-GAS-SCHEDULE.md`](./ROOTSTOCK-GAS-SCHEDULE.md), and
  leaves compute, memory and logs as they were. Treat it as an estimate with its own error, not as a
  measurement.
- **Combined call.** One `batchBuyRbtcAcrossHandlers` run over the two DOC handlers, `n` rows on each, with
  `n` = 1, 10 and 50.
- **Reproduce.** `make probe-handler-row-gas` (about 15 minutes the first time, while the fork's state is
  fetched; faster once cached). `PROBE_CONTRACT='RowGas_DOC_idle_.*'` narrows it to one handler. Lines
  starting `ROWGAS` are the figures, `ROWGASRSK` the repriced ones, `ROWGASOPS` the operation counts.

One deviation to know about. The Uniswap handlers' `steady` batches at 200 and 300 rows revert on the
router's `Too little received`. `setUp`'s first purchase has already moved the pool, and a second swap of
200 x 25 tokens (5,000) into that moved pool, with no arbitrage in between, falls under the handler's 97%
oracle floor. The first purchases of the same sizes, up to 300 rows (7,500 tokens), passed it from the
pools as they were. That is a capacity finding, not a gas one, and it is recorded below. To read the gas
of those four batches the probe doubles the oracle's reported BTC price for them, which halves the floor;
the swap and everything after it are unchanged, and only the oracle's
own read is replaced by a mock. A fit of the unmocked points alone (1 to 100 rows) predicts the mocked 200-row
batches to within 0.3%, so the substitution does not move the result.

## Results

All figures are total transaction gas (execution plus intrinsic), Foundry's schedule, with the
Rootstock estimate in brackets.

### Steady-state purchase, `batchBuyRbtc`

| Handler | 1 | 10 | 50 | 100 | 200 | 300 |
|---|---:|---:|---:|---:|---:|---:|
| DOC idle (MoC) | 506,992 (411,692) | 695,833 (590,633) | 1,535,257 (1,386,057) | 2,584,836 (2,380,636) | 4,685,001 (4,370,801) | 6,787,021 (6,362,821) |
| DOC LayerBank (MoC) | 684,997 (562,397) | 943,751 (813,051) | 2,093,897 (1,927,197) | 3,531,878 (3,320,178) | 6,408,848 (6,107,148) | 9,287,673 (8,895,973) |
| USDRIF idle (Uniswap) | 331,755 (294,155) | 520,712 (473,212) | 1,360,504 (1,269,004) | 2,409,647 (2,263,147) | 4,520,688 (4,285,488) | 6,586,510 (6,244,010) |
| USDRIF LayerBank (Uniswap) | 510,169 (447,369) | 768,827 (697,927) | 1,918,425 (1,811,525) | 3,354,816 (3,202,916) | 6,240,367 (6,019,767) | 9,080,688 (8,772,788) |
| USDT0 idle (Uniswap) | 237,492 (194,392) | 426,449 (373,449) | 1,266,265 (1,169,265) | 2,316,285 (2,164,285) | 4,419,710 (4,178,710) | 6,485,593 (6,137,293) |
| USDT0 LayerBank (Uniswap) | 418,591 (348,691) | 677,253 (599,253) | 1,826,876 (1,712,876) | 3,264,148 (3,105,148) | 6,142,073 (5,914,073) | 8,982,466 (8,667,166) |

### First purchase of each schedule

| Handler | 1 | 10 | 50 | 100 | 200 | 300 |
|---|---:|---:|---:|---:|---:|---:|
| DOC idle (MoC) | 541,078 (441,578) | 882,883 (754,583) | 2,402,147 (2,145,847) | 4,301,526 (3,885,226) | 8,101,291 (7,364,991) | 11,902,911 (10,846,611) |
| DOC LayerBank (MoC) | 719,083 (592,283) | 1,130,806 (977,006) | 2,960,787 (2,686,987) | 5,248,573 (4,824,773) | 9,825,143 (9,101,343) | 14,403,568 (13,379,768) |
| USDRIF idle (Uniswap) | 382,927 (339,027) | 724,852 (652,152) | 2,244,490 (2,043,790) | 4,144,381 (3,783,681) | 7,944,221 (7,263,521) | 11,785,438 (10,782,038) |
| USDRIF LayerBank (Uniswap) | 561,336 (492,236) | 972,972 (876,872) | 2,802,406 (2,586,306) | 5,089,555 (4,723,455) | 9,663,900 (8,997,800) | 14,279,616 (13,310,816) |
| USDT0 idle (Uniswap) | 288,664 (239,264) | 630,589 (552,389) | 2,150,225 (1,944,025) | 4,050,129 (3,683,929) | 7,850,855 (7,164,655) | 11,691,173 (10,682,273) |
| USDT0 LayerBank (Uniswap) | 469,768 (393,568) | 881,393 (778,193) | 2,710,831 (2,487,631) | 4,997,992 (4,624,792) | 9,573,218 (8,900,018) | 14,188,046 (13,212,146) |

Every handler was run to 300 rows, including `first` batches that pass the 10,000,000 block limit from about 200 to
250 rows. A fork has no such limit, and no batch that size would be sent; the points are there so the slope is
anchored at both ends.

### Fixed and per-row cost, and the rows that fit

A least-squares line through the six points, `gas = fixed + rows x perRow`, per handler and kind. "Rows at"
is `floor((budget - fixed) / perRow)`. The 10,000,000 column is where one handler group alone
fills a block.

| Handler | Kind | Schedule | Fixed | Per row | Rows at 6.0M | Rows at 6.8M | Rows at 10M |
|---|---|---|---:|---:|---:|---:|---:|
| DOC idle | steady | Foundry | 485,375 | 21,003 | 262 | 300 | 453 |
| | | Rootstock est. | 391,175 | 19,903 | 281 | 322 | 482 |
| | first | Foundry | 502,465 | 37,999 | 144 | 165 | 249 |
| | | Rootstock est. | 406,165 | 34,799 | 160 | 183 | 275 |
| DOC LayerBank | steady | Foundry | 655,613 | 28,771 | 185 | 213 | 324 |
| | | Rootstock est. | 533,913 | 27,871 | 196 | 224 | 339 |
| | first | Foundry | 672,705 | 45,767 | 116 | 133 | 203 |
| | | Rootstock est. | 548,905 | 42,767 | 127 | 146 | 220 |
| USDRIF idle | steady | Foundry | 313,945 | 20,947 | 271 | 309 | 462 |
| | | Rootstock est. | 274,781 | 19,940 | 287 | 327 | 487 |
| | first | Foundry | 339,282 | 38,110 | 148 | 169 | 253 |
| | | Rootstock est. | 298,941 | 34,903 | 163 | 186 | 277 |
| USDRIF LayerBank | steady | Foundry | 484,612 | 28,692 | 192 | 220 | 331 |
| | | Rootstock est. | 420,049 | 27,885 | 200 | 228 | 343 |
| | first | Foundry | 509,948 | 45,855 | 119 | 137 | 206 |
| | | Rootstock est. | 444,208 | 42,848 | 129 | 148 | 223 |
| USDT0 idle | steady | Foundry | 220,571 | 20,920 | 276 | 314 | 467 |
| | | Rootstock est. | 175,940 | 19,912 | 292 | 332 | 493 |
| | first | Foundry | 245,043 | 38,111 | 151 | 171 | 255 |
| | | Rootstock est. | 199,202 | 34,904 | 166 | 189 | 280 |
| USDT0 LayerBank | steady | Foundry | 393,927 | 28,665 | 195 | 223 | 335 |
| | | Rootstock est. | 322,295 | 27,857 | 203 | 232 | 347 |
| | first | Foundry | 418,398 | 45,856 | 121 | 139 | 208 |
| | | Rootstock est. | 345,557 | 42,849 | 131 | 150 | 225 |

**Linearity.** The cost is linear in the rows to within about 900 gas over 1 to 300 for both MoC
handlers. For the Uniswap handlers the slope rises about 1% at 300 rows on a `first` batch (38.0k to 38.4k
per row for idle), because a swap of 7,500 tokens crosses pool ticks the smaller ones do not; the largest
residual of the line is about 17,000, 0.2% of a 6,000,000 batch. The limit that bites first on those handlers is
the pool, not gas, see below.

**What a row is made of.** Idle steady is about 21,000 a row. A LayerBank handler adds about 7,700 on top
(share accounting and the lending redeem's bookkeeping, per row). A first purchase adds about 17,000 to an
idle row and to a LayerBank one. The probe's operation counts show the same number of storage writes per
row in both kinds, so the difference is the price of one of them: a 20,000 write into an empty slot
where a later purchase rewrites a nonzero one (2,900 on Foundry, 5,000 on Rootstock; the estimate's gap
is correspondingly 15,000). The per-row cost is the same whichever token a handler buys, 21,000 for an idle
row in DOC, USDRIF and USDT0 alike, because the per-row work is the manager's and the handler's accounting
and the venue is a fixed cost per batch.

**Fixed cost.** What differs between tokens is the batch's fixed part, which is the venue: about 485,000
for DOC through Money on Chain, 314,000 for USDRIF (a two-pool swap) and 221,000 for USDT0 (one pool),
each plus 170,000 to 173,000 more on a LayerBank handler (the lending redeem's fixed part; the deposit
ran in `setUp`, outside this measurement).

### Two handlers in one transaction

`batchBuyRbtcAcrossHandlers` over the two DOC handlers, steady state, `n` rows on each (execution gas,
without intrinsic):

| n per handler | Combined, Foundry | Two separate calls, Foundry | Combined, Rootstock est. | Two separate calls, Rootstock est. |
|---:|---:|---:|---:|---:|
| 1 | 891,621 | 1,146,841 | 910,621 | 928,941 |
| 10 | 1,336,403 | 1,591,700 | 1,337,403 | 1,355,800 |
| 50 | 3,313,509 | 3,569,110 | 3,234,509 | 3,253,210 |

The per-row cost of a combined call is the sum of its two handlers' per-row costs. The only thing a
combined call changes is the fixed part: it saves about 255,000 on Foundry's schedule, which is the
shared cold reads (manager, DOC token, Money on Chain) paid once instead of twice, and only about 19,000
once those reads are priced at Rootstock's flat 200 and 700. So on Rootstock a combined call's fixed cost
is, to a good approximation, the sum of its groups' fixed costs. Size it as one transaction whose budget is
`sum(fixed_g) + sum(rows_g x perRow_g)`.

## What this means for the keeper

- **Formula.** For one transaction, `gas = sum over handler groups of (fixed_g + steadyRows_g x steady_g +
  firstRows_g x first_g)`. Use the Foundry column to be safe and the Rootstock one as the expected value. For a combined call,
  sum the per-handler fits; do not use a measured combined Foundry figure as an upper bound (see below).
- **Rows per transaction at 6,000,000** (Foundry / Rootstock estimate): steady, 185 to 276 (196 to 292)
  according to handler, the lowest being DOC on LayerBank; first purchases, 116 to 151 (127 to 166).
  At 6,800,000: 213 to 314 steady, 133 to 171 first. A handler group alone fills a 10,000,000
  block at 324 to 467 steady rows and 203 to 255 first rows (Foundry). A weekly batch is therefore a few hundred rows
  at most before it needs splitting, and the first week's book, where every row is a first purchase, splits at
  about 116 rows for DOC on LayerBank.
- **Both budgets are under the block limit.** The 6,800,000 cap on `eth_estimateGas` is the hard ceiling
  for a transaction the keeper can estimate on the public node; sizing to 6,000,000 leaves 800,000 under it.
- **Uniswap volume per pool between arbitrages is a separate limit.** At this block a single transaction
  at the gas budget passed the handler's 97% oracle floor: first purchases of 300 rows (7,500 tokens) did,
  and gas stops a transaction first (271 to 276 idle rows at 6,000,000, 6,800 to 6,900 tokens). What failed
  was a second swap of 5,000 tokens into a pool the first swap of 5,000 had already moved, with no
  arbitrage in between; 2,500 on top of 2,500 passed. So somewhere between 5,000 and 10,000 tokens per
  pool, between arbitrages, crossed under the floor. That is a limit on volume, not on rows per
  transaction: splitting a batch into consecutive transactions does not raise it, and the idle and
  LayerBank handlers of one token swap through the same pool, so their volumes add. The keeper's quote
  and floor check must cover the cumulative volume sent to a pool, not each transaction alone.

## Caveats and how far to trust the numbers

- **Foundry is not Rootstock.** Foundry's `revm` charges Cancun gas: EIP-2929 cold and warm access,
  EIP-3529 refunds, net SSTORE metering. Rootstock (`rskj`) charges a flat 200 per `SLOAD`, a flat 700
  per `CALL`, Petersburg `SSTORE` (20,000 into an empty slot, 5,000 otherwise, every time), refunds
  capped at `gasUsed / 2`. The full table is in [`ROOTSTOCK-GAS-SCHEDULE.md`](./ROOTSTOCK-GAS-SCHEDULE.md).
  The Foundry columns therefore measure the contracts, not Rootstock's bill.
- **Direction.** A batch reads many slots for the first time, which Cancun charges 2,100 each and
  Rootstock 200, so the Foundry column reads high: 10% to 23% above the Rootstock estimate at one to ten rows,
  where fixed costs dominate, and 4% to 10% above at 300 rows. The one known live comparison points the same
  way: R64's five-row tick on Rootstock cost 815,384 gas where a Foundry replay of the same state gave
  923,984, so Foundry was 13.3% above the live figure. Foundry would read
  **low** for a slot written several times in one transaction, which Rootstock charges in full each
  time; a purchase does not do that on any row, so the cases the Foundry column undercharges are few. The
  combined call is one such case: its measured Foundry figure is **not** an upper bound, because the
  second leg's repeat reads and calls cost 100 on Cancun and 200 to 700 on Rootstock. The Rootstock
  estimate is above it at 1 and 10 rows per handler. The sum of the per-handler Foundry fits stays safe.
- **The Rootstock estimate** reprices the calls, account accesses and storage reads and writes Foundry
  recorded (for DOC idle at one row, 106 calls and 234 storage reads) on Rootstock's rules, from Foundry's
  state diff, and leaves the rest as measured. Its limits: Foundry's diff
  folds consecutive writes to one slot into one entry and lists accesses frame by frame, not in global
  order; `BALANCE`, `EXTCODESIZE` and the like are priced from the diff's entries where it records them; refunds are not netted
  on either schedule (a batch clears one to three slots, so up to 45,000 of refund on Rootstock, which would make
  a real transaction that much cheaper than both columns). It is an estimate, not a Rootstock
  measurement, and its error is unknown; its gap to the Foundry column (the 10% to 23% above) agrees with the
  one live comparison.
- **Live comparison.** Nothing in this repository records a live batch of the six release handlers: they
  are not deployed. The records that do exist are of the previous deployment, and are the nearest check.
  The live five-row tick of R64 (Sovryn-backed DOC, 815,384 gas) and the 98 batches of R79 (median
  1,051,292 and mean 1,153,103 gas, about ten rows each) are the same order as DOC on LayerBank here: from the
  fits, five rows cost 673,000 (Rootstock estimate) to 799,000 (Foundry) steady and 763,000 to 902,000 on a
  first purchase; ten rows cost 813,000 to 943,000 steady and 977,000 to 1,130,000 first. They do not validate the per-row slope, which no live batch isolates. The previous
  contracts also differ (bytes32 ids, pre-R64 keying), and Sovryn's handler leg was heavier, so the
  agreement is of order only. **The first batches of the release are the real test.** The keeper
  should record gas per row from them and compare with the Rootstock estimate before it relies on
  the larger batch sizes.
- **Fork state.** The venue's cost depends on pool and oracle state at the block (ticks crossed, oracle
  freshness). Block 9,500,000 is pinned in the Makefile. DOC's Money on Chain redeem is stable in gas; a
  Uniswap swap grows with the ticks it crosses (the 1% rise above).
- **Minimum purchase only.** Every row is the token's minimum purchase, 25. Larger purchases, paused rows
  and rows with less than a purchase left are not measured.
- **One schedule per user.** The common shape, and the one this measures. A buyer with several
  schedules in the same batch rewrites the same rBTC credit slot on every row
  ([R79](./R79-coalesce-repeated-buyer-writes.md) found 11.6% of live rows share a buyer with another
  row). In the steady state that slot is already nonzero, so Rootstock charges 5,000 for every write,
  the same price as the one write already in this table. Foundry charges about 2,900 for the first
  write in the transaction and about 100 for each later one, so a Foundry reading of a repeat-buyer
  batch would sit below this table. The Foundry column stays the high figure for that shape too.
- **Build profile.** The probe runs under the default (non-IR) profile. The shipped bytecode is built with
  `via_ir` ([R60](./R60-src-only-via-ir.md)), which R64 found cheaper on the manager side; the probe was
  not rerun under `FOUNDRY_PROFILE=deploy`, so the Foundry figures are slightly high on that account too.
