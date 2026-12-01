# R129 — Kann fix-review follow-ups

Status: **implemented; [PR #206](https://github.com/BitChillRSK/dca-contracts/pull/206) open** · Assigned: yes (2026-12-01) · Optional/further-review: no

Base: `main` at `93d1faf7`.

## Objective

Answer the findings that Kann's fix review raised against the merged follow-ups: [#27](https://github.com/Kann-Audits/BitChill-Audit/issues/27), [#28](https://github.com/Kann-Audits/BitChill-Audit/issues/28), the stale notice noted on [#22](https://github.com/Kann-Audits/BitChill-Audit/issues/22), and the review notes on [#3](https://github.com/Kann-Audits/BitChill-Audit/issues/3) and [#4](https://github.com/Kann-Audits/BitChill-Audit/issues/4). Documentation and NatSpec only. Metadata-stripped runtime and creation code stay unchanged.

## Background

- #27: R123 (#200) made `setPurchasePath` revert when the path is already active. A swapper can also call `setPurchasePath`, so a live compromised key can activate the preferred path before the Safe's recovery batch lands. The owner's `setPurchasePath` then reverts as unchanged, and so does a `revokeSwapper` batched with it. Without the path switch, the batch hits the older `CannotRevokeActivePurchasePath` race instead. `revokeSwapper` sent on its own cannot be reverted by the key. The runbook gives the order but does not say to send the revocation separately.
- #28: R122 (#199) forfeits a one-share remainder in `withdrawShares`. The `_protocolTransferShares` `@dev` in `LendingHandler` still says the user is debited exactly the measured delta.
- #22 note: R126 (#203) removed the safety check. The `IPurchaseUniswap` notice still lists a "slippage band".
- #3 note: after an issuer removes cash from an idle handler, the runbook pauses deposits but does not say whether the bot keeps buying on the pair. Each purchase spends the remaining cash at the schedule's full amount, which moves the loss onto later schedules as a withdrawal does.
- #4 note: the guide says a lending market can refuse a deposit over its supply cap, but not that any supplier can fill that cap.

## Open product decisions

**none.**

- R129 uses the runbook fix for #27. `setPurchasePath` keeps the unchanged-value check added for #12, like the other setters #12 covered.
- Owner decision, 2026-12-01 (#3): once an issuer shortfall on a pair is confirmed, the bot stops buying on that pair until the handler is whole again.

## Scope

| Item | File | Change |
|---|---|---|
| #27 | `docs/relaunch/CUTOVER_RUNBOOK.md` § Compromised swapper | Send `revokeSwapper` as a Safe transaction of its own and confirm `isSwapper(key)` is false before continuing. Say which path calls the key can make revert. Read the active path after the revocation |
| #27 | `AUDIT_GUIDE.md`, worst case for a swapper key | Revocation stops the key opening further windows; an open window expires at its unlock block. The revocation goes in its own transaction, with a link to the runbook |
| #3 note | `docs/relaunch/CUTOVER_RUNBOOK.md` § Stablecoin issuer action | New step: once the shortfall is confirmed, stop the bot's purchases on the pair; this adds no restriction on withdrawals. Resume only when the handler is whole and any issuer block is lifted. Interim: disable the all-pairs job and run each unaffected pair with `TARGET_HANDLER`, one job at a time, until [swapper-bot#33](https://github.com/BitChillRSK/swapper-bot/issues/33) adds a pair exclusion |
| #4 note | `AUDIT_GUIDE.md`, External assumptions | Any supplier, inside or outside BitChill, can fill a reserve's supply cap |
| #28 | `src/LendingHandler.sol`, `_protocolTransferShares` `@dev` | The base debits the measured delta and forfeits a one-share remainder |
| #22 note | `src/interfaces/IPurchaseUniswap.sol` `@notice` | "oracle floor" in place of "slippage band" |

## Out of scope

- Any change to `setPurchasePath`. #27's alternative fix, an owner re-send that returns without writing, is declined.
- The bot's pair exclusion itself ([swapper-bot#33](https://github.com/BitChillRSK/swapper-bot/issues/33)).

## Validation

- `forge build` under the default and `deploy` profiles.
- Metadata-stripped runtime and creation code of every deployable contract are byte-identical to `main` on both profiles (the [R85](./R85-natspec-delimiter.md) method).
