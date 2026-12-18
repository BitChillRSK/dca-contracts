# Zealynx Foundry tests

Tests written during the Zealynx audit to close gaps in the existing suite. They run with everything else in
`make check`, `make ci` and CI; nothing extra is needed. The fork tests are in `test/mainnet-debug/zealynx/`; other
subfolders here have their own README.

| Folder | What it checks | Why it was added |
|---|---|---|
| `mutation/` | 22 tests, each failing on one specific code change (a "mutant") that the rest of the suite let through | A mutation run over the audited contracts (2,379 mutants) found 24 changes that no existing test noticed |
| `unit/` | Events against the measured state change, duplicate inputs and casts, and re-entry from a native rBTC payout, on one local stack with all four production handler types | These paths were only covered one handler type at a time, or not at all |
| `invariants/` | A stateful campaign over the real `DcaManager` and LayerBank MoC handler, checked against a per-user share ledger | The existing `InvariantTest` never completes a multi-row LayerBank batch with a repeated buyer, which is where the share math is most fragile |

## Run

```bash
forge test --match-path 'test/zealynx/mutation/**' -j 1
forge test --match-path 'test/zealynx/unit/**' -j 1
make invariants                                            # all InvariantTest suites, including the two here
forge test --match-contract ZealynxLendingBatchBooks -vv -j 1   # just this campaign, with call metrics and reach counts
```

## Reading the results

- **Mutation tests.** Each test's comment names the source line, the change it catches, and what that line protects
  (for example `DcaManager.sol:525`, `!=` changed to `<`). If one fails after you change that code, the protected
  behaviour changed: decide whether that was intended, then update the test or the code.
- **Invariant campaign.** Three checks run after every call: the shares booked to users, plus those forfeited on share
  exits, equal the handler's aToken balance; each user's booked shares match that user's own ledger, their principal is
  backed by their own shares, and they never get back less than they put in (allowing rounding); and rBTC claims never
  exceed the handler's balance. The output has a table of calls and reverts per action, and `-vv` adds a `WITNESS` line
  of reach counts (multi-row batches, repeated buyers, share exits). A green run means little if those counts are zero.
  To collect that line for every run, set `ZEALYNX_WITNESS_FILE` to a path (needs `fs_permissions` for it).
- **`fail_on_revert` is on.** An action reverts only when a check fails (`VIOLATION: ...`) or the protocol reverts
  where the model did not expect it. Expected protocol reverts are predicted and asserted, not swallowed.
- **`ZealynxLendingBatchBooksLossInvariantTest`** also lets the LayerBank index fall (a realized loss), which drives
  the clamp branch and the documented `ZeroShareValue` revert. Live LayerBank never lowers its index, so the two
  checks that assume it does not (principal backed, no user loss) are skipped there.
- **`ZealynxLendingBatchBooksReplay.t.sol`** replays two fixed sequences from the campaign as ordinary tests, so a
  regression on those paths shows up in every lane.

## Repeating the mutation analysis

The run used mewt 4.0.0, with four unit lanes as the test command: a mutant counts as caught when any lane fails.
Use a separate clone, since mewt edits `src/` in place and keeps its config and database in the working directory.
The full run is long (each of the 2,379 mutants runs four lanes).

```bash
cat > lanes.sh <<'EOF'
#!/bin/sh
set -e
make moc-layerbank
make moc-none
STABLECOIN_TYPE=USDT0 make dex-layerbank
STABLECOIN_TYPE=USDRIF make dex-none
EOF
chmod +x lanes.sh
mewt init
mewt run src/ --comprehensive --test.timeout 300 --test.cmd ./lanes.sh
mewt results          # mutants no lane caught
```

Do not add `--fail-fast` to the test command: forge 1.9.0 then exits 0 and reports no failures when it stops early,
so every mutant would look uncaught.
