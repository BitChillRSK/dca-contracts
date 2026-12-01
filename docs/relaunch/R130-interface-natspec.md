# R130 — First-party interface documentation after Kann fixes

Status: **implemented; open for review** · GitHub [#207](https://github.com/BitChillRSK/dca-contracts/pull/207) · Assigned: yes · Optional/further-review: no

Base: `main` at `8cf01e68` (PRs #198–#206 merged).

## Objective

Make the ten requested first-party interfaces describe the current implementation.
Correct NatSpec and comments. Preserve executable code, storage, and the ABI except for the
owner-approved names listed under **Out of scope**.

## Background

Kann reviewed 17 implementation files at `a229ea3b`; the interfaces hold most inherited NatSpec.
Review the current implementations, the source diff from that pin, R121–R129, and the audit remediation sections.
The findings table is [R130-INTERFACE-FINDINGS.md](./R130-INTERFACE-FINDINGS.md).

## Open product decisions

None remain. The owner approved the ABI name changes listed under **Out of scope**.

## Scope

- [x] Correct the findings table's interface comments against the current code.
- [x] Cover protected windows, reentrancy, measured lending payouts, clamp visibility, event fields, caller access, and rate assumptions.
- [x] Check every declared error and event for production use, accuracy, and renamed references.
- [x] Preserve accurate descriptions of the audit fixes.
- [x] Apply the owner-requested review cleanup: remove repeated availability and payout text, omit numeric rounding examples, and remove the redundant implementation comment.
- [x] Apply the follow-up audit of PR 207: clarify payouts, window restrictions, the schedule cap, and event fields. Verify that compiled contracts inherit caller-facing NatSpec.
- [x] Remove every remaining local `@dev` that hides an interface `@dev` under `@inheritdoc`, and state the rule in `AGENTS.md`.
- [x] Keep NatSpec on interfaces, generic shared descriptions, current facts, and the delimiter rule.
- [x] Prove runtime and creation bytecode identity against the base under both compiler profiles.

## Out of scope

- ABI changes, dead-declaration removal, behavior changes, implementation refactors, third-party ABI declarations, consumer code, broadcasts, and merges.
- Exception (owner-approved): implementation parameter and return names that differ from their interface are renamed to match. This changes ABI JSON names only; selectors, types, encoding, and stripped bytecode stay identical.
- `IUniswapV3SwapRouter` keeps its third-party ABI unchanged. `AGENTS.md` formats it as first-party code, so its header follows the first-party header rules.

## Files likely touched

- `src/interfaces/IDcaManager.sol`
- `src/interfaces/IDcaManagerAccessControl.sol`
- `src/interfaces/ILendingHandler.sol`
- `src/interfaces/IOperationsAdmin.sol`
- `src/interfaces/IPurchaseFees.sol`
- `src/interfaces/IPurchaseRbtc.sol`
- `src/interfaces/IPurchaseUniswap.sol`
- `src/interfaces/ITokenHandler.sol`
- `src/DcaManager.sol` — remove the inaccurate withdrawal comment and local `@dev` blocks that replace interface details.
- `src/TokenHandler.sol` — inherit deposit details and retain the arithmetic check explanation beside the subtraction.
- `src/OperationsAdmin.sol`, `src/PurchaseUniswap.sol` — remove local `@dev` blocks under `@inheritdoc`: caller-facing recovery notes move to `IOperationsAdmin`, implementation-only notes become `//` comments. Name the `getHandler` and `areDepositsPaused` returns as the interface does (owner-approved).
- `src/TokenHandler.sol` — name the `depositToken` and `withdrawToken` amount input `amount`, as `ITokenHandler` does (owner-approved).
- `AGENTS.md` — **Contract header NatSpec**: a local tag under `@inheritdoc` replaces the inherited ones of its type.
- Contract headers of `DcaManager`, `OperationsAdmin`, `LendingHandler`, `PurchaseRbtc`, `IdleHandler`, `StablecoinSource`, `IUniswapV3SwapRouter`, the eight handler leaves, and `SovrynHandler` — align them with `AGENTS.md` **Contract header NatSpec** (findings: **Contract header pass**).
- Review only: `src/interfaces/IStablecoinSource.sol`, `src/layerbank/ILayerBankHandler.sol`
- This spec, `docs/relaunch/R130-INTERFACE-FINDINGS.md`, `docs/relaunch/IMPLEMENTATION_ORDER.md`, `docs/relaunch/README.md`

## Required tests

- `forge build src` under the default profile, before and after the comment edits. A full baseline `forge build` also passed.
- `FOUNDRY_PROFILE=deploy forge build src` before and after the comment edits. Explicit `src` targeting excludes test helpers as well as tests.
- Compare metadata-stripped runtime and creation bytecode for every concrete first-party contract, including legacy leaves, under each profile.
- Compare ABI JSON for all first-party artifacts; verify non-comment Solidity tokens remain identical except the recorded parameter and return names.
- Run formatting and whitespace checks. No test lanes or forks apply to comment-only changes.

## Success criteria

- [x] All ten interfaces have a recorded review outcome and every finding has a correction.
- [x] All 120 error/event declarations have production uses; no unapproved ABI edit occurs.
- [x] Both builds pass and every deployable contract has identical stripped runtime and creation bytecode.
- [x] The PR uses the repository template and links this spec and its evidence.

## Reviewer checklist

- [ ] Changes match the assigned scope.
- [ ] Protocol invariants remain unchanged.
- [ ] Validation matches the comment-only tier in `AGENTS.md`.
- [ ] Files beyond the spec are identified in the PR.
- [ ] No unrelated changes or consumer issues.

## ABI / deploy / cutover impact

- ABI: selectors, types, encoding, errors, events, and indexed fields remain identical. `OperationsAdmin` names the outputs of `getHandler` (`handler`) and `areDepositsPaused` (`paused`), and `TokenHandler` and the handlers built on it name the `depositToken` and `withdrawToken` amount input `amount`, all matching their interfaces (owner-approved).
- Scripts: none.
- Cutover: none. `AGENTS.md` excludes NatSpec from consumer follow-up issues.
- If a declaration change becomes necessary, list consumer impact and obtain owner approval before changing it.

## Validation results

Both source builds passed. All 40 stripped bytecode comparisons passed. 54 of 84 ABI comparisons match exactly. The other 30, fifteen artifacts under each profile, differ only in parameter names: `OperationsAdmin` names the outputs of `getHandler` (`handler`) and `areDepositsPaused` (`paused`), and `TokenHandler` and the handlers built on it name the `depositToken` and `withdrawToken` amount input `amount`, all matching their interfaces (owner-approved).
Executable Solidity tokens remain identical except the recorded parameter and return names. Formatting, delimiters, and removed-name checks passed.
Per-contract hashes and commands are in [the findings report](./R130-INTERFACE-FINDINGS.md#validation).
