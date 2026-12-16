# R133 — Reject a payout that debits the handler by any other amount

Status: **implemented** · GitHub [#216](https://github.com/BitChillRSK/dca-contracts/pull/216) · Assigned: yes (2026-12-16) · Optional/further-review: no

Decided 2026-12-16. Counterpart of [R41](./R41-reject-fot-deposits.md): R41 made the deposit side fail closed when the handler receives anything but the requested amount; this makes the payout side fail closed when the handler is debited anything but the amount it sent.

## Objective

`TokenHandler._withdrawToken` measures the handler's balance around `safeTransfer(user, amount)` and now reverts `TokenHandler__WithdrawAmountMismatch(requested, withdrawn)` unless the fall equals the amount sent. A balance that rises across the transfer reverts in the checked subtraction, as a falling balance does on the deposit side.

## Background

An idle handler pays withdrawals from pooled stablecoin that backs every schedule on the route, and `DcaManager` retires a schedule's liability by the requested amount, ignoring the handler's return. [R41](./R41-reject-fot-deposits.md) and [R21](./R21-fee-on-transfer-deposits.md) deliberately left the payout unchecked because the only check then available was recipient-side (`balanceOf(user)`), which would brick withdrawals to recipients whose balance does not rise in the same call. The handler's own balance, which invariant 1 already says to measure, is a different quantity and needs no recipient-side measurement.

DOC, USDRIF and USDT0 are upgradeable tokens. If one were upgraded to debit the *sender* more than it transfers (a surcharge on the sender), a withdrawal would take more pooled backing than the liability it retires, at other users' expense. `withdrawToken` already measured the fall and returned it, but nothing compared it with what was sent.

## Open product decisions

**none.** Defence in depth for token classes the protocol does not support (AGENTS.md invariant 1).

## Scope

- [x] `TokenHandler._withdrawToken` reverts `TokenHandler__WithdrawAmountMismatch(uint256 requested, uint256 withdrawn)` unless `balanceBefore - balanceAfter == withdrawalAmount`. The error is declared in `ITokenHandler` next to `TokenHandler__DepositAmountMismatch`.
- [x] A balance that rises across the transfer reverts too, through the checked subtraction (Panic `0x11`), not through the new error. This mirrors the deposit side, where a falling balance panics in `balanceAfter - balanceBefore` and is deliberately not folded into the mismatch error ([R41](./R41-reject-fot-deposits.md)): a rising balance during a payout means the token credited the handler, which is an invariant break rather than a mismatch amount. A balance that falls by less than the amount sent reverts with the new error.
- [x] `TokenHandler__TokenWithdrawn` is emitted only after the check, so it always reports the amount sent.
- [x] NatSpec: `ITokenHandler.withdrawToken` and `TokenHandler__TokenWithdrawn` say the transfer must debit exactly what it sends. A lending handler still pays measured redemption proceeds, which can differ from the request through rounding, fees or realised loss. `IdleHandler`'s header, `AUDIT_GUIDE.md`, `PROPERTIES.md` (SP-08) and `src/idle/README.md` carry the same fact.
- [x] Tests: `test/unit/OutboundBalanceMismatchTest.t.sol` with `test/mocks/MockSenderDebitStablecoin.sol` (a token that surcharges or rebates one chosen sender on `transfer`).

## Lending handlers and the other outbound transfers

`LendingHandler._withdrawToken` redeems shares into cash on the handler and then calls `super._withdrawToken(user, redeemedAmount)`. The transfer amount is the redeemed amount, so for a standard token the fall equals it and the check passes. A lending handler holds no pooled stablecoin for its users (their backing is the receipt shares at the lending market), so a surcharge there could only draw on the redeemed cash, which the transfer already needs, or on unbooked stray cash (SP-04). The check still applies and is tested, because it costs nothing on that path and the subclass shares one implementation.

`LendingHandler.withdrawInterest` also transfers redeemed cash to the user. It is **not** given the check: it pays exactly the cash its own redemption produced, the handler holds no pooled stablecoin that backs anyone's schedule, and a surcharge could take only unbooked stray cash or revert for lack of balance. There is no path by which it reduces another user's backing, so the extra bytecode on every lending handler buys nothing. `topUpFromInterest` moves no tokens (it credits a schedule from accrued interest). `withdrawShares` transfers receipt shares, not stablecoin, and is already bounded by the measured share-decrease rule (invariant 11). Purchases spend stablecoin through `PurchaseRbtc`, which already requires the fall to equal the retrieved gross (invariant 12). No stablecoin goes to the fee collector: fees are taken in rBTC.

## Liveness

Failing closed has a cost, accepted here. If a listed token began to debit the sender more than it
sends, every principal payout with a positive amount would revert for as long as that lasted:
`withdrawToken`, the principal half of `withdrawTokenAndInterest`, and `deleteDcaSchedule`. Idle
handlers have no owner rescue and no in-kind exit, so idle principal would stay where it is until the
token behaved again. Purchases still spend it where the venue does not use `transfer`: the MoC route
burns DOC through `redeemFreeDoc`; a Dex route stops too if `transferFrom` carries the same surcharge
(invariant 12). Lending users can still leave in kind with `withdrawLendingShares`. rBTC withdrawals
are unaffected.

The alternative is worse: an unchecked payout would let the first users to withdraw take the backing
of those who withdraw later. A 1:1 token (DOC, USDRIF, USDT0 today) never reaches this path. Rounding
or rebasing tokens are not supported, and would block idle withdrawals the same way. This reverses, for
the sender side only, the aim stated in [R21](./R21-fee-on-transfer-deposits.md) that a fee should not
freeze withdrawals; a fee taken from the recipient still passes.

## Out of scope

- [ ] Recipient-side measurement. A fee taken from the *recipient* leaves the handler debited by exactly the amount sent, so such a withdrawal still succeeds and still reduces the schedule by the requested amount (R20, R21, R41).
- [ ] Changing what `DcaManager` debits or what `deleteDcaSchedule` reports.
- [ ] Supporting fee-on-transfer or rebasing tokens.

## Files touched

`src/TokenHandler.sol`, `src/interfaces/ITokenHandler.sol`, `src/idle/IdleHandler.sol` (header NatSpec), `test/unit/OutboundBalanceMismatchTest.t.sol`, `test/mocks/MockSenderDebitStablecoin.sol`, and the documents named under **Scope**, plus a pointer from [R21](./R21-fee-on-transfer-deposits.md) and [R41](./R41-reject-fot-deposits.md).

## Required tests

- A surcharge on the sender reverts `TokenHandler__WithdrawAmountMismatch(requested, requested + surcharge)` on `withdrawToken` (explicit amount and `type(uint256).max`) and on `deleteDcaSchedule`, on an idle handler and on a lending handler, with the schedule, shares and pooled cash unchanged (on an idle handler, another user's schedule too; a lending handler holds no pooled cash for others).
- A rebate that makes the balance rise reverts with Panic `0x11`; a rebate that makes it fall by less than the amount sent reverts the new error.
- A 1:1 token still withdraws and deletes unchanged on both handler kinds; the existing recipient-fee tests in `FeeOnTransferDepositTest` still pass.

## Success criteria

- [x] A payout that debits the handler by any amount other than the amount sent reverts.
- [x] 1:1 withdrawals and deletions, and recipient-side-fee withdrawals, are unchanged.
- [x] No open product decisions.

## Reviewer checklist

- [ ] Matches **Scope**; nothing from **Out of scope**.
- [ ] Invariant 1 still holds: the payout is measured on the handler, never on the recipient.
- [ ] Tests in the PR match **Required tests**.
- [ ] No unrelated refactors.

## ABI / deploy / cutover impact

- ABI: new error `TokenHandler__WithdrawAmountMismatch(uint256,uint256)`. No selector change.
- Runtime size: under the default profile every `TokenHandler` subclass grows by 42 bytes (the smallest margin is `LayerBankHandlerDex` at 7,446 bytes). Under the deploy profile the growth is 8 to 36 bytes: `IdleDocHandlerMoc` 5,394 to 5,402, `IdleHandlerDex` 9,880 to 9,903, the LayerBank, Sovryn and Tropykus Moc and Dex leaves +36 (largest `LayerBankHandlerDex`, 13,777 to 13,813). `DcaManager` is unchanged.
- Gas: about +18 to +23 per withdrawal under the default profile (one balance comparison).
- Scripts: none.
- Cutover: none for the UI or bot, since listed tokens are 1:1. Monitoring that decodes custom errors should add the new error to its ABI.
