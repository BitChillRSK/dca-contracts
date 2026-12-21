# Security review guide

This guide states what ships, who is trusted with what, which properties the code is meant to hold,
and which risks are accepted. It is a navigation aid, not a security claim. Review the exact commit
or tag supplied for the engagement: deployed contracts are immutable, and `main` and the open pull
requests keep moving.

## Production scope

`script/DeployFinal.s.sol`, run under `FOUNDRY_PROFILE=deploy`, is the only production deployment
path. It creates one `OperationsAdmin`, one `DcaManager`, and six handlers:

| Stablecoin | Route 0 (idle) | Route 1 (LayerBank) | Purchase venue |
|---|---|---|---|
| DOC | `IdleDocHandlerMoc` | `LayerBankDocHandlerMoc` | Money on Chain |
| USDRIF | `IdleHandlerDex` | `LayerBankHandlerDex` | Uniswap V3 |
| USDT0 | `IdleHandlerDex` | `LayerBankHandlerDex` | Uniswap V3 |

In scope: the 17 implementation files under `src/`, the same scope as the Kann Audits and Zealynx Security
reviews, about 1,530 lines of code (1,531 nSLOC in Kann's count):

- `src/`: `BitChillOwnable`, `DcaManager`, `DcaManagerAccessControl`, `LendingHandler`,
  `OperationsAdmin`, `PurchaseFees`, `PurchaseMoc`, `PurchaseRbtc`, `PurchaseUniswap`,
  `StablecoinSource`, `TokenHandler`
- `src/idle/`: `IdleDocHandlerMoc`, `IdleHandler`, `IdleHandlerDex`
- `src/layerbank/`: `LayerBankDocHandlerMoc`, `LayerBankHandler`, `LayerBankHandlerDex`

The [README](./README.md#contracts) has the inheritance map. Interfaces of external protocols
(`IMocProxy`, `ICoinPairPrice`, `IWRBTC`, `IUniswapV3SwapRouter`, `ILayerBankPool`,
`ILayerBankAToken`) are ABIs only.

Not reviewed, but context for the review:

- `script/DeployFinal.s.sol`, `script/DeployBase.s.sol`, and `script/Constants.sol`: constructor
  inputs, external addresses, the route map, and the launch parameters. `DeployFinal` imports
  `MocHelperConfig` and `UsdrifHelperConfig` for their struct types only and fills them with its own
  mainnet values. [`ADDRESSES.md`](./ADDRESSES.md) lists the external contracts the deployment binds
  to. [Launch configuration](#launch-configuration) lists the values the review can assume.
- `foundry.toml` and the OpenZeppelin submodule commit: the compiler and dependency artifact
  ([Compiler and dependencies](#compiler-and-dependencies)).
- `test/unit/deployment/FinalDeploymentTest.t.sol`: asserts the wiring `DeployFinal` produces.

Out of scope:

- Interfaces: `src/interfaces/` and `ILayerBankAToken`, `ILayerBankHandler` and `ILayerBankPool` in
  `src/layerbank/`. They hold declarations and NatSpec only, as in Kann's review.
  [R130](./docs/relaunch/R130-interface-natspec.md) checked their documentation against the code.
- `src/sovryn-legacy/` and `src/tropykus-legacy/`. They are kept for local and pinned-fork coverage of
  the shared lending base through a second adapter. `DeployMocSwaps` and `DeployDexSwaps` construct
  them on local and fork runs only: their testnet and mainnet branches revert on Sovryn and Tropykus,
  and `DeployFinal` names neither. Route indexes 2 (Sovryn) and 4 (Tropykus) are left unused so they
  are never reinterpreted as another venue.
- Every other deploy script. BitChill deploys production with `DeployFinal` only. That is a
  deployment decision, not something the other scripts enforce: `DeployMocSwaps` and `DeployDexSwaps`
  create their own `OperationsAdmin` and `DcaManager`, and both have testnet and mainnet branches
  that deploy production handlers. The mainnet branch proposes the Safe as owner; on testnet the
  broadcasting EOA stays owner. A stack built by one of them is a separate deployment, outside this
  review.
- The off-chain consumers (swapper bot, front end, data API, monitoring), which live in other
  repositories, and the code of the external protocols.

### Compiler and dependencies

| | |
|---|---|
| Compiler | solc 0.8.36, EVM `cancun`, optimizer on, 200 runs |
| Shipped bytecode | `[profile.deploy]`: the settings above with `via_ir = true` |
| Day-to-day and CI | `[profile.default]` and `[profile.ci]`: the same settings with `via_ir = false` |
| OpenZeppelin Contracts | v5.7.0 (`cab19933`), git submodule, unmodified |
| forge-std | vendored under `lib/forge-std`; tests and scripts only |

`make check-deploy` compiles `src/`, `test/`, and `script/` under the deploy profile and runs the
suite against the bytecode a broadcast would deploy. One test file,
`test/ai-generated/unit/layerbank/LayerBankHandlerDexTest.t.sol`, is compiled with legacy codegen
under that profile because via-IR fails on it with a Yul stack-too-deep error. No production contract
is affected.

Rootstock executes every opcode this target emits: `PUSH0` since Arrowhead (April 2024), and `MCOPY`
and transient storage since Lovell (March 2025). First-party code uses no blob opcode. `DcaManager`
inherits OpenZeppelin's `ReentrancyGuardTransient`, so transient storage is on the production path.

### Launch configuration

The values `DeployFinal` sets, from `script/Constants.sol`, and what the owner can do to each one
afterward.

| Parameter | Launch value | Owner setter and the bound the contract enforces |
|---|---|---|
| Purchase fee, per handler | 1% up to 250 tokens, then decreasing toward 0.2% ([math](./docs/PURCHASE_FEES.md)) | `setFeeRateParams`: minimum ≤ maximum ≤ 5%. The threshold is any `uint112`; at every value the rate stays between the two |
| Minimum purchase amount, per token | 25 tokens (`25e18` DOC and USDRIF, `25e6` USDT0) | `setTokenMinPurchaseAmount`: non-zero, no upper bound |
| Minimum purchase period | 7 days | `setMinPurchasePeriod`: whole UTC days, at least one |
| Schedules per user and token | 10 | `setMaxSchedulesPerToken`: any `uint16`. Zero blocks every new schedule; existing ones are unaffected |
| Dex oracle floor | 97% of the oracle-implied output | `setAmountOutMinimumPercent`: between 95% (`MIN_AMOUNT_OUT_MINIMUM_PERCENT`, a constant) and 100% |
| Protected purchase window | 5 blocks | None. It is a constant |

Dex paths at deploy: USDT0 → WRBTC through the 0.30% pool; USDRIF → USDT0 (0.05%) → WRBTC (0.30%)
active. The alternate USDRIF → USDT (0.05%) → WRBTC (0.30%) path is not launch-allowlisted.

## Asset and call flow

Users call `DcaManager`, but it never holds user stablecoin or purchased rBTC. A schedule is a ledger
claim keyed by `(stablecoin, scheduleId)`. The assigned handler holds idle stablecoin or lending receipt
shares, executes the purchase, and holds each user's purchased rBTC until that user withdraws it through
`DcaManager`.

An allowlisted swapper submits batches grouped by `(stablecoin, routeIndex)`. `DcaManager` reads each
buyer's address and purchase amount from storage, applies schedule checks and debits before the handler
call, and the transaction reverts atomically if any row, handler, or output bound fails. A multi-handler
batch is also atomic across all handlers.

DOC is redeemed through Money on Chain. USDRIF and USDT0 are swapped to WRBTC through an allowlisted
Uniswap V3 path and then unwrapped only when the user withdraws. The Uniswap path checks both an
oracle-derived floor and the swapper's input-scaled minimum; the stricter bound wins. Across both venues,
the handler supplies the whole retrieved (gross) stablecoin to the venue, and a successful purchase must
consume exactly that amount. No stablecoin fee is withheld first: the purchase fee is a share of the
measured rBTC/WRBTC output, credited to the fee collector afterward. Uniswap additionally requires every
intermediate-token balance on the shared router to return to its pre-swap value.

## Authority and trust boundaries

| Actor | Can | Cannot |
|---|---|---|
| Governance owner (intended Safe) | Configure manager limits; register new route indexes; assign each token-route handler once; pause deposits per pair; manage swappers; configure each handler's fees and Dex safety settings | Replace an assigned handler, reclassify a route, migrate or rescue user funds, renounce ownership |
| Swapper | Activate the five-block protected window; execute due batches; switch a Dex handler among paths governance already allowlisted | Add a path, change fees/oracle/floors, withdraw user funds, redirect a row's buyer or amount |
| Schedule owner | Fund and manage their schedules; withdraw their stablecoin, interest, and accumulated rBTC; take their lending position on a token and route as the venue's receipt token | Address another user's schedule through a mutator |
| External protocols and listed tokens | Provide custody, redemption, exchange rates, prices, and swaps used by handlers | — |

The swapper is trusted for liveness and batch selection. It may omit a due schedule, submit a zero
caller minimum, or choose any governance-allowlisted Dex path. It is not trusted for custody: the
schedule supplies the buyer and amount, and a Dex handler's oracle floor remains when `minRbtcOut` is
zero. MoC has no separate BitChill oracle floor; its caller minimum still binds on measured output.
The production bot policy requires positive quoted minimums: MoC pricing after venue fees for DOC,
and DEX quotes for the other launch tokens, each with a configured tolerance. This is an operational
requirement; the contracts retain the zero-minimum option.
Governance is a configuration trust boundary. Add-only handler assignment limits a bad future
configuration to newly registered pairs/routes, but a malicious or misconfigured owner can still make
unsafe fee, oracle, floor, path, or listing decisions within the explicit setter bounds. No owner call
can set the Dex floor below 95% of the oracle-implied output. That bound does not cover `setMocOracle`,
which replaces the price the floor is computed from in one transaction with no bound against the
previous oracle.

**Worst case for a swapper key, leaked or run under a bad policy.** The key can reopen the protected
window in the block the previous one ends, submit a zero caller minimum, and activate any allowlisted
Dex path. While windows are chained, users cannot pause or unpause, edit, delete, withdraw stablecoin
or interest, or withdraw lending shares. Each Dex schedule that comes due in that time can be filled
down to the oracle floor (3% below the oracle at launch settings, never more than 5%), once per
period. MoC routes have no pool to move. Principal cannot leave to anyone but its owner.
`revokeSwapper` stops the key opening further windows; a window it already opened expires at its
recorded unlock block. The Safe sends the revocation as a transaction of its own: batched with a path
call, the key can make that call revert, and the revocation with it
([runbook](./docs/relaunch/CUTOVER_RUNBOOK.md#compromised-swapper)). An honest bot that reactivated
after every failed purchase would chain windows the same way, so under the operating policy the bot
never opens a window by itself. Only a run started by hand does: it activates at most once and never
reactivates after a failure ([R66](./docs/relaunch/R66-batch-row-front-running.md)). The contract
does not enforce this policy. The key risk is accepted without a mandatory gap between windows: a gap
would give users a few open blocks they are unlikely to use before the Safe revokes the key, and a
loose fill pays the key holder only if they also move the pool around the batch.

All eight ownable deployments are constructed under the broadcaster EOA, configured, and then propose
the Safe as pending owner. The Safe must accept each one. Until acceptance, the broadcaster remains
owner; afterward, ownership is independent per contract and configuration can diverge unless operations
apply the same decision everywhere it is meant to apply.

Handler admission checks registry affiliation, not canonical manager identity.
An impostor manager can return the same registry from `i_operationsAdmin()`.
Before acceptance or permanent assignment, operations must verify the handler's exact immutable manager, stablecoin, and released code.
An incorrect owner assignment can disable that pair or expose tokens approved to the incorrectly bound handler.
The Safe controls later assignments; the broadcaster EOA configures the initial stack before Safe acceptance.
The [cutover runbook](./docs/relaunch/CUTOVER_RUNBOOK.md) specifies those checks.

How the boundaries are enforced:

- Handlers take deposits, withdrawals, interest calls, purchases, and rBTC claims from their immutable
  `DcaManager` only (`onlyDcaManager`). Everything else a handler accepts directly:
  - its owner's setters and `transferOwnership`, and `acceptOwnership` from the pending owner;
  - `setPurchasePath` on a Dex handler, from the owner or a swapper;
  - `restoreLendingApproval` and `restoreSwapRouterApproval` from anyone, which re-grant the allowance
    set at construction;
  - native rBTC from anyone, through an open `receive()`. Money on Chain payouts and WRBTC unwraps
    arrive that way. A purchase credits only the balance increase it measures around its own venue
    call, so rBTC sent in at any other time is credited to no one, and no function recovers it.
- Lending handlers keep a standing unlimited stablecoin allowance to their lending market, and Dex
  handlers to SwapRouter02. The spender can therefore pull any stablecoin the handler holds at any
  time, not only during a BitChill call.
- `DcaManager` checks a caller-selected schedule's owner in `_callersSchedule`, with no owner argument.
  `withdrawLendingShares` instead walks the caller's own id list and reads those schedules directly,
  as `_lockedPrincipal` does. Creation uses a fresh nonce; deletion follows the owner check. Getters
  can read any schedule. The purchase path reads the buyer from the schedule and needs no owner check.
- Every external function that writes a schedule is `nonReentrant`, both purchase entry points
  included. A purchase reached from a token or market callback during a user call reverts, and so
  does a claim or any other guarded call made during a purchase. `batchBuyRbtcAcrossHandlers` loops
  the private one-handler helper, not the guarded entry point. As defense in depth, `depositToken` and
  `withdrawToken` store and log the new balance before their handler call, and no user mutator writes
  back a value read before it.

`AGENTS.md` lists these and the other invariants contributors must preserve, under **Protocol
invariants**, with the reason for each.

## Accounting properties worth checking

- Deposits credit only the handler's measured balance increase and require it to equal the request;
  fee-on-transfer tokens are unsupported.
- Idle handlers keep no per-user book: pooled cash is bounded by the schedule balances `DcaManager`
  debits before any outflow, plus the exact-delta checks on deposits and purchases. Lending handlers
  keep per-user virtual shares and clamp withdrawals to their share-backed stablecoin value.
- Every successful lending redemption must reduce the handler's external receipt-share balance by
  exactly the virtual shares debited. Rounding can limit the funded amount before redemption.
  A venue fee or realized loss can reduce cash after the debited claim was fully consumed.
- Every successful lending deposit must reduce the handler's stablecoin balance by exactly the amount
  supplied to the market. A market that takes less or more reverts the deposit.
- A lending-share withdrawal zeroes every schedule balance the user holds on that token and route and
  transfers receipt shares to them. The measured fall in the handler's receipt-share balance must
  be positive and at most their booked shares. A one-share remainder is forfeited and stays unbooked
  on the handler; a larger remainder stays booked for a later withdrawal. Under supported LayerBank
  rounding (half-up or round-up), the remainder is at most one scaled share. `SharesWithdrawn` reports
  only the measured transfer; `UserSharesUpdated` reports the final book after any forfeiture.
  No stablecoin moves.
- Integrator return values and balance views are not treated as received cash. Stablecoin and native
  receipts are measured by balance deltas.
- Every successful purchase must reduce the handler's stablecoin balance by exactly the gross amount
  retrieved for the batch and passed to the venue. A positive rBTC/WRBTC receipt with a partial or
  excessive input delta reverts the entire batch.
- Purchase fees are computed per row from the adjusted funding weights and configured independently on
  every handler. No stablecoin moves to the collector: after the venue call, measured output `Q` is
  split over their sum `G`. Each buyer is credited `floor(Q × netᵢ / G)` and the collector
  `floor(Q × F / G)` on the same accumulated-rBTC books, where `netᵢ` is the row's funding weight
  minus its fee and `F` the batch fee. Idle funding weights equal the nominal amounts. `minRbtcOut`
  is quoted for `quotedStablecoinIn`, in token base units. The execution minimum is
  `ceil(minRbtcOut × retrieved / quotedStablecoinIn)`, computed with full-precision arithmetic.
  A positive quoted minimum requires nonzero quoted input; a zero minimum disables this caller bound.
  The venue receives that scaled minimum, which also binds on measured `Q` before the fee share.
  The independent Uniswap oracle floor uses actual input too.
  The per-row `amountSpent` reported in events is the row's share of the retrieved gross. Integer
  division can leave less than one wei per row, and per fee, uncredited in the handler.
- Schedule principal is the amount still authorized for purchases, not a mark-to-market claim on a
  lending position. A full receipt-share claim may redeem for less stablecoin after an external loss or
  fee; the shortfall is not restored to principal.
- Accumulated rBTC is payable only to the recorded user through `DcaManager`; there is no owner rescue
  or arbitrary recipient parameter.

## Scheduling and failure semantics

Purchase periods are whole numbers of UTC days and at least the configured minimum. Before the first
successful purchase, `cadenceAnchor` is zero; that purchase establishes the cadence at the current UTC
midnight. Later eligibility is measured from that grid.

A successful purchase consumes the newest due slot and all earlier missed slots. Missed purchases are
not caught up: funds remain in the schedule and its lifetime extends. An established weekly Monday
schedule that fails Monday and succeeds Tuesday is next due the following Monday. While its period is
unchanged, a schedule cannot purchase twice in one UTC day, even after a long gap. All transactions
included within a due UTC day are equivalent for cadence; a later retry changes only execution price
and external market state.

A period edit does not move the anchor, so the next due day is the existing anchor plus the new period.
The owner can therefore make their own schedule due again on a day it already bought: after a purchase
that landed at least one new period late, shortening the period to no more than that lateness puts
anchor-plus-period on or before today. A 28-day schedule bought seven days late and then set to seven
days is due again that same day. Repeated period reductions can make the same schedule eligible
several times that day if the anchor remains sufficiently old. Each purchase still requires an
authorised swapper transaction; edits do not execute purchases. The bot runs weekly at launch.
One successful purchase per schedule per bot cycle prevents the reported repeated-execution sequence;
cron frequency alone does not prove that execution rule. The user funds each purchase and pays its fee.
`setPurchasePeriod` is blocked during a protected window like every other edit.
This is accepted, not enforced away: refusing a period that makes the schedule immediately due would
also refuse ordinary mid-cycle shortening.

The protected purchase window blocks only schedule edits/deletion, stablecoin/interest withdrawals, and
lending-share withdrawals through activation block `N + 4`; those actions resume at `N + 5`. Creation, deposits, interest top-up,
rBTC withdrawal, reads, governance, and purchases remain open. Purchases do not require a live window.

Other deliberate availability trade-offs:

- A bad row reverts its entire handler batch; a bad handler batch reverts an across-handlers call.
- A Dex batch executes at the pool price when it is included, and any account can move a thin pool
  around it. Two outcomes follow. In the first, the account moves the pool past the batch's minimum
  output just before inclusion and the batch reverts. No funds move, and each schedule keeps its
  balance; whether a schedule buys later depends on its cadence and the bot's execution policy. In the
  second, the account moves the pool to just above the minimum output, the batch executes at that worse
  price, and the account reverses its position afterwards (a sandwich). Users receive less rBTC and the
  account keeps the difference, less pool fees and gas. The second is the worse case, because value
  moves.

  The contract enforces the higher of two minimums: the batch's `minRbtcOut`, which the keeper supplies
  and the contract scales to the stablecoin actually retrieved, and the oracle floor, 97% of the
  oracle-implied output in the release configuration (the owner can set it between 95% and 100%). How the
  keeper chooses `minRbtcOut` is off-chain policy that the contract does not check. The keeper (the
  swapper bot) sets it so that a purchase costing more than 0.75% in pool fees and price impact,
  against the pools' price at its quote block, cannot succeed
  ([execution policy](./docs/DEX-CAPACITY-POLICY.md#execution)). It quotes, and checks the quote
  against the oracle, before sending, and it broadcasts through the public mempool, so it cannot see the
  ordering of transactions at inclusion. The loss normally stops at the keeper's minimum. When that
  minimum is stale or looser than the policy intends, value can be taken down to the floor.

  This applies to the Dex routes only (USDRIF and USDT0, once enabled). DOC purchases through Money on
  Chain have no pool to move.
- Lending schedule principal is nominal; receipt shares are the actual claim. Each purchase row uses
  a rounded-up share debit. If the buyer has fewer shares, the row consumes those shares and reduces
  its funding weight to their stablecoin value. Fees and output allocation use the funded weights.
  Nominal principal can still exceed share value by rounding dust.

  After a lending loss, purchases continue while shares fund the rows. A zero-value row still reverts,
  including a repeated buyer's later row after an earlier row empties the position. Illiquidity,
  zero received cash, an incompatible share burn, or an unmet minimum output also causes atomic
  rollback. The bot must simulate actual gross funding. See the
  [AuditAgent dispositions](./audits/in-house/2026-10-06-Nethermind/README.md).
- A user pause blocks purchases only. A governance deposit pause blocks new inflows only, preserving
  purchases and exits.
- Contracts are not proxies. Recovery from a defective immutable handler is a new route index plus
  manual user exit/re-entry, not an in-place upgrade or owner migration.
- Each Dex handler's Uniswap router is immutable. The router pulls the input stablecoin from the handler
  and holds each intermediate token between pools, so a stablecoin issuer that blocks the router (for
  example USDT0) stops purchases on every Dex handler whose path uses that token. Exits do not use the
  router. Recovery is the new-route path above.

## External assumptions and unsupported cases

- Listed stablecoins, Money on Chain, lending markets, the Uniswap router/pools, WRBTC, and the MoC
  BTC/USD oracle remain correct and available. External illiquidity, pauses or market limits can revert
  purchases, withdrawals or deposits. A lending market can refuse a deposit, for example when the
  deposit would exceed its supply cap or the reserve is frozen; the idle route for the same token stays
  open. A supply cap covers the whole reserve, so deposits from any supplier, inside or outside
  BitChill, can use up the room a BitChill deposit needs.
- Borrowers can take a lending reserve's cash, including in the same block as a preflight read. That
  stops lending purchases and cash exits on the route until cash returns, and no check before the call
  can guarantee it succeeds. `withdrawLendingShares` needs no reserve cash, and the idle route for the
  same token is unaffected.
- The lending index is the venue's accounting rate, not proof that its claims are backed. A reserve
  deficit does not lower it: a loss reaches users as failed redemptions or as lower measured cash.
  Handlers compute no haircut of their own.
- MoC refuses a DOC redemption whose transaction gas price exceeds its `maxGasPrice`. If Rootstock's
  minimum gas price rises above that cap, no DOC purchase can execute. Exits do not use MoC.
- If a stablecoin issuer removes an idle handler's cash, the handler cannot pay every schedule's
  principal. Idle handlers keep no per-route ledger, so purchases and withdrawals pay from the remaining
  cash in arrival order: the loss falls on the users who withdraw or are bought for last, including
  users who deposit before the owner pauses deposits on that pair. The owner's response is in
  [the cutover runbook](./docs/relaunch/CUTOVER_RUNBOOK.md#stablecoin-issuer-action-against-a-handler).
- A lending-share withdrawal redeems no stablecoin. `withdrawLendingShares` hands over the receipt tokens,
  and the user redeems them at the venue when it can pay, including through any withdrawal queue the
  venue runs. It still depends on the venue: a pause that blocks transfers blocks it (on LayerBank a
  paused reserve does, a frozen one does not). The handler debits its own receipt-share decrease, not
  the user's increase, so a venue transfer fee falls on the withdrawing user. A one-share remainder
  is forfeited; larger remainders remain claimable. LayerBank's transfer sizing is in
  [`src/layerbank/README.md`](./src/layerbank/README.md). The share withdrawal is blocked during a
  protected window like every other withdrawal.
- The Dex floor accepts any price the configured MoC BTC/USD feed reports as valid. The feed's validity
  period, which the cutover runbook records, is its only freshness bound: a valid price can lag the
  market within it, which loosens the floor or reverts a fair swap. Handlers add no second age
  check and do not compare the price with the pool.
- Dex pricing assumes the input stablecoin is worth one USD; there is no stablecoin/USD oracle.
  A downward depeg can stop swaps at the configured BTC/USD-derived floor. An upward depeg does not
  raise that floor. A fair pool can pay the premium, but the floor does not require it; a tight
  quote-derived `minRbtcOut` protects the batch. The additional headroom with a weak caller minimum
  is accepted under the peg assumption.
- Users and the fee collector must accept native rBTC with empty calldata. EOAs and compatible
  payable contract accounts meet this requirement; permanently rejecting accounts are unsupported.
  They can create schedules and receive credits but cannot claim them through signer-bound payouts.
  A failed claim preserves the credit. Dex claims unwrap WRBTC and have the same requirement.
  No alternate recipient, wrapped claim, or owner rescue exists.
- Dex input tokens must have at most 18 decimals. Fee-on-transfer tokens and asynchronous or partial
  lending redemptions are unsupported.
- A listed stablecoin that starts charging the sender an extra fee on `transfer` is an accepted risk. An idle
  withdrawal would then lower the handler's balance by more than it lowers the user's schedule balance, and
  later withdrawals could fall short. None of the listed stablecoins does this today. A contract check that
  reverts any payout whose balance change differs from the amount sent was written and not merged
  ([#216](https://github.com/BitChillRSK/dca-contracts/pull/216)): it would stop every payout that carries the
  surcharge, even while the handler can cover it, and idle users have no in-kind exit. The owner can pause
  deposits on the affected route to limit new exposure.
- LayerBank redemptions are sized for the Pool's current aToken burn rounding (Aave half-up `rayDiv`)
  and a liquidity index of at least one RAY. Upstream Aave v3 has since moved burns to round up. If the
  LayerBank Pool adopts that, a large share of LayerBank redemptions (purchases and withdrawals) revert
  on the exact share-consumption check until a re-derived handler is deployed on a new route; no claim
  is orphaned and no funds move. Lending-share withdrawals keep working: they transfer the floored amount, which
  never moves more than the booked shares under either rule. `make fork-layerbank`
  asserts the live burn and transfer rounding at the chain tip (`LayerBankLivePoolProbe`), so operations
  should rerun it whenever the Pool or aToken implementation changes. See `src/layerbank/README.md`.
  This upgrade assumption is separate from current half-up mint rounding: a fresh deposit can mint
  fewer shares than a nominal full-principal purchase requires. The per-row share clamp and adjusted
  allocation weights handle that current rounding gap without relaxing the burn check.
  [The share-exit rounding example](./docs/relaunch/LAYERBANK_ROUNDING.md) records block 9443471,
  distinguishes a forfeited handler share from a recoverable user-held Pool remainder, and derives
  the two-deposit cash bound. The fork test completes the user's redemption and checks both balances.
- Third-party incentive campaigns on a lending market (for example Merkl) are not claimed or
  distributed. Handlers pay out the market's native interest only.
- The bot must quote, simulate, group rows by handler, and retry within the due UTC day when
  appropriate. It does not open the protected window by itself
  ([R66](./docs/relaunch/R66-batch-row-front-running.md) records its recovery from a reverting row and
  the run started by hand that uses the window). Monitoring must track custom errors and the event
  ABI. A purchase emits no cadence-anchor event: `PurchaseRbtc__RbtcBought` is the purchase signal,
  and an indexer reads the new anchor from `getDcaSchedule` or recomputes it from the previous one.

## Earlier reviews and static analysis

[`audits/README.md`](./audits/README.md) lists every report. Two manual reviews from 2025 cover the
pre-relaunch code. The relaunch code has had three automated audits (Krait, Nethermind AuditAgent, and
Pashov Audit Group's open-source solidity-auditor skill, October 2026) and two manual reviews, by
Kann Audits (November 2026) and Zealynx Security (December 2026). The Krait report's **Resolution** section records its decisions. The
[AuditAgent companion](./audits/in-house/2026-10-06-Nethermind/README.md) records all six dispositions
separately from the unchanged original report. Its accounting fixes change executable code after the
first two scans. The Pashov scan ran after those fixes. Its two findings, 28 leads and Fizz follow-ups
have owner-approved dispositions in
[`PASHOV_TRIAGE_DECISIONS.md`](./docs/relaunch/PASHOV_TRIAGE_DECISIONS.md), implemented by
[R117](./docs/relaunch/R117-pashov-mitigations.md) and
[R118](./docs/relaunch/R118-pashov-optional-hardening.md); the register lists the closure conditions
still open. The [Pashov companion](./audits/in-house/2026-10-13-Pashov-Skills/README.md) also covers the X-Ray
pre-audit map and the Fizz fuzzing suite in `test/fizz/`. Kann Audits reviewed the relaunch
implementation files at `a229ea3b` and the fixes through `8cf01e68`. Their
[report](./audits/independent/2026-12-02-Kann-Audits.pdf) counts 6 Low and 30
Informational findings, each with BitChill's response; the fixes are
[R121](./docs/relaunch/R121-kann-audit-followups.md) to
[R129](./docs/relaunch/R129-kann-fix-review.md). The [audit index](./audits/README.md#kann-audits-review-november-2026)
maps the issue numbers the specs cite to the report's IDs.

Zealynx Security reviewed the same 17 files at `6e9a92f` in December 2026. Its
[final report](./audits/independent/2026-12-21-Zealynx-Security.pdf) counts one Low and four Informational
findings: four fixed (two in the keeper, two in documentation) and one acknowledged (I-01, above). No fix
changed the audited Solidity files. Its Kontrol proofs cover the default build, not the `via_ir` build that
is deployed. The [audit index](./audits/README.md#zealynx-security-review-december-2026) lists each finding
and its status. Accepted risks are stated in this guide.

Slither and Aderyn run on `src/` only (`make slither`, `make aderyn`). Slither exits non-zero because
its triaged findings are kept visible instead of suppressed. Each detector's classification, false
positive or accepted design, is in
[`docs/relaunch/R73-RELEASE_RECORD.md`](./docs/relaunch/R73-RELEASE_RECORD.md#static-analysis-triage).

## Reproducing the release gates

```bash
git submodule update --init --recursive
make check
make check-deploy
make fork-layerbank
make fork-dex-path
make slither
make aderyn
```

CI pins Foundry v1.9.0; use the same version locally. Fork commands require `RSK_MAINNET_RPC_URL`.
`make check-deploy` is separate and slow because it recompiles everything under via-IR. The fork
suites run on Anvil/revm against live state and are not a Rootstock consensus or compiler proof. The
[README](./README.md#testing) describes each lane.

The specs under `docs/relaunch/` record why each choice was made. This guide and the verified source
state the current protocol without requiring that history.

## Required before mainnet

- An independent manual review of a frozen commit, with every finding resolved or explicitly accepted.
- Final sign-off on the launch configuration above. Fee changes apply to later purchases immediately;
  manager minimums constrain later creates and edits and do not rewrite existing schedules.
- A deployment of a `FOUNDRY_PROFILE=deploy` (`via_ir = true`) artifact to Rootstock testnet, verified
  on Blockscout. An optimizer-on, no-IR artifact has been deployed and verified there; the via-IR one
  has not.
- The release gates above, rerun on the frozen commit.

[`docs/relaunch/CUTOVER_RUNBOOK.md`](./docs/relaunch/CUTOVER_RUNBOOK.md) is the operator's sequence
for the deployment itself.
