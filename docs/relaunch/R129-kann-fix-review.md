# R129 — Kann fix-review follow-ups

Status: **implemented; [PR #206](https://github.com/BitChillRSK/dca-contracts/pull/206) open** · Assigned: yes (2026-12-01) · Optional/further-review: no

Base: `main` at `93d1faf7`.

## Objective

Answer the findings that Kann's fix review raised against the merged follow-ups: [#27](https://github.com/Kann-Audits/BitChill-Audit/issues/27), [#28](https://github.com/Kann-Audits/BitChill-Audit/issues/28) and the stale notice noted on [#22](https://github.com/Kann-Audits/BitChill-Audit/issues/22). Documentation and NatSpec only. Metadata-stripped runtime and creation code stay unchanged.

## Background

- #27: R123 (#200) made `setPurchasePath` revert when the path is already active. A swapper can also call `setPurchasePath`, so a live compromised key can activate the preferred path before the Safe's recovery batch lands. The owner's `setPurchasePath` then reverts as unchanged, and so does a `revokeSwapper` batched with it. Without the path switch, the batch hits the older `CannotRevokeActivePurchasePath` race instead. `revokeSwapper` sent on its own cannot be reverted by the key. The runbook gives the order but does not say to send the revocation separately.
- #28: R122 (#199) forfeits a one-share remainder in `withdrawShares`. The `_protocolTransferShares` `@dev` in `LendingHandler` still says the user is debited exactly the measured delta.
- #22 note: R126 (#203) removed the safety check. The `IPurchaseUniswap` notice still lists a "slippage band".

## Open product decisions

**none.** The owner chose the runbook fix for #27 on 2026-12-01: the no-op check on `setPurchasePath` stays, so the unchanged-value rule from #12 holds for every setter.

## Scope

| Item | File | Change |
|---|---|---|
| #27 | `docs/relaunch/CUTOVER_RUNBOOK.md` § Compromised swapper | Send `revokeSwapper` as a Safe transaction of its own and wait for it to land. Say which path calls the key can make revert. Read the active path after the revocation |
| #27 | `AUDIT_GUIDE.md`, worst case for a swapper key | One sentence: the revocation goes in its own transaction, with a link to the runbook |
| #28 | `src/LendingHandler.sol`, `_protocolTransferShares` `@dev` | The base debits the measured delta and forfeits a one-share remainder |
| #22 note | `src/interfaces/IPurchaseUniswap.sol` `@notice` | "oracle floor" in place of "slippage band" |

## Out of scope

- Any change to `setPurchasePath`. #27's alternative fix, an owner re-send that returns without writing, is declined.
- The fix-review notes on #3 (bot policy on an idle pair short of cash) and #4 (any account can fill the supply cap). Neither asks for a contract change; the replies there decide whether they need documentation.

## Validation

- `forge build` under the default and `deploy` profiles.
- Metadata-stripped runtime and creation code of every deployable contract are byte-identical to `main` on both profiles (the [R85](./R85-natspec-delimiter.md) method).
