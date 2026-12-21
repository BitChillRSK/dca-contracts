# Kontrol proofs: protected purchase window and per-user isolation

Symbolic proofs, with [Kontrol](https://github.com/runtimeverification/kontrol) 1.0.255, of two promises of
`DcaManager`:

- **The protected purchase window** (`DcaManager.sol:18-20, 80-84, 353-364, 505-510`). Once the swapper opens it at
  block N, the user actions that could invalidate a refreshed batch are refused until block N+5, and nothing a user
  can still do inside the window stops the batch.
- **Per-user isolation** (`AUDIT_GUIDE.md:147`, "Principal cannot leave to anyone but its owner"). No user-callable
  function lets one user change another user's position.

A fuzz test samples inputs. A Kontrol proof covers every caller, every argument and every block in its range, so it
also covers the one caller-and-id pair a sampler can miss. Every proof is an ordinary Forge test too, so the same
bodies run as fuzz tests in `make check` and CI.

## Files

| File | Contents |
|---|---|
| `KontrolBase.sol` | The start state, built only through real entry points. One DOC token on an idle route (0) and a LayerBank route (1). ALICE and BOB each have one schedule on each route (ids 1 and 2 are ALICE's, 3 and 4 are BOB's). Each route has run one batch. Then LayerBank interest accrues and two days pass, so every schedule is due again. The window is not active. |
| `WindowProofs.t.sol` | K1a: 10 proofs |
| `CaseProofs.t.sol` | K1b, K1c and K2: 20 proofs |
| `negative-controls.diff` | Three deliberate bugs in `src/DcaManager.sol` that show the proofs can fail. Control only; never merge it into `src/`. |

## What each group claims

**K1a: guarded calls are refused inside the window.** The window opens at block N. Then, for any caller, any arguments
and any block N+k with k < 5, each of the eight guarded calls reverts with `UserMutationsLocked(N + 5)`:
`setPurchaseAmount`, `setPurchasePeriod`, `setSchedulePaused`, `deleteDcaSchedule`, `withdrawToken`,
`withdrawTokenAndInterest`, `withdrawAllAccumulatedInterest` and `withdrawLendingShares`.
- Opening the window again inside it reverts with `ProtectedPurchaseWindowStillActive(N + 5)` and leaves the end
  block unchanged.
- At every block N+5+j (j < 2^64), ALICE's `setSchedulePaused` succeeds and is stored.

**K1b: the four unguarded calls cannot invalidate a batch.** Take `createDcaSchedule`, `depositToken`,
`topUpFromInterest` or `withdrawAllAccumulatedRbtc`, called by anyone with any arguments. Either the call reverts, or
it leaves intact everything the purchase reads:
- every existing schedule keeps its owner, amount, period, paused flag, cadence anchor and route;
- no schedule's balance falls, and each user's id list keeps its ids in place;
- no user's LayerBank booked shares fall, and the window's end block is unchanged.

**K1c: a due batch survives any single unguarded call inside the window.** Open the window at N and move to N+k
(k < 5). Then make one unguarded call, by anyone and with any arguments, whether it succeeds or reverts. Both due
batches must still succeed in the same window: idle ids 1 and 3, and lending ids 2 and 4.

**K2: one user cannot change another user's position.** This covers each of the 12 user-callable functions, with any
caller other than BOB and any arguments. Either the call reverts, or all of the following hold:
- BOB's schedules and id list are unchanged;
- BOB's booked shares, his claimable rBTC on both handlers, and his wallet DOC, aToken shares and native rBTC are
  unchanged;
- the idle handler holds at least the sum of the idle-route schedule balances;
- the booked shares of ALICE, BOB and the caller do not exceed the handler's scaled aToken balance.

### Why the storage keys are enumerated

By default, Kontrol assumes a mapping key built from a symbolic address or id differs from every key written in
`setUp`. A fully symbolic (token, id) pair therefore never reaches a real schedule, and a bug on a real schedule goes
unnoticed. An earlier version of this harness passed against two of the planted bugs below for exactly that reason.

In `CaseProofs`, every value that becomes a mapping key is either one of the concrete keys `setUp` wrote, or one
symbolic "other" value that differs from all of them. Amounts, periods and the window offset stay fully symbolic. The
callers are the 14 accounts that hold state after `setUp`, plus any other address.

## Results

These results come from Kontrol 1.0.255 run on `src/` at the audit commit `6e9a92f`. `src/`, `test/mocks/`, `lib/`
and the default compiler settings are identical on this PR's base.

| Group | Proofs | Result |
|---|---|---|
| K1a | 10 | **All 10 passed**, with none pending, failing, vacuous or stuck. The `setUp` proof also passed (270 nodes). |
| K1b | 4 | Not finished |
| K1c | 4 | **`withdrawAllAccumulatedRbtc` passed** (1,764 nodes; all 15 caller cases covered). The other 3 did not finish. |
| K2 | 12 | **4 passed:** `createDcaSchedule` (3,657 nodes), `topUpFromInterest` (2,947), `withdrawTokenAndInterest` (3,275) and `withdrawLendingShares` (1,690). The other 8 did not finish. |

The run was stopped after five days on 14 cores. No proof found a defect. The 15 unfinished proofs had explored
2,400 to 6,100 nodes each, and none had a failing branch apart from the tool artefact below.

**Tool artefact on `test_K2_setPurchasePeriod`.** Kontrol reported one failing branch on the unmodified code: ALICE
sets the period of her lending schedule (id 2) to one day. That branch requires schedule 2's `routeIndex`, read back
after the period write, to be 0. It is 1, and the write never touches it:
- `purchasePeriod` and `routeIndex` share one storage slot;
- the solver did not simplify the bitwise OR that rebuilds that slot.

I checked it four ways:
- The branch's condition has no solution for any of the 49,710 valid periods.
- The model replays green as a Forge test.
- A sweep of 13 callers × ids 1–4 × 6 periods passes.
- The property passes 20,000 fuzz runs.

It is a solver limit, not a defect, but the proof still has open branches, so it counts as unfinished.

**Negative controls.** `negative-controls.diff` plants all three bugs at once, and each one is caught by its own proof:

| Bug | Proof | Kontrol | Forge |
|---|---|---|---|
| M1: `withdrawToken` loses `whenUserMutationsAllowed` | `test_K1a_withdrawToken` | Failed, as it should | Caught |
| M2: `depositToken` resets `cadenceAnchor` to today's midnight, so the schedule is no longer due | `test_K1c_depositToken` (also `test_K1b_depositToken`) | Failed, as it should | Caught |
| M3: `_withdrawToken` reads the schedule without the owner check | `test_K2_withdrawToken` | Not finished | Caught |

## How to run

### As Forge tests (no Kontrol needed)

```bash
forge test --match-path 'test/zealynx/kontrol/*'
```

This runs 30 tests. They also run in `make check` and CI.

- The three K1c tests on unguarded calls set `max-test-rejects` inline. They state `k < 5` with `vm.assume` because
  Kontrol handles an assumption better than `bound`, and that assumption rejects most random inputs.
- The four compiler warnings "Return value of low-level calls not used" in `CaseProofs` are intentional. In K1c the
  call inside the window may succeed or revert, and the batches must succeed either way.

### With Kontrol

The Kontrol image is amd64 only. On Apple silicon, run it under Rosetta, for example in a colima VM started with
`--vm-type vz --vz-rosetta`. The audit run used 14 CPUs, 96 GiB of memory and a 120 GiB disk.

```bash
docker run -it --rm --platform linux/amd64 -v "$PWD":"$PWD" -w "$PWD" -e FOUNDRY_PROFILE=zealynxkontrol \
  runtimeverificationinc/kontrol:ubuntu-jammy-1.0.255 bash

# inside the container
forge build --offline --build-info \
  --extra-output storageLayout evm.bytecode.generatedSources evm.deployedBytecode.generatedSources
kontrol build --no-forge-build
ulimit -s unlimited
kontrol prove --match-test 'WindowProofs.test_K1a_' --workers 6 --no-fail-fast        # about an hour on that machine
kontrol prove --match-test 'CaseProofs.test_K2_withdrawLendingShares' --workers 1 --max-frontier-parallel 4
kontrol list
kontrol show 'CaseProofs.test_K2_withdrawLendingShares' --version 0
```

- `--offline` stops the container's forge from trying to fetch submodules that are already on disk.
- Run long proofs one `kontrol prove` per proof. A crash then ends only that proof. Rerun the same command without
  `--reinit` to resume from its saved graph. Use `--reinit` only after changing the test or `src/`.
- Expect about 30–50 s a step under Rosetta. The finished K2 proofs needed 1,700–3,700 nodes, and each long proof
  wrote 3–11 GB under `kout/proofs` (git ignores `kout/` and `kcache/`).
- Gas is not modelled (Kontrol's default).

## Limits

- **One start state.** Every proof starts from the state in `KontrolBase.sol`. Real calls can reach that state, but
  the proofs do not cover all states. K1b and K2 are single calls from it, not inductive invariants.
- **Default build only.** The `via_ir` deploy build was not proved. The 30 tests do pass under
  `FOUNDRY_PROFILE=deploy`.
- **Mocks.** The venues are the repository's mocks, with a fixed index between calls. Live venue behaviour is out of
  scope.
- **This copy of the harness.** `CaseProofs.t.sol` compiles to the same executable bytecode as the file that was
  proved; only formatting and the inline fuzz settings differ. `WindowProofs.t.sol` drops an earlier, weaker K1b
  section that `CaseProofs` replaces. Its K1a functions and `setUp` are unchanged, but the K1a proofs ran on the
  file before that cut and were not rerun on this exact file.
