# R130 interface findings

Reviewed base: `main` at `8cf01e68` (2026-12-01). All findings below require comments only.
Line numbers refer to that base, before edits. The table records the original text, code behavior, and correction.

## Findings table

Each row covers one comment block from the initial review. Rows follow file and base-line order.
The review follow-ups below record later corrections.

| File and base line | Existing statement or omission | Current implementation | Correction |
|---|---|---|---|
| `src/DcaManager.sol:766` (`_withdrawToken payout comment`) | A successful lending withdrawal allegedly consumes the full external claim. | A zero-value position can return without redemption; the manager ignores measured payout for its principal debit. | Remove the redundant comment. The existing function description states the requested-principal rule. |
| `src/interfaces/IDcaManager.sol:6` (`IDcaManager`) | The header omits the common reentrancy rule. | Every external schedule mutator uses the transient guard. | Every external schedule mutator, including both purchase entry points, is non-reentrant. |
| `src/interfaces/IDcaManager.sol:76` (`DcaManager__TokenBalanceUpdated`) | The event lists covered operations but does not define amount or the share-exit exception. | amount is the resulting balance; share exits skip schedules already at zero. | `amount` is the resulting principal balance, not the change or measured payout. |
| `src/interfaces/IDcaManager.sol:122` (`DcaManager__DcaScheduleDeleted`) | The event describes a refund that can differ from principal, without the zero-principal call behavior. | Deletion reports measured outflow and skips the handler call for zero principal. | `refundedAmount` is the measured handler outflow, not the retired principal. A zero-principal deletion makes no handler withdrawal call. |
| `src/interfaces/IDcaManager.sol:238` (`createDcaSchedule`) | The function omits positive-deposit, packed-width, schedule-cap, and nonce limits. | Creation rejects zero deposits, overflowing arguments, exhausted ids, and a reached cap. | Positive amount requested from the caller. Deposit, purchase amount, period, and route must fit `uint128`, `uint96`, `uint32`, and `uint32`, respectively. |
| `src/interfaces/IDcaManager.sol:259` (`depositToken`) | The function omits positive-deposit and resulting-balance limits. | Deposits reject zero and require the resulting balance to fit uint128. | Positive amount requested from the caller. The resulting schedule balance must fit `uint128`. |
| `src/interfaces/IDcaManager.sol:270` (`setPurchaseAmount`) | The function describes validation and emission without its window restriction or repeated-value behavior. | The window blocks the call; a repeated valid amount still emits. | Blocked during a protected purchase window. Emits `DcaManager__PurchaseAmountSet` after validation, including when the amount equals the current amount. |
| `src/interfaces/IDcaManager.sol:281` (`setPurchasePeriod`) | The function omits its window restriction, width, repeated-value behavior, and unchanged cadence anchor. | The guarded setter casts uint32, emits repeated valid values, and preserves the anchor. | The period must fit `uint32`. The cadence anchor stays unchanged; eligibility uses the replacement period. |
| `src/interfaces/IDcaManager.sol:305` (`deleteDcaSchedule`) | The function omits its window restriction and does not identify the handler payout rules. | Deletion uses the withdrawal payout and rejects calls during a protected window. | The refund follows `ITokenHandler.withdrawToken` payout rules. Blocked during a protected purchase window. |
| `src/interfaces/IDcaManager.sol:317` (`withdrawToken`) | Every successful lending withdrawal allegedly consumes the full external claim; the function omits its window restriction. | Zero-value positions can return without redemption; principal still decreases by the request. | Principal is reduced by the requested amount, irrespective of the handler's measured payout. Lending payout and share-debit rules follow `ITokenHandler.withdrawToken`. |
| `src/interfaces/IDcaManager.sol:331` (`withdrawTokenAndInterest`) | The function names the lending route but omits payout rules and the window restriction. | It performs principal withdrawal and interest redemption under the window guard. | Principal follows `withdrawToken` accounting; interest follows `ILendingHandler.withdrawInterest` payout rules. |
| `src/interfaces/IDcaManager.sol:341` (`topUpFromInterest`) | The purchase-boundary rule omits the resulting-balance width. | The resulting balance must fit uint128. | The new balance must fund at least one more purchase than the old one and fit `uint128`. |
| `src/interfaces/IDcaManager.sol:354` (`withdrawAllAccumulatedInterest`) | The function omits the protected-window restriction and the source of each payout. | Each lending pair uses withdrawInterest; the window blocks the whole call. | Each lending pair follows `ILendingHandler.withdrawInterest` payout rules. Blocked during a protected purchase window. |
| `src/interfaces/IDcaManager.sol:394` (`activateProtectedPurchaseWindow`) | The comment lists blocked calls and other available calls without expressly stating that purchases need no activation. | Both purchase entry points work with or without a window. | Purchases do not require activation. |
| `src/interfaces/IDcaManager.sol:433` (`setMinPurchasePeriod`) | The minimum is at least one whole day; the width limit is omitted. | Validation requires whole days and a uint32 value. | A whole number of UTC days, at least one. Must fit `uint32`. |
| `src/interfaces/IDcaManager.sol:440` (`setMaxSchedulesPerToken`) | The parameter is described only as the new cap. | The setter permits zero and casts to uint16; zero prevents creation. | Must fit `uint16`. Zero prevents schedule creation. |
| `src/interfaces/IDcaManager.sol:499` (`getAccumulatedRbtcBalance`) | The getter omits route width and missing-handler refusal. | Registry reads check uint32 and the manager rejects unassigned pairs. | `routeIndex` must fit `uint32`. An unassigned pair reverts with `DcaManager__TokenNotAccepted`. |
| `src/interfaces/IDcaManager.sol:508` (`getAccruedInterest`) | The quote allegedly never exceeds the spendable ceiling; route width and assignment are omitted. | Separate view/current rate hooks do not enforce rate ordering; route checks precede the quote. | That rate relationship is a market assumption, not a check here. `topUpFromInterest` checks the current-rate ceiling at execution. |
| `src/interfaces/IDcaManager.sol:527` (`canActivateProtectedPurchaseWindow`) | The notice uses conditional wording and the word now. | The getter compares the current block with the unlock block. | Whether an authorized swapper can activate a protected purchase window. |
| `src/interfaces/IDcaManagerAccessControl.sol:4` (`IDcaManagerAccessControl`) | The header describes caller refusal but omits zero-manager rejection. | The constructor rejects a zero manager; the modifier checks the pinned caller. | Construction rejects a zero DcaManager. Only the pinned address may call `onlyDcaManager` entry points. |
| `src/interfaces/ILendingHandler.sol:38` (`LendingHandler__InterestWithdrawn`) | The event says only that interest was paid. | Its amount is measured redemption proceeds sent to the user; no-interest returns emit nothing. | `underlyingAmountWithdrawn` is the stablecoin measured on redemption and sent to the user, not the calculated interest or a measured recipient-balance delta. |
| `src/interfaces/ILendingHandler.sol:66` (`LendingHandler__ShareConsumptionMismatch`) | The notice describes exact consumption for every path. | Redemption requires exact consumption; share withdrawal accepts a smaller positive transfer. | Receipt-share consumption failed the redemption or share-withdrawal balance check. |
| `src/interfaces/ILendingHandler.sol:91` (`withdrawInterest`) | The function omits rounded share debits, measured payouts, and possible payout differences. | It rounds shares up, requires exact consumption, and pays measured proceeds. | Pays measured redemption proceeds, which can differ from calculated interest through rounding, fees, or realized loss. |
| `src/interfaces/ILendingHandler.sol:147` (`quoteAccruedInterest`) | The quote is allegedly the same figure and never above the current-rate amount; caller access is omitted. | The getter requires DcaManager; separate rate hooks do not enforce their ordering. | Called only by DcaManager. That relationship is a market assumption, not a check here. |
| `src/interfaces/IOperationsAdmin.sol:4` (`IOperationsAdmin`) | The header says pauses affect inflows without defining the two blocked calls or all mutation access. | Only creation/deposits check the pause; all registry mutations require the owner. | All registry mutations are owner-only. Deposit pauses block only schedule creation and deposits, not interest top-ups. |
| `src/interfaces/IPurchaseFees.sol:54` (`PurchaseFees__FeeCredited`) | The formulas use undefined symbols and omit the positive-rBTC emission condition. | The event uses measured output, total fees, funded weights, and a positive rBTC credit. | `Q` is measured gross rBTC output, `F` is the sum of per-row stablecoin fees, and `G` is the sum of funded row weights. |
| `src/interfaces/IPurchaseFees.sol:78` (`setFeeRateParams`) | The function omits owner access, unchanged success, and the bound width. | The owner can submit unchanged valid parameters without writes/events; the bound is uint112. | Owner-only. Valid unchanged parameters succeed without writes or events. The lower bound must fit `uint112`. |
| `src/interfaces/IPurchaseFees.sol:89` (`setFeeCollector`) | The function names unchanged refusal but omits access and ownership of existing credits. | Only the owner changes future credit allocation; previous credits stay with the previous collector. | Owner-only. Existing credits remain claimable by the previous collector. |
| `src/interfaces/IPurchaseRbtc.sol:6` (`IPurchaseRbtc`) | The header says the whole surface permits only DcaManager. | Only mutators require DcaManager; accumulated-balance reads permit any account. | Only DcaManager may call the mutators. Any account may read accumulated balances. |
| `src/interfaces/IPurchaseRbtc.sol:44` (`PurchaseRbtc__BelowSwapperMinimum`) | The error names the attached minimum without its input scaling. | The handler scales the gross-output minimum before comparison. | Measured gross output is below the caller minimum scaled to actual retrieved input. |
| `src/interfaces/IPurchaseRbtc.sol:55` (`batchBuyRbtc`) | The function omits clamp-event visibility and array-length preconditions. | The schedule debit stays nominal; spending uses funded weights; the manager supplies aligned arrays. | A funding clamp emits no dedicated event. DcaManager supplies non-empty, equal-length arrays; this handler does not validate their lengths. |
| `src/interfaces/IPurchaseUniswap.sol:82` (`PurchaseUniswap__IntermediateBalanceChangedInRouter`) | Every mismatch is described as a later-hop shortfall. | Any change to an intermediate-token router balance reverts. | An intermediate token's router balance differs from its pre-swap balance. |
| `src/interfaces/IPurchaseUniswap.sol:119` (`setAmountOutMinimumPercent`) | The function omits owner access and leaves caller-minimum scaling implicit. | Only the owner sets the floor; venue execution receives the input-scaled caller minimum. | Owner-only. Uniswap `amountOutMinimum` is the greater of this floor and the caller minimum scaled to actual retrieved input. |
| `src/interfaces/IPurchaseUniswap.sol:131` (`setMocOracle`) | The function omits owner access and the validation boundary. | Only the owner can call; the setter checks zero/unchanged addresses without calling the feed. | Owner-only. The setter checks the address, not the oracle's price or interface. |
| `src/interfaces/ITokenHandler.sol:17` (`TokenHandler__TokenWithdrawn`) | The event distinguishes principal from interest but does not define its measured amount or zero-payout coverage. | The amount is handler outflow; zero lending payouts emit no event. | `amount` is the measured decrease in this handler's stablecoin balance, not requested principal. A zero lending payout emits no `TokenWithdrawn`. |
| `src/interfaces/ITokenHandler.sol:23` (`TokenHandler__DepositAmountMismatch`) | The error description groups all unexpected receipts without defining its measured-receipt comparison. | The mismatch check compares the nonnegative measured receipt with the request; negative deltas panic earlier. | The measured stablecoin receipt does not match the requested deposit. This error covers shortfalls, including a zero receipt for a positive request, and over-delivery. |
| `src/interfaces/ITokenHandler.sol:36` (`depositToken`) | The function describes the token pull but omits the lending deposit checks. | Lending deposits measure exact market consumption and credit only measured shares. | A lending handler then requires the market to consume exactly that deposit and credits only the measured receipt-share gain; zero gained shares revert. |
| `src/interfaces/ITokenHandler.sol:45` (`withdrawToken`) | Every successful lending withdrawal allegedly consumes the full request claim, and the description covers only cash shortfalls. | Redemptions enforce the exact share debit; zero-value positions skip redemption; measured payouts can differ. | Each lending redemption requires the external share decrease to equal the virtual share debit. Pays measured redemption proceeds. A position worth zero stablecoin returns zero without redemption or transfer. |

## Error and event declaration check

All 120 declarations have at least one production `emit` or `revert` use in `src/` after comments are excluded.
All uses and their conditions were compared with the declaration descriptions.

| Interface | Error and event declarations | Result |
|---|---:|---|
| `IDcaManager` | 46 | All used |
| `IDcaManagerAccessControl` | 2 | All used |
| `ILendingHandler` | 12 | All used |
| `IOperationsAdmin` | 19 | All used |
| `IPurchaseFees` | 9 | All used |
| `IPurchaseRbtc` | 9 | All used |
| `IPurchaseUniswap` | 18 | All used |
| `IStablecoinSource` | 1 | All used; no correction |
| `ITokenHandler` | 3 | All used |
| `ILayerBankHandler` | 1 | Used; no correction |

## Already-correct audit fixes

The interfaces already describe the amount setter without a balance bound, creation's amount checks,
measured share transfers and one-share forfeiture, unchanged swapper/configuration errors, both purchase guards,
the purchase-boundary top-up rule, zero-manager rejection, stablecoin decimals, the fixed 95% Dex floor,
constructor setter events, setter/event renames, and both protected-window pause directions.
The refinements above add missing consequences and remove stronger claims than the code enforces.
The schedule-id list's enumeration, cap, locked-principal, and share-exit roles agree with the getter and exit surfaces.
No requested interface refers to `WithdrawalAmountAdjusted`, the removed safety setting, `update…`, or “slippage band”.

## ABI findings and consumer impact

No error, event, function, argument, indexed field, or declaration is removed, added, or reordered.
Source changes are comments, except owner-approved parameter and return names that now match their interfaces. `OperationsAdmin`'s ABI JSON names the outputs of `getHandler` and `areDepositsPaused` (`handler`, `paused`), and `TokenHandler` and the fourteen handler artifacts built on it name the `depositToken` and `withdrawToken` amount input `amount`; selectors, types, encoding, and stripped bytecode are unchanged. No consumer issue is required under `AGENTS.md` **Consumer follow-up**.
The review does not modify any third-party ABI.

## Review evidence

Compared all ten requested interfaces with their implementations, inherited bases, and lending adapters.
The repository evidence is the source diff `a229ea3b..8cf01e68` and the tracked R121–R129 specs.
The initial review also used the private Kann report and relaunch control notes.

## Validation

### Default-profile build

Passed at the base and after the edits: `forge build src` (solc 0.8.36, optimizer 200, no IR).
The complete baseline `forge build` also passed. Compiler warnings concern existing implementation/test code.

### Deployment-profile build

Passed at the base and after the edits: `FOUNDRY_PROFILE=deploy forge build src` (via IR).
Explicit `src` targeting builds every deployable contract and excludes test helpers.
The broader deployment build was stopped during test compilation; no test execution was required.

### Bytecode comparison

Passed: all ten deployable first-party contracts have byte-identical metadata-stripped creation and runtime code
against `8cf01e68`, under both profiles: 40 successful byte comparisons. The review follow-up also
passes the same 40 comparisons against the prior PR head, `f6305b06`.
This includes all eight handler leaves, including the four legacy leaves, plus DcaManager and OperationsAdmin.
The comparison reads each known artifact path derived from `src/`; it does not search artifact directories.
For each bytecode object, it decodes the trailing two-byte metadata length, validates a CBOR-map prefix,
removes that metadata and its two-byte length, and compares every remaining byte.

The following SHA-256 prefixes identify the compared stripped bytes. Each value matches the base and this branch.

| Contract | Default creation / runtime | Deploy creation / runtime |
|---|---|---|
| `DcaManager` | `0b7deba8ee7d29f8` / `02abad7a7e5c4d8b` | `ba2c45476304a0db` / `dbb750eb1a8c8236` |
| `OperationsAdmin` | `5ab2e234a2fd3718` / `ce92b4b8a77c5ef8` | `4ebd22aaa65387f8` / `a9cc1d4e4e95b996` |
| `IdleDocHandlerMoc` | `e564a69be1f0fc00` / `d0ef4415dff01b0d` | `a782875b3394ef95` / `797ad495531262df` |
| `IdleHandlerDex` | `c504205e3c902676` / `d9c15f6d02a5b143` | `e61944c34c8d8322` / `7f5676ac21f88577` |
| `LayerBankDocHandlerMoc` | `640773fa007b8184` / `8cfd19678ccb7d47` | `cde804dc5aa5d002` / `5904bfa8021857e7` |
| `LayerBankHandlerDex` | `86c8d49de8f23a15` / `ba17e54b99a7a445` | `43ecd6b29c3d7747` / `c081a67ed2b32490` |
| `SovrynDocHandlerMoc` | `4aa6de6bac4de105` / `b046f4da53fb077a` | `367f66c83c5493ca` / `f2eab14eeb890efb` |
| `SovrynHandlerDex` | `73eee2e4dcf22654` / `a74c98f7bc4c3598` | `9966f9460ea695d8` / `59b8ee908ac1def8` |
| `TropykusDocHandlerMoc` | `c3912d8be52bc294` / `ea83eecae3a1e619` | `718939a550f5e6cb` / `bc2c290892ef77b1` |
| `TropykusHandlerDex` | `ac01b274faad43bd` / `563dc586b229d175` | `283cf02331aca8f6` / `8ebeca9f9edd71b7` |

The comparison used this metadata removal for both `bytecode.object` and `deployedBytecode.object`:

```python
def strip_metadata(object_hex):
    raw = bytes.fromhex(object_hex.removeprefix("0x"))
    length = int.from_bytes(raw[-2:], "big")
    assert 0 < length < len(raw) - 2
    assert 0xa0 <= raw[-2-length] <= 0xbf
    return raw[:-length-2]

assert strip_metadata(base_object) == strip_metadata(branch_object)
```

### ABI and source comparison

Compared all 42 first-party artifact ABIs against `main` under each profile. 54 of 84 ABI comparisons match exactly. The other 30, fifteen artifacts under each profile, differ only in parameter names: `OperationsAdmin` names the outputs of `getHandler` (`handler`) and `areDepositsPaused` (`paused`), and `TokenHandler` and the handlers built on it name the `depositToken` and `withdrawToken` amount input `amount`, all matching their interfaces (owner-approved).
Tokenization that preserves string literals and excludes comments finds identical executable tokens in every changed Solidity file, except those renamed parameters and returns.
No third-party ABI, selector, type, event, error, indexed field, or declaration order changed.

### Formatting and reference checks

Passed: `git diff --check`, the NatSpec delimiter scan, and the removed-name scan.
Passed with Forge 1.9.0:

```sh
forge fmt --check src/interfaces/IDcaManager.sol src/interfaces/IDcaManagerAccessControl.sol \
  src/interfaces/ILendingHandler.sol src/interfaces/IOperationsAdmin.sol \
  src/interfaces/IPurchaseFees.sol src/interfaces/IPurchaseRbtc.sol \
  src/interfaces/IPurchaseUniswap.sol src/interfaces/ITokenHandler.sol
```

No local test lanes or forks apply to these comment-only changes.

## Review follow-up (2026-12-01)

- Removed the five repeated statements about calls permitted during a protected window. The activation comment describes availability once. Individual blocked-call notes remain caller restrictions.
- Centralized withdrawal mechanics on `ITokenHandler.withdrawToken` and interest mechanics on `ILendingHandler.withdrawInterest`. Manager functions refer to those rules; event comments define measured fields and coverage.
- Removed the token-base-unit rounding examples. The shared interfaces enforce no fixed payout-excess bound.
- Removed the batch-funding reference from withdrawal documentation and the repeated panic explanation from the deposit error.
- Removed `DcaManager._withdrawToken`'s redundant payout comment through the reviewed implementation dependency. The existing function description retains the requested-principal rule.
- Rebuilt the findings table with one row per changed comment block and sorted base locations. Kept all ten SHA-256 rows contiguous with their table header.

### Second review cleanup

Removed the repeated implementation comment instead of replacing it. Removed event sentences already covered by the payout functions and `TokenBalanceUpdated`. Rewrapped the creation limits as one paragraph. Event comments retain their measured field definitions and zero-value coverage.

### PR 207 audit follow-up

- Corrected the payout notices, the protected window's scope, and the creation cap.
- Defined the fee event inputs, zero-rBTC row results, and the share balance checks. Removed repeated rate and payout details and shortened the oracle setter descriptions.
- Changed local `@dev` blocks to plain `@inheritdoc` on five DcaManager entry points and on `TokenHandler.depositToken`. Compiler output now includes the interface details. The checked-subtraction comment in `TokenHandler` remains beside the code.
- Rebuilt the parent (`ad32df64`) and follow-up with `forge build src` under the default and `deploy` profiles. All 84 ABI and 40 stripped bytecode comparisons matched. Each profile also confirmed 14 inherited method descriptions across DcaManager, TokenHandler, and the eight handler leaves.

### Oracle and rate follow-up

- Restored the owner oracle caveat. The 95% minimum uses the configured feed's implied output. An oracle change can move the floor in one transaction without a price comparison.
- Clarified that top-ups check the amount at the current rate and that the lending quote enforces no rate ordering.
- Rebuilt the final source and `main` (`8cf01e68`) under both profiles. All 84 ABI and 40 stripped bytecode comparisons matched. Each profile confirmed the interface details in 25 compiled method descriptions, including the oracle caveat on all four Dex leaves.

### Hidden interface `@dev` scan

All six local `@dev` blocks removed above predate the Kann pin `a229ea3b` (added between 2026-08-28 and 2026-11-02), and each hid an interface `@dev` that existed at the pin.
A scan of compiled devdoc for every deployable contract against every first-party interface found three more: `OperationsAdmin.assignHandler` (hiding the owner's pre-assignment verification steps), `OperationsAdmin.setDepositsPaused`, and `setPurchasePathAllowed` on the four Dex leaves.
The `setDepositsPaused` design note and the `setPurchasePathAllowed` gas note are implementation-only, so they are `//` comments in the function bodies.
The `registerRoute` and `assignHandler` recovery notes are caller-facing, so they moved to `IOperationsAdmin`, and both implementations carry a plain `@inheritdoc`.
`OperationsAdmin.getHandler` and `areDepositsPaused` now name their returns (`handler`, `paused`) as the interface does, so the inherited `@return` compiles under its name instead of `_0`.
After the change, the check enumerates each deployable contract's ABI, so a function the implementation leaves undocumented is covered too. Under both profiles, 197 of the 198 functions an interface documents carry the interface's NatSpec in every tag (notice, dev, params, returns). The 198th is `DcaManager.i_operationsAdmin()`, a public immutable: it now uses `@inheritdoc` and receives the interface `@notice`, but the compiler emits no `@dev` for a public state variable, local or inherited. Its no-setter rationale therefore lives on `IDcaManager`, and `DcaManager`'s header states that the registry is fixed at deploy.
`AGENTS.md` **Contract header NatSpec** now states the rule per tag type: an implementation of an interface function carries a plain `@inheritdoc` and names its returns as the interface does.

### Contract header pass

Checked all 35 first-party contract and interface headers against `AGENTS.md` **Contract header NatSpec**: each has `@title`, `@author`, and a one-line `@notice`, uses the delimiter rule, and names no R-id. Interface and implementation `@notice` lines differ. No shared file names a token, lending protocol, or swap venue.

- Sibling leaves state the same facts the same way. All eight leaves now say `It has no pause or owner rescue path`, which only `IdleDocHandlerMoc` said before. `IdleDocHandlerMoc` now also states the MoC no-pool-slippage-floor fact its three MoC siblings carried.
- `SovrynHandler`, `SovrynDocHandlerMoc`, and `SovrynHandlerDex` are labeled test-only and excluded from production deployment, matching the Tropykus files and `README.md`.
- `DcaManager`'s `@dev` now covers its irreversible and owner-controlled surface: the fixed OperationsAdmin and the three owner settings, none of which moves user funds.
- `LendingHandler`'s `@notice` is a one-line label; the hook contract moved to its `@dev`. `PurchaseRbtc`'s `@notice` no longer repeats `IPurchaseRbtc`'s.
- `LendingHandler._exchangeRate` no longer names Compound: shared lending files state the generic rule.
- Five `@notice` labels that wrapped onto a second line now fit on one: `DcaManager`, `OperationsAdmin`, `IdleHandler`, `IUniswapV3SwapRouter`, and `LayerBankDocHandlerMoc`.
- Two one-line comments in `/** */` now use `///`: `PurchaseRbtc._creditFee` and the `StablecoinSource` constructor. No first-party `src` file has another.

Comments only: ABIs and stripped bytecode match the preceding head under both profiles.

### Boundary and naming follow-up

- `deleteDcaSchedule` no longer says interest stays claimable: the principal refund debits rounded-up shares and can consume some or all of it. Deletion makes no separate interest claim; accumulated rBTC and any remaining interest stay claimable by route.
- `MaxSchedulesPerTokenReached` fires at or above the cap; `TopUpDoesNotFundAnotherPurchase` allows a top-up that lands exactly on the next purchase boundary; `TokenIsNotLent` names the route check that interest, top-up, share-withdrawal, and quote calls share; `ZeroStablecoinReceived` names the burned shares.
- `TokenHandler` named the `depositToken` and `withdrawToken` amount input `depositAmount` and `withdrawalAmount`, so all eight leaves published the inherited `@param amount` under a name their ABI did not use. The implementation now uses `amount`. After the change, all 238 interface-matched function ABIs use the interface's parameter and return names.
- `AGENTS.md` **Contract header NatSpec** now requires implementations to name parameters and return values as the interface does.

Stripped bytecode matches the preceding head under both profiles; ABIs differ only in the renamed `depositToken` and `withdrawToken` inputs.
