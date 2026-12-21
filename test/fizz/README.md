# Fizz Suite

## What Is Here

- `Base.sol`: shared setup, deployed contract references, actors, helpers, and ghost state
- `Snapshots.sol`: before/after state capture used by properties
- `Properties.sol`: global and function-specific invariants
- `handlers/`: protocol actions exposed to the fuzzers
- `harness/`: (optional) harness contracts that inherit from target contracts to expose private/internal state needed by properties
- `utils/`: shared helper libraries, assertions, clamping logic, math helpers, deploy helpers, logging, and mocks
- `FuzzTester.sol`: main Echidna/Medusa fuzzing entry point
- `FoundryTester.sol`: Foundry harness for quick debugging and local repros
- `ZealynxFuzzTester.sol`: entry point for the full suite plus `handlers/ZealynxHandler.sol`, which sends two batches to
  one handler in a single `batchBuyRbtcAcrossHandlers` call and checks SP-78

## Inheritance Chain

```
Base (is StringUtils, Clamp, Deployer, Math)
        └─► Snapshots (is Base)
              └─► Properties (is PropertiesAsserts, Snapshots)
                    └─► <Contract>Handler (is Properties)   — one per target contract
                          └─► Handlers (is <all handlers>)  — aggregator + actor switching
                                ├─► FuzzTester (is Handlers)       — Echidna/Medusa entry point
                                └─► FoundryTester (is Test, Handlers) — Foundry quick debug/PoC entry point
```

## Related Paths Outside This Directory

- `../../fizz_data/`: extracted ABI inventory, entry-point selection, protocol-understanding notes, corpora, logs, and coverage outputs
- `../../echidna.yaml`: Echidna config
- `../../medusa.json`: Medusa config
- `../../zealynx-echidna-x.yaml`, `../../zealynx-medusa-x.json`: configs for `ZealynxFuzzTester` (corpora and logs go to
  `zealynx_data/`)
- `../zealynx/`: Foundry regression tests for this suite, and `six/`, a separate harness for the 6-decimal USDT0 routes

## How To Run

From the project root:

```bash
forge build
forge test --match-contract FoundryTester
echidna . --contract FuzzTester --config echidna.yaml
medusa fuzz --config medusa.json
```

The same-handler batches, on top of the full suite (`zealynxfizz` only narrows the compiled test tree to this
directory; compiler settings are the default profile's):

```bash
FOUNDRY_PROFILE=zealynxfizz medusa fuzz --config zealynx-medusa-x.json
FOUNDRY_PROFILE=zealynxfizz echidna . --contract ZealynxFuzzTester --config zealynx-echidna-x.yaml
python3 test/zealynx/tools/witness.py zealynx_data/corpus-medusa-x/coverage/lcov.info .   # reach counts
```

Tested with Echidna 2.4.0 and Medusa 1.5.1. Medusa stops after 30 minutes and Echidna after 300,000 calls (500,000 for
`../zealynx/six/`); change that with `--timeout` (Medusa) or `--test-limit` (Echidna). Corpora, coverage and logs go to
`zealynx_data/`.

`witness.py` reads Medusa's coverage and prints how many times SP-31 and SP-78 completed on each batch shape (repeated
buyer, clamped row, variable fee, lending, Dex, across handlers). A zero means the campaign never checked that shape,
so a pass says nothing about it: run longer, or add a fixed case as in `../zealynx/ZealynxReachSP31.t.sol`.

When a property fails, the engine prints a shrunk call sequence. Replay it as a Foundry test, as
`test_SP28_twoBatchesOneMocHandler` in `../zealynx/ZealynxSameHandler.t.sol` does, to debug it with traces.

## How To Read The Suite

Recommended order:

1. `README.md`
2. `Base.sol`
3. `handlers/Handlers.sol`
4. individual handler files under `handlers/`
5. `Snapshots.sol`
6. `Properties.sol`
7. `harness/` (if present) — to understand what private/internal state is exposed and why
8. `utils/` when you need to understand helper behavior or mocks
9. `FuzzTester.sol`
10. `FoundryTester.sol`
