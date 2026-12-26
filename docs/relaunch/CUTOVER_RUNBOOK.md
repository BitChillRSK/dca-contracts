# Cutover runbook — relaunch (R73)

Human operator only. Agents must not `--broadcast`.

## Preconditions

1. Merge the full relaunch stack in order, freeze a release commit/tag, and make that exact revision
   the audit and deployment target.
2. Complete the independent security review against that revision; resolve or explicitly accept every
   finding before broadcast.
3. Approve the launch economic matrix and make `script/Constants.sol` match it: fee settings on every
   handler, per-token minimum purchase amounts, and the minimum purchase period. The current values
   are tabulated under **Launch configuration** in [`AUDIT_GUIDE.md`](../../AUDIT_GUIDE.md).
4. Deploy and Blockscout-verify a representative `FOUNDRY_PROFILE=deploy` (`via_ir = true`) artifact
   on Rootstock testnet. This is the outstanding R60 compiler/verifier proof. On that deployment,
   execute at least two guarded `DcaManager` user calls in separate transactions (for example
   `createDcaSchedule`, then `setPurchaseAmount` on the new schedule). The reentrancy guard is the
   first `TSTORE` in shipped bytecode ([R82](./R82-transient-reentrancy-guard.md)); the second call
   succeeding proves rskj executes it and clears the lock between transactions.
5. Green on the frozen revision:
   - `make check`
   - `make check-deploy`
   - `make fork-layerbank`
   - `make fork-dex-path` (Dex path allowlist)
6. Complete the R117 release gates in [the disposition register](./PASHOV_TRIAGE_DECISIONS.md#review-evidence-and-assigned-release-work).
   The release owner records completion at the frozen revision:
   - Complete all five dedicated consumer issues linked in [R117](./R117-pashov-mitigations.md#consumer-follow-up-status).
   - Implement the confirmed positive MoC quote policy for DOC and verify the bot controls the register
     assigns to the bot.
   - Verify the configured oracle implementation, bounded validity period, and positive-price rules.
     Record the wrapper, the underlying feed it reads and that feed's `getValidPricePeriodInBlocks()`.
     Verify the deployed MoC conversion, fee branches, and oracle assumptions used by DOC quotes.
   - After the corrected harness passes replay checks, run Medusa for at least four hours.
     Before release, complete a 24-hour Medusa campaign and an Echidna campaign on the frozen executable revision.
     Preserve commands, configurations, seeds, corpus, outputs, and coverage limits.
     Resolve every SHOULD-HOLD failure and record dispositions for EXPLORATORY failures.
     Campaign duration alone does not establish security.
   Static analysis remains triaged in [`R73-RELEASE_RECORD.md`](./R73-RELEASE_RECORD.md).
7. `RSK_MAINNET_RPC_URL`, Blockscout verifier URL, deployer keystore/Ledger ready.
8. `INITIAL_SWAPPER` = production bot EOA (non-zero).
9. Safe (`MAINNET_OWNER`) and fee collector (`MAINNET_FEE_COLLECTOR`) match `script/Constants.sol`.
   The collector must be able to call `DcaManager` and accept native rBTC with empty calldata. An
   EOA or a correctly configured Safe can; a receive-only contract cannot claim. Each purchase
   **credits** its accumulated rBTC on that handler; it withdraws through
   `DcaManager.withdrawAllAccumulatedRbtc`, one `(token, routeIndex)` pair per live handler (Dex
   unwraps WRBTC then pays native). A wallet that cannot receive native rBTC does not revert
   purchases; it cannot claim until it can receive, and `setFeeCollector` does not migrate
   already-credited balances. Sweep every live handler after deploy, then confirm each pair's
   accumulated balance is zero.

## Deploy

```bash
REAL_DEPLOYMENT=true \
LENDING_PROTOCOL=none \
INITIAL_SWAPPER=<bot-eoa> \
FOUNDRY_PROFILE=deploy \
forge script script/DeployFinal.s.sol:DeployFinal \
  --rpc-url $RSK_MAINNET_RPC_URL \
  --account <deployer-keystore> \
  --sender <deployer-address> \
  --broadcast --legacy --slow
```

- `--sender` must be the address of the `--account` keystore. `DeployFinal` makes `msg.sender` the
  owner of all eight contracts until the Safe accepts, and `--account` alone does not set `msg.sender`
  inside `run()`.
- `LENDING_PROTOCOL` must be set because the shared deploy base reads it with no fallback and rejects
  an unknown value. `DeployFinal` does not use it: it deploys all six handlers whatever the value.
- Always use `--slow` on Rootstock. It sends one transaction and waits for its receipt before it
  sends the next one.
- Do not add `--verify` to this command. Verify after the broadcast
  ([Verify on Blockscout](#verify-on-blockscout)).
- Simulate first: run the command without `--broadcast`. That runs the deployment against the live
  chain and prints the stack without sending anything.

`DeployFinal.run()` is **mainnet-only** (fail-closed incomplete map on testnet). For a
`via_ir` Rootstock **testnet** bytecode proof, use a representative component script under
`FOUNDRY_PROFILE=deploy` (see R60); that is not a substitute for this full-stack mainnet cutover.

### If the broadcast stops

On 2026-12-26, the first mainnet broadcast sent all transactions at once, without `--slow`. The
Rootstock node accepted nonces 0 to 15. It refused the other transactions with
`transaction nonce too high` (-32010). Anvil fork rehearsals do not show this behaviour.

1. Do not start a new deployment.
2. Do not change the commit or the profile. Keep the `broadcast/` and `cache/` directories.
3. Read the confirmed nonce: `cast nonce <deployer-address> --rpc-url $RSK_MAINNET_RPC_URL`.
4. Wait until the confirmed nonce is equal to the last accepted nonce + 1.
5. Run the same command again and add `--resume`. Make sure that `--slow` is in the command.

`--resume` sends the saved transactions in the same order and with the same nonces. Thus the contract
addresses do not change.

### Verify on Blockscout

Verify after the broadcast. During the broadcast, `--verify` failed on mainnet. First, Blockscout had
not indexed the contract yet (`Address is not a smart-contract`). Then, Blockscout refused the
requests (`Too many requests`). `--guess-constructor-args` also failed
(`Response result is unexpectedly empty`).

Blockscout limits requests to its Etherscan-compatible `/api/`. Without a key, the limit was about 10
requests in a window of about 24 minutes. Each retry and each status poll of forge counts. An API key
can raise the limit: pass it with `--etherscan-api-key`.

1. Wait until Blockscout shows each address as a contract.
2. Use the same commit that you deployed.
3. Run the commands below from the repository root. They verify one contract at a time, with the
   constructor arguments from the broadcast file. At the end, `verify_all` prints each address that
   failed and returns a non-zero status.

```bash
export FOUNDRY_PROFILE=deploy
forge build
RUN=broadcast/DeployFinal.s.sol/30/run-latest.json

# Prints the constructor arguments: the creation input minus the creation bytecode.
constructor_args() {  # $1 = contract address
  local query name input code
  query='.transactions[] | select(.transactionType == "CREATE"
    and (.contractAddress | ascii_downcase) == ($a | ascii_downcase))'
  name=$(jq -r --arg a "$1" "$query | .contractName" "$RUN")
  input=$(jq -r --arg a "$1" "$query | .transaction.input" "$RUN")
  code=$(jq -r .bytecode.object "out/$name.sol/$name.json") || return 1
  [ -n "$code" ] || return 1
  case "$input" in
    "$code"*) printf '%s' "${input#"$code"}" ;;
    *) echo "$name: bytecode mismatch. Check the commit and the profile." >&2; return 1 ;;
  esac
}

# One line per contract: <address> <path>:<ContractName>
verify_all() {
  local address contract args failed=""
  while read -r address contract; do
    if ! args=$(constructor_args "$address"); then
      failed="$failed $address"
      continue
    fi
    forge verify-contract "$address" "$contract" \
      --chain 30 --verifier blockscout --verifier-url https://rootstock.blockscout.com/api/ \
      --compiler-version 0.8.36 --constructor-args "$args" \
      --watch --retries 10 --delay 20 </dev/null || failed="$failed $address"
    sleep 75
  done <<'LIST'
<operations-admin> src/OperationsAdmin.sol:OperationsAdmin
<dca-manager> src/DcaManager.sol:DcaManager
<doc-idle> src/idle/IdleDocHandlerMoc.sol:IdleDocHandlerMoc
<doc-layerbank> src/layerbank/LayerBankDocHandlerMoc.sol:LayerBankDocHandlerMoc
<usdrif-idle> src/idle/IdleHandlerDex.sol:IdleHandlerDex
<usdrif-layerbank> src/layerbank/LayerBankHandlerDex.sol:LayerBankHandlerDex
<usdt0-idle> src/idle/IdleHandlerDex.sol:IdleHandlerDex
<usdt0-layerbank> src/layerbank/LayerBankHandlerDex.sol:LayerBankHandlerDex
LIST
  [ -z "$failed" ] || { echo "Verification failed:$failed" >&2; return 1; }
}
verify_all
```

#### If the rate limit blocks forge

Use the Blockscout v2 endpoint. It has a different and higher limit (the response header showed 180).

1. Set the address, the contract and the constructor arguments. `constructor_args` and `RUN` come
   from the commands above.

```bash
ADDRESS=<contract-address>
NAME=<ContractName>
SOURCE=<path>:$NAME
ARGS=$(constructor_args "$ADDRESS")
```

2. Write the standard JSON input and send it:

```bash
FOUNDRY_PROFILE=deploy forge verify-contract "$ADDRESS" "$SOURCE" \
  --chain 30 --compiler-version 0.8.36 --show-standard-json-input > standard-input.json

curl -X POST \
  "https://rootstock.blockscout.com/api/v2/smart-contracts/$ADDRESS/verification/via/standard-input" \
  -F "compiler_version=v0.8.36+commit.8a079791" \
  -F "contract_name=$NAME" \
  -F "files[0]=@standard-input.json;type=application/json" \
  -F "autodetect_constructor_args=false" \
  -F "constructor_args=$ARGS" \
  -F "license_type=none"
```

3. The response `Smart-contract verification started` does not show success. Read
   `https://rootstock.blockscout.com/api/v2/smart-contracts/$ADDRESS` and make sure that
   `is_fully_verified` is `true`.

## Ownership handoff

Foundry always broadcasts from an EOA (`--account` / `--ledger`). A Safe cannot sign that transaction.
Owner and fee-collector addresses live in `script/Constants.sol`:

| Network | Owner | Fee collector |
|---|---|---|
| Testnet | `TESTNET_OWNER` (the funded EOA that broadcasts) | same EOA |
| Mainnet | `MAINNET_OWNER` (the BitChill Safe) | `MAINNET_FEE_COLLECTOR` |

**Mainnet.** Broadcast from an EOA, not the Safe. The script constructs `OperationsAdmin`,
`DcaManager`, and every handler with the EOA as owner, so `registerRoute` and `assignHandler` succeed
in the same broadcast, and then calls `transferOwnership(MAINNET_OWNER)` on each. That only proposes.
The Safe sends `acceptOwnership()` to each contract. Until those accepts land, the deploying EOA can
still govern and can propose a different address if the Safe address was wrong.

On 2026-12-26, one Safe Transaction Builder batch accepted all eight contracts on mainnet. The batch
had 8 `acceptOwnership()` calls (value 0, data `0x79ba5097`). Sign it only once steps 2 through 4 of
[After broadcast](#after-broadcast) pass, including `pendingOwner()` being the Safe on all eight. Do step 6
after the batch executes.

**Testnet.** Broadcast from `TESTNET_OWNER`. The lane scripts revert before any `CREATE` if a
different key is used. That EOA owns every contract when the script ends and `pendingOwner` is zero,
so there is no `acceptOwnership`.

Later ownership changes (a new Safe, a recovered wallet) are the same two steps: the current owner
calls `transferOwnership(new)` and the incoming owner calls `acceptOwnership()`. `renounceOwnership`
always reverts.

## After broadcast

Before you run a check command, define each shell variable that the command uses. A new shell does not
keep the variables of the deployment shell.

1. Copy every address from the script log into the private ops sheet. Consumer issues get them only
   at step 7.
2. Verify `dcaManager.i_operationsAdmin()` equals the deployed `OperationsAdmin` address.
   Verify Sovryn route 2 remains unregistered and unassigned.
   Verify the alternate USDRIF → USDT → WRBTC path is not allowlisted on either USDRIF handler.
   Verify the primary USDRIF → USDT0 → WRBTC path remains active and allowlisted.
   Confirm the bot sends `quotedStablecoinIn` in token base units with each quoted `minRbtcOut`.
   For all six handlers, verify `handler.i_dcaManager()` equals that exact deployed `DcaManager`.
   Verify `handler.i_stablecoin()` equals the token assigned to its pair.
   Compare each handler's verified code and constructor arguments with the frozen release artifact.
   Verify each handler's venue addresses against the release configuration: the MoC proxy, the
   Uniswap router and WRBTC, the LayerBank aToken and Pool, and their implementations where they are
   proxies. A code-length or interface check cannot show that a compatible contract behaves correctly.
   A manager that merely returns the same registry does not establish canonical manager identity.
   Record the addresses and check results before Safe acceptance or consumer publication.
   Also read and record the following, because step 6 reads them again and compares:
   - the route classes (`getRouteClass`) for routes 0, 1 and 2 (route 2 stays unregistered), and
     `getHandler` for each token on those routes (route 2 stays unassigned), with `areDepositsPaused`
     for each assigned pair;
   - on each Dex handler, `getSwapPath()`, `isPurchasePathAllowed` for each allowlisted path,
     `getMocOracle()` and `getAmountOutMinimumPercent()`;
   - on each handler, `getFeeSettings()` and `getFeeCollector()`;
   - `isSwapper(INITIAL_SWAPPER)`;
   - on each of the eight contracts, `owner()` (the deploying EOA) and `pendingOwner()` (the Safe),
     so that the Safe never signs an accept for a proposal to a wrong address;
   - on `DcaManager`, `getTokenMinPurchaseAmount` for each token, `getMinPurchasePeriod()` and
     `getMaxSchedulesPerToken()`.
3. Confirm Dex `getSwapPath()` on each Dex handler matches the intended route (constructor
   already allowlisted it).
4. Confirm `isSwapper(INITIAL_SWAPPER)` and that `getTokenMinPurchaseAmount` for each token equals
   the approved launch value (precondition 3). Amounts are in each token's base units:

   | Token | Decimals | Minimum purchase (25 tokens) | Fee lower bound (250 tokens) |
   |---|---|---|---|
   | DOC | 18 | `25e18` | `250e18` |
   | USDRIF | 18 | `25e18` | `250e18` |
   | USDT0 | 6 | `25e6` | `250e6` |

   Check every encoded amount in a Safe transaction against this table before signing.
5. Only once steps 2 through 4 pass, including `pendingOwner()` being the Safe on all eight: from the Safe, `acceptOwnership()` on `OperationsAdmin`,
   `DcaManager`, and all six handlers.
6. Verify the result of the accepts. Until each accept landed, the deploying EOA was still owner and
   could change configuration, and nothing in steps 2 through 4 covers that window. It could also have
   added a swapper, and any swapper can switch the active Dex path to another allowlisted one
   (`INITIAL_SWAPPER` included). After all eight accepts:
   - On each of the eight contracts (`OperationsAdmin`, `DcaManager` and the six handlers), read
     `owner()` and `pendingOwner()`. `owner()` must be the Safe and `pendingOwner()` must be the zero
     address. `acceptOwnership()` emits `OwnershipTransferred`, which the event scan below does not
     list.
   - Choose one confirmed block for this step, after the last accept, and make every read and the event
     scan below at that block.
   - Read again every value recorded in step 2 except `owner()` and `pendingOwner()`, which change at
     the accepts and are checked above, and the links and identities that step 2 checks
     (`i_operationsAdmin()`, `i_dcaManager()`, `i_stablecoin()`), and compare each with the record made
     before acceptance.
   - Read the configuration events of all eight contracts, from deployment to the step 6 block. Point
     reads cannot show an addition that leaves the planned values unchanged: an extra swapper, an extra
     allowlisted path, or an extra route or handler. The events are `OperationsAdmin__RouteRegistered`,
     `OperationsAdmin__HandlerAssigned`, `OperationsAdmin__SwapperAdded`,
     `OperationsAdmin__SwapperRevoked`, `OperationsAdmin__DepositsPauseSet`,
     `PurchaseUniswap__NewPathSet`, `PurchaseUniswap__PurchasePathAllowedSet`,
     `PurchaseUniswap__AmountOutMinimumPercentSet`, `PurchaseUniswap__OracleSet`,
     `PurchaseFees__MinFeeRateSet`, `PurchaseFees__MaxFeeRateSet`,
     `PurchaseFees__PurchaseLowerBoundSet`, `PurchaseFees__FeeCollectorAddressSet`,
     `DcaManager__MinPurchasePeriodSet`, `DcaManager__MaxSchedulesPerTokenSet`,
     `DcaManager__TokenMinPurchaseAmountSet` and `OwnershipTransferStarted`. Every one must come from
     the deploy script, with its planned arguments, and there must be no other.
   - The scan window ends at the step 6 block, so it also covers anything sent between the last accept
     and the reads. Any difference from the step 2 record, any event that the
     deploy script did not emit with its planned arguments, or an `owner()` or `pendingOwner()` that is
     not as above, means stop: do not publish addresses and do not enable the keeper. Follow
     **Abort / rollback**. The step 2 record is taken after the script has run. If every scanned event
     came from the script, the state at the step 6 block should match the record, so this step should
     normally pass.
7. Publish addresses to the consumer issues and to `front-end`, `swapper-bot`, `data-api`, `bitchill-monitoring`,
   `metrics-dashboard`, and add them to [`ADDRESSES.md`](../../ADDRESSES.md).
8. Enable bot ticks only after a successful dry-run simulation against the new stack.

## Abort / rollback

Immutable contracts: do not “patch.” Abort before Safe accept if verification or wiring is wrong
(deployer EOA still owns until accept). Never overwrite an existing route index or rescue funds as owner.
The deploy script assigns routes before it proposes the Safe, so the contracts accept deposits from
then on. Every abort, before or after the accepts, ends with **Leaving an abandoned stack** below.

**A failure at step 6.** Nothing is published yet. The contracts are public on-chain, though, and an
assigned route accepts deposits from the moment it is assigned, so someone may already have created a
schedule. A failure at this step is one of:
a wrong `owner()` or `pendingOwner()`, an event in the scan that the deploy script did not emit with its
planned arguments, a value that differs from the step 2 record, or a wrong immutable value
(for example `DcaManager.i_operationsAdmin`, a handler's `i_dcaManager` or `i_stablecoin`, or a
handler's venue addresses: the router, WRBTC, the MoC proxy, the LayerBank aToken and Pool). Steps 2
through 4 check the immutable values before the accepts, so that last case should never reach step 6.

- **A missing accept.** With a clean scan, the Safe may simply not have accepted on some contract:
  `owner()` is still the deploying EOA there and `pendingOwner()` is the Safe. The Safe calls
  `acceptOwnership()` on those contracts. Repeat step 6 at a new block after those accepts.
- **A proposal by the Safe after its last accept.** `pendingOwner()` can also be non-zero because the
  Safe itself proposed a new owner after its last accept, and the scan shows that proposal as the only
  unexpected event. The Safe cancels with
  `transferOwnership(address(0))`, which `Ownable2Step` allows, and the team finds out why the Safe made
  the proposal. Record both Safe transactions with their hashes. Repeat step 6 at a new block after the
  cancellation: the Safe's proposal and its cancellation are the only events allowed beyond the
  script's. The deploying EOA sends nothing in either
  case.
- **Anything else: abandon the whole deployment, all eight contracts.** Do not publish or use the old
  addresses. Run **Deploy** again, then **After broadcast** from step 1. This includes, while the deploying EOA is
  still owner, a `pendingOwner()` that is anything other than the Safe, and every other case that would need
  `transferOwnership` from the deploying EOA: with a clean scan it cannot occur, because it needs an
  `OwnershipTransferStarted` event outside the plan. A correction would leave the unexpected event in
  the history, and some changes cannot be undone: a handler assignment is add-only, a registered route
  cannot be removed, and constructor values cannot change. A redeploy at this point costs gas and Safe
  signatures only, plus the notice below if someone has deposited. Then follow **Leaving an abandoned stack**.
- **For each unexpected event, identify its caller** before anything else: the `msg.sender` of the
  call that emitted it, from the decoded call trace (for a Safe transaction, the Safe's execution).
  The transaction's sender is not enough: a Safe signer's EOA submits a Safe transaction, but the
  contract sees the Safe as its caller. Then:
  - the deploying EOA: it acted outside the script. Stop using that key and deploy with a new one;
  - the swapper key (`INITIAL_SWAPPER`), which can switch the active Dex path: the keeper is not running
    at step 6, so any call from that key is outside the plan. Replace the key before the new
    deployment, by setting a new `INITIAL_SWAPPER` (**Preconditions**, item 8);
  - the Safe, which owns each contract from its own accept onwards and can emit configuration events on
    the contracts it has already accepted: it was a Safe transaction outside the release plan, so find
    out why before going on;
  - any other caller: an access-control fault. Stop and investigate before deploying again.

**Leaving an abandoned stack.** Stop new deposits first, then count. The owner of `OperationsAdmin`
acts: the deploying EOA until the Safe accepts it, the Safe afterwards. If the deploying key acted
outside the script and the Safe is the pending owner of `OperationsAdmin`, the Safe accepts it first
and acts instead. `OperationsAdmin` can check a known route or swapper but cannot list them, and an
early abort has no step 6 scan, so first scan `OperationsAdmin__HandlerAssigned`,
`OperationsAdmin__SwapperAdded` and `OperationsAdmin__SwapperRevoked` from deployment to a recent
block. Pause deposits on every pair assigned in that scan (`setDepositsPaused`) and revoke every swapper
it shows as still added (`revokeSwapper`, `INITIAL_SWAPPER` included), so that no one can run
purchases or hold the protected window open: a swapper can reopen the window and so block most
withdrawals. Both setters revert on a pair already paused or a swapper already revoked, which would
roll back a whole Safe batch, so build the batch from `areDepositsPaused` and `isSwapper` and leave out
what is already done. Confirm each pause with `areDepositsPaused` and each revocation with
`isSwapper`, then scan the same three events again from that block to a block after the pauses and
revocations, and repeat for anything new. Then read `getSchedulesCreatedCount()` on the old `DcaManager` and the
`DcaManager__DcaScheduleCreated` events up to a block after the pauses. If the count is not zero, list
the depositors and announce on the project's channels that the addresses were never in service and
that those schedules should be withdrawn. Do not enable the keeper on the old stack. Withdrawals stay
open: no owner function blocks a withdrawal or moves a user's funds. Revoking a swapper does not end a
protected window it already opened, so, once the revocations are confirmed, read
`getUserMutationsAllowedFromBlock()` and, if that block is still ahead, wait for it before the
announcement (at most five blocks). If no trusted key can own `OperationsAdmin` (the deploying key is
suspect and the Safe is not its pending owner), check the count and announce at once, without waiting
for a pause.

**After publication.** Once the addresses are published (step 7), a redeploy is no longer free.
A wrong setting is corrected by the Safe through the normal setters (for example `setFeeRateParams`,
`setFeeCollector`, `setAmountOutMinimumPercent`, `setMocOracle`, `setPurchasePath`,
`setPurchasePathAllowed`, `addSwapper` and `revokeSwapper`, and the `DcaManager` minimum and cap
setters). A fault in one handler is recovered with a new route index and a new handler,
`setDepositsPaused` on the faulty pair so that nothing new enters it, and user exit and re-entry
(R13). That path applies to a handler-level fault only. A fault in `DcaManager` or `OperationsAdmin`
cannot be fixed with a new route, because every route would still use the faulty contract. It needs a
new deployment of the stack, and users exit the old one and re-enter the new one.

## Adding a handler after cutover

Handler assignment is add-only, so a handler is added only for a new token or a new route index.

No script in this repository adds a handler to the cutover stack. `DeployFinal` already assigns every
pair the add-on scripts target. On mainnet `DeployUsdrifHandler` also takes its `OperationsAdmin` and
`DcaManager` from addresses fixed in `script/UsdrifHelperConfig.s.sol`, not from the `DeployFinal`
output. A new handler needs its own script, written against the addresses `DeployFinal` logged.

That script should do what the add-on scripts do: refuse to run while `pendingOwner` is set on
`OperationsAdmin` or `DcaManager`, and construct the handler with `operationsAdmin.owner()`, the Safe,
as its owner. The deploying EOA is not the owner of `OperationsAdmin`, so the script can deploy the
handler and nothing more. A Dex handler's constructor allowlists its initial path. The handler stays
unreachable until the Safe, in this order:

**Caution:** The registry checks affiliation only. A matching registry getter does not prove canonical manager identity.

1. Verifies the deployed handler against the frozen release artifact and constructor arguments.
   Reads `handler.i_dcaManager()` and checks equality with the exact published `DcaManager` address.
   Reads `handler.i_stablecoin()` and checks equality with the intended token.
   Reads `dcaManager.i_operationsAdmin()` and checks equality with the published registry.
   Confirms the handler owner is the Safe and no ownership transfer is pending.
   Records these checks before approving any permanent assignment.
2. Calls `operationsAdmin.registerRoute(index, lends)` only if `getRouteClass(index)` is still
   `Unregistered`. A second registration reverts `RouteAlreadyRegistered`.
3. For a Dex handler, reads `handler.getSwapPath()` and verifies it matches the intended stablecoin,
   intermediate pools, and WRBTC. This is the human checkpoint before assignment.
4. Calls `dcaManager.setTokenMinPurchaseAmount(token, min)` in the token's own decimals if the token
   has no minimum yet. There is no protocol-wide default, and `createDcaSchedule` reverts
   `TokenMinPurchaseAmountNotSet` without it.
5. Calls `operationsAdmin.assignHandler(token, index, handler)` last, so the token is never routable
   while creation still reverts.

## Compromised swapper

Revoke the swapper key in a Safe transaction of its own, before any path call. A still-allowlisted
compromised key can front-run a path call and make it revert: re-activating a path makes
`setPurchasePathAllowed(..., false)` on it revert, and activating the preferred path first makes
`setPurchasePath` to it revert as unchanged. A `revokeSwapper` batched with either call reverts with
it. The order is:

1. `operationsAdmin.revokeSwapper(key)`, alone. Confirm `operationsAdmin.isSwapper(key)` returns
   false before continuing.
2. If the active path on a Dex handler is not the preferred one, the handler owner or a remaining
   swapper calls `setPurchasePath` with the preferred allowlisted path. Read the active path after
   step 1.
3. The handler owner revokes obsolete paths with `setPurchasePathAllowed(..., false)`.

Revoking the swapper does not by itself change which path a handler uses. The worst case while the
key is live is stated under **Authority and trust boundaries** in
[`AUDIT_GUIDE.md`](../../AUDIT_GUIDE.md).

## Stablecoin issuer action against a handler

If the issuer of a stablecoin blocks a handler or removes its balance (see **External assumptions** in
[`AUDIT_GUIDE.md`](../../AUDIT_GUIDE.md)):

1. `operationsAdmin.setDepositsPaused(token, routeIndex, true)` on the affected pair, so new deposits
   do not pay for the shortfall. Deposits made before the pause remain exposed.
2. Once the shortfall is confirmed, stop the bot's purchases on the pair. A purchase spends the
   remaining cash at the schedule's full amount, so it moves the loss onto the schedules bought or
   withdrawn later, as a withdrawal does. Stopping purchases adds no restriction on withdrawals and
   does not change how they share the loss; a withdrawal can still fail once the cash runs out or
   while the issuer blocks the handler's transfers. The bot has no per-pair exclusion yet; until it
   does, disable the job that runs every pair and run each unaffected pair with `TARGET_HANDLER`, one
   job at a time. Jobs that share the swapper wallet must not overlap, or they can pick the same
   nonce.
3. Keep deposits paused and purchases stopped until the handler again holds the principal of every
   schedule on the pair and any issuer block on the handler is lifted.
4. If the handler cannot be made whole, leave the pair paused. New deposits go to a new route
   (**Adding a handler after cutover**).

## Fee collector rotation

`setFeeCollector` redirects future fee credits only. rBTC already credited stays with the previous
collector address on each handler, and only that address can withdraw it. Before rotating, have the
current collector call `DcaManager.withdrawAllAccumulatedRbtc` with one pair per live token × route.
Confirm each named pair's accumulated balance is zero before `setFeeCollector`: a wrong index
succeeds and pays nothing. Then call `setFeeCollector` on every handler. If the rotation answers a lost or compromised collector key, the
balance already credited to it cannot be redirected; rotate at once to stop further credits.

## Ops history note

Standing `redeemDocRequest` queue entries on **pre-relaunch** MoC handlers: checked and closed
2026-09-07 (no stranded DOC / no unexpected settlement observed across ~2 years of that call
pattern). Relaunch handlers do not call `redeemDocRequest`.
