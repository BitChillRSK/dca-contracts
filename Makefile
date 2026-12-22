# Variables
SWAP_TYPE ?= mocSwaps
LENDING_PROTOCOL ?= tropykus
STABLECOIN_TYPE ?= DOC
# Forge clap allows only one --no-match-path. Local/CI skip mainnet-debug; forks also skip ai-generated
# and zealynx (mocks + vm.prank with raw addresses → RPC 429 and revert-depth failures).
# Invariants are a dedicated `make invariants*` lane (64×512 calls) — do not fold them into every unit run.
# ComparePurchaseMethods is Anvil-noop / mainnet-only and is not a CI gate.
TEST_CMD := forge test --no-match-test invariant --no-match-contract ComparePurchaseMethods --no-match-path "test/mainnet-debug/**" -j 1
FORK_TEST_CMD := forge test --no-match-test invariant --no-match-contract ComparePurchaseMethods --no-match-path "test/{mainnet-debug,ai-generated,zealynx}/**" -j 1
# Rootstock mainnet 2026-04-05, comfortably before Tropykus paused kDOC mint. Measured by bisecting
# mint on a fork: block 8739512 (2026-04-16 16:20 UTC) still mints, 8740674 (2026-04-17 00:13 UTC)
# reverts with kToken error "C2". Do not raise this past 8739512.
FORK_BLOCK_TROPYKUS ?= 8700000
# 2026-10-14 23:59:54 UTC: before Sovryn's delayed withdrawals (SIP-0096, 2026-10-26) and its protocol pause
# after the 2026-10-31 exploit. At the tip every iToken call reverts, so the lane would fail on the venue.
FORK_BLOCK_SOVRYN ?= 9325651
# Rootstock mainnet 2026-08-31 10:39:35 UTC. Pins the R51 Dex quote-vs-floor table
# (`make probe-dex-quote-floor`) so its rows reproduce. Bump only when re-observing.
FORK_BLOCK_DEX_QUOTE ?= 9198813
# Dex fork lanes (SWAP_TYPE=dexSwaps) run at this block. `testDepleteHandlerBalance*` send ten batches of six
# 200-stablecoin rows (12,000 in all) through the same live pools, and a fork has no arbitrage between batches.
# At the tip (block 9518135, 2026-12-22) one 1200 swap returns 98.2% of the oracle amount, but the fourth batch,
# after 3,600 are already swapped, returns 96.96%: under the 97% swap floor, so it reverts `Too little
# received`. The floor is right; the tests send more than the pools absorb in one state. At 9198813 they pass.
# It shares the Dex quote probe's block on purpose, so one bump moves both; set FORK_BLOCK_DEX alone to move
# only the lanes. Bump only after re-checking that the depletion tests clear the floor.
FORK_BLOCK_DEX ?= $(FORK_BLOCK_DEX_QUOTE)
# Rootstock mainnet block for the R134 row-gas table (`make probe-handler-row-gas`). Bump only when re-measuring.
FORK_BLOCK_ROW_GAS ?= 9500000
# Live SIP-0094 probe (`make probe-sovryn-exit-fee`). Override with PROBE_VERBOSITY=-vvvv
# or PROBE_MATCH=test_controllerFlagAndVault.
PROBE_VERBOSITY ?= -vv
PROBE_MATCH ?=

# Pin only the Dex lanes; MoC lanes keep following the tip.
DEX_FORK_BLOCK_FLAG = $(if $(filter dexSwaps,$(SWAP_TYPE)),--fork-block-number $(FORK_BLOCK_DEX),)

# Targets
.PHONY: all test moc dex help check ci check-deploy build build-deploy slither moc-none moc-layerbank moc-tropykus moc-sovryn dex-none dex-tropykus dex-sovryn dex-layerbank invariants invariants-layerbank invariants-sovryn fork fork-none fork-tropykus fork-sovryn fork-layerbank fork-dex-path probe-sovryn-exit-fee probe-moc-redeem-free-doc probe-dex-quote-floor probe-standing-approvals probe-handler-row-gas probe-zealynx coverage license-check fmt-check

all: help

# Default test target
test:
	@echo "Running tests for SWAP_TYPE=$(SWAP_TYPE), LENDING_PROTOCOL=$(LENDING_PROTOCOL), STABLECOIN_TYPE=$(STABLECOIN_TYPE)"
	@if [ "$(SWAP_TYPE)" = "mocSwaps" ]; then \
		make moc; \
	elif [ "$(SWAP_TYPE)" = "dexSwaps" ]; then \
		make dex; \
	else \
		echo "Invalid SWAP_TYPE: $(SWAP_TYPE)"; \
		exit 1; \
	fi

# R72: src/ is BUSL-1.1 (script/ and test/ stay MIT — never deployed). Nothing else enforces this;
# a new src/ file copy-pasting an MIT header would compile fine and go unnoticed without this check.
license-check:
	@echo "Checking src/ SPDX headers are BUSL-1.1..."
	@bad=$$(grep -rL "SPDX-License-Identifier: BUSL-1.1" src --include="*.sol"); \
	if [ -n "$$bad" ]; then \
		echo "error: the following src/ files are not BUSL-1.1:"; \
		echo "$$bad"; \
		exit 1; \
	fi
	@echo "OK: every src/**/*.sol is BUSL-1.1."

# R91: first-party tree is forge-fmt-clean (vendored ABIs ignored in foundry.toml [fmt]).
# Format with the same forge as CI (`.github/workflows/test.yml` pins `version: v1.9.0`);
# a newer/older local forge can rewrite wrapping and trip this check.
fmt-check:
	@echo "Checking forge fmt..."
	@forge fmt --check

# Local "am I done" gate. Mirrors the required CI lanes; the legacy Sovryn and Tropykus lanes are not in it.
# Run `make slither` explicitly when needed.
check: build license-check fmt-check
	$(MAKE) moc-none
	$(MAKE) moc-layerbank
	STABLECOIN_TYPE=USDRIF $(MAKE) dex-none
	STABLECOIN_TYPE=USDT0 $(MAKE) dex-none
	STABLECOIN_TYPE=USDRIF $(MAKE) dex-layerbank
	STABLECOIN_TYPE=USDT0 $(MAKE) dex-layerbank
	$(MAKE) invariants-layerbank

ci: fmt-check
	FOUNDRY_PROFILE=ci $(MAKE) build
	FOUNDRY_PROFILE=ci $(MAKE) moc-none
	FOUNDRY_PROFILE=ci $(MAKE) moc-layerbank
	FOUNDRY_PROFILE=ci STABLECOIN_TYPE=USDRIF $(MAKE) dex-none
	FOUNDRY_PROFILE=ci STABLECOIN_TYPE=USDT0 $(MAKE) dex-none
	FOUNDRY_PROFILE=ci STABLECOIN_TYPE=USDRIF $(MAKE) dex-layerbank
	FOUNDRY_PROFILE=ci STABLECOIN_TYPE=USDT0 $(MAKE) dex-layerbank
	FOUNDRY_PROFILE=ci $(MAKE) invariants-layerbank

# R60: what actually gets deployed. [profile.deploy] compiles src/, test/ and script/ under via_ir
# (foundry.toml), so every lane here runs the full suite against the same optimized IR bytecode
# `forge script` would broadcast — a test's `new DcaManager(...)` deploys the identical artifact.
# Not part of `check` or `ci`: via-IR compiles slowly, so this only runs before an actual deploy.
# Never deploy without this passing green on the commit being deployed.
check-deploy: build-deploy
	FOUNDRY_PROFILE=deploy $(MAKE) moc-none
	FOUNDRY_PROFILE=deploy $(MAKE) moc-layerbank
	FOUNDRY_PROFILE=deploy STABLECOIN_TYPE=USDRIF $(MAKE) dex-none
	FOUNDRY_PROFILE=deploy STABLECOIN_TYPE=USDT0 $(MAKE) dex-none
	FOUNDRY_PROFILE=deploy STABLECOIN_TYPE=USDRIF $(MAKE) dex-layerbank
	FOUNDRY_PROFILE=deploy STABLECOIN_TYPE=USDT0 $(MAKE) dex-layerbank
	FOUNDRY_PROFILE=deploy $(MAKE) invariants-layerbank

build-deploy:
	FOUNDRY_PROFILE=deploy forge --version
	FOUNDRY_PROFILE=deploy forge build

build:
	forge --version
	forge build

slither:
	@command -v slither >/dev/null 2>&1 || { echo "slither is not installed. pipx install slither-analyzer"; exit 1; }
	slither . --config-file slither.config.json

# Same first-party src/ scope as slither (aderyn.toml). Not part of make check.
aderyn:
	@command -v aderyn >/dev/null 2>&1 || { echo "aderyn is not installed. See https://github.com/cyfrin/aderyn"; exit 1; }
	aderyn --skip-update-check -o report.md

# MocSwaps specific tests
# EXPECTED_LENDING_PROTOCOL is a canary: tests assert LENDING_PROTOCOL was not overwritten by vm.setEnv.
moc:
	@echo "Executing MocSwaps tests with $(LENDING_PROTOCOL) and $(STABLECOIN_TYPE)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=$(LENDING_PROTOCOL) EXPECTED_LENDING_PROTOCOL=$(LENDING_PROTOCOL) STABLECOIN_TYPE=DOC $(TEST_CMD)
moc-none:
	@echo "Executing MocSwaps idle (none) tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=none EXPECTED_LENDING_PROTOCOL=none STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
moc-layerbank:
	@echo "Executing MocSwaps LayerBank tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
moc-tropykus:
	@echo "Executing MocSwaps Tropykus tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=tropykus EXPECTED_LENDING_PROTOCOL=tropykus STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
moc-sovryn:
	@echo "Executing MocSwaps Sovryn tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)

# Forge reads SWAP_TYPE via vm.envString (no fallback). Make's ?= default is not
# exported, so fork recipes must pass it. --fork-url is expanded by Make/shell
# before Forge loads .env, so source .env here and fail if the RPC is missing.
fork:
	@if [ "$(LENDING_PROTOCOL)" = "sovryn" ]; then \
		$(MAKE) fork-sovryn; \
	elif [ "$(LENDING_PROTOCOL)" = "layerbank" ]; then \
		$(MAKE) fork-layerbank; \
	elif [ "$(LENDING_PROTOCOL)" = "none" ]; then \
		$(MAKE) fork-none; \
	else \
		$(MAKE) fork-tropykus; \
	fi
fork-tropykus:
	@echo "Executing Tropykus fork tests with SWAP_TYPE=$(SWAP_TYPE) $(STABLECOIN_TYPE) at block $(FORK_BLOCK_TROPYKUS)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=$(SWAP_TYPE) LENDING_PROTOCOL=tropykus EXPECTED_LENDING_PROTOCOL=tropykus STABLECOIN_TYPE=$(STABLECOIN_TYPE) \
	$(FORK_TEST_CMD) --fork-url $$RSK_MAINNET_RPC_URL --fork-block-number $(FORK_BLOCK_TROPYKUS)
fork-none:
	@echo "Executing idle (none) fork tests with SWAP_TYPE=$(SWAP_TYPE) $(STABLECOIN_TYPE)$(if $(DEX_FORK_BLOCK_FLAG), at block $(FORK_BLOCK_DEX),)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=$(SWAP_TYPE) LENDING_PROTOCOL=none EXPECTED_LENDING_PROTOCOL=none STABLECOIN_TYPE=$(STABLECOIN_TYPE) \
	$(FORK_TEST_CMD) --fork-url $$RSK_MAINNET_RPC_URL $(DEX_FORK_BLOCK_FLAG)
fork-sovryn:
	@echo "Executing Sovryn fork tests with SWAP_TYPE=$(SWAP_TYPE) $(STABLECOIN_TYPE) at block $(FORK_BLOCK_SOVRYN)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=$(SWAP_TYPE) LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn STABLECOIN_TYPE=$(STABLECOIN_TYPE) \
	$(FORK_TEST_CMD) --fork-url $$RSK_MAINNET_RPC_URL --fork-block-number $(FORK_BLOCK_SOVRYN)
fork-layerbank:
	@echo "Executing LayerBank fork tests with SWAP_TYPE=$(SWAP_TYPE) $(STABLECOIN_TYPE)$(if $(DEX_FORK_BLOCK_FLAG), at block $(FORK_BLOCK_DEX),)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=$(SWAP_TYPE) LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=$(STABLECOIN_TYPE) \
	$(FORK_TEST_CMD) --fork-url $$RSK_MAINNET_RPC_URL $(DEX_FORK_BLOCK_FLAG)
# Dex path allowlist (R52). Full `fork-layerbank` / `fork-none` + dexSwaps still run purchase
# tests against live Uniswap pools; those can revert `Too little received` and are not this gate.
# Idle+DEX (R62) shares PurchaseUniswap, so the allowlist suite runs on both funding bases.
fork-dex-path:
	@echo "Executing Dex path allowlist fork tests (USDRIF / LayerBank + idle / dexSwaps)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=USDRIF \
	$(FORK_TEST_CMD) --match-contract DexPathFailoverTest --fork-url $$RSK_MAINNET_RPC_URL && \
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=none EXPECTED_LENDING_PROTOCOL=none STABLECOIN_TYPE=USDRIF \
	$(FORK_TEST_CMD) --match-contract DexPathFailoverTest --fork-url $$RSK_MAINNET_RPC_URL

# Live iSUSD burn probe for SIP-0094 (excluded from check/fork/CI). See
# test/mainnet-debug/sovryn-exit-fee/README.md. PROBE_VERBOSITY=-vvvv for the burn trace.
# Pinned at FORK_BLOCK_SOVRYN: Sovryn is paused at the tip, so a burn there only reverts. That block is after the
# SIP-0094 fee went live (about 9,219,745) and before the pause.
probe-sovryn-exit-fee:
	@echo "Probing Sovryn iSUSD burn for SIP-0094 exit fee at block $(FORK_BLOCK_SOVRYN)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn STABLECOIN_TYPE=DOC \
	forge test --match-path "test/mainnet-debug/sovryn-exit-fee/**" \
		$(if $(PROBE_MATCH),--match-test $(PROBE_MATCH),) \
		--fork-url $$RSK_MAINNET_RPC_URL --fork-block-number $(FORK_BLOCK_SOVRYN) $(PROBE_VERBOSITY) -j 1

# R71 MoC evidence (`test/mainnet-debug/moc-redeem-free-doc/`). Free DOC redeems without redeemDocRequest.
probe-moc-redeem-free-doc:
	@echo "Probing live MoC redeemFreeDoc without a prior redeemDocRequest..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	forge test --match-path "test/mainnet-debug/moc-redeem-free-doc/**" \
		$(if $(PROBE_MATCH),--match-test $(PROBE_MATCH),) \
		--fork-url $$RSK_MAINNET_RPC_URL $(PROBE_VERBOSITY) -j 1

# R83 standing-approval evidence (excluded from check/fork/CI). Records whether DOC, USDRIF and USDT0
# decrement an unbounded allowance, and whether anyone but the approver can spend a standing one.
probe-standing-approvals:
	@echo "Probing live allowance-decrement and standing-approval reachability..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=none EXPECTED_LENDING_PROTOCOL=none STABLECOIN_TYPE=USDRIF \
	forge test --match-path "test/mainnet-debug/standing-approvals/**" \
		$(if $(PROBE_MATCH),--match-test $(PROBE_MATCH),) \
		--fork-url $$RSK_MAINNET_RPC_URL $(PROBE_VERBOSITY) -j 1

# R134 gas of one purchased row per shipped handler (excluded from check/fork/CI). One contract per
# handler, size and kind, so each batch runs in its own transaction from `setUp` with a cold access list
# (`--isolate` would do the same but breaks the deploy script's console.log). Pinned so the table
# reproduces. PROBE_CONTRACT narrows the run, for example PROBE_CONTRACT='RowGas_DOC_idle_.*'.
probe-handler-row-gas:
	@echo "Measuring gas per purchased row at block $(FORK_BLOCK_ROW_GAS)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=USDRIF \
	forge test --match-path "test/mainnet-debug/handler-row-gas/**" \
		$(if $(PROBE_CONTRACT),--match-contract '$(PROBE_CONTRACT)',) \
		--fork-url $$RSK_MAINNET_RPC_URL --fork-block-number $(FORK_BLOCK_ROW_GAS) $(PROBE_VERBOSITY) -j 1

# Zealynx audit fork tests (test/mainnet-debug/zealynx/README.md). Each file rolls the fork to its own block. The gas
# margin test measures whole transactions, so it runs on its own with --isolate and no block gas limit.
probe-zealynx:
	@echo "Running the Zealynx fork tests..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	forge test --match-path "test/mainnet-debug/zealynx/**" --no-match-test test_20_gasMarginHoldsUnderOutsiderActions \
		--fork-url $$RSK_MAINNET_RPC_URL $(PROBE_VERBOSITY) -j 1 && \
	forge test --match-path "test/mainnet-debug/zealynx/**" --match-test test_20_gasMarginHoldsUnderOutsiderActions \
		--isolate --disable-block-gas-limit --fork-url $$RSK_MAINNET_RPC_URL $(PROBE_VERBOSITY) -j 1

# R51 Dex quote-vs-floor table (excluded from check/fork/CI). Prices every shipped path against the live
# pools at FORK_BLOCK_DEX_QUOTE and compares each row with the oracle-derived governance floor.
probe-dex-quote-floor:
	@echo "Probing live Dex pool quotes against the oracle floor at block $(FORK_BLOCK_DEX_QUOTE)..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$RSK_MAINNET_RPC_URL" ]; then \
		echo "error: RSK_MAINNET_RPC_URL is not set. Add it to .env or export it."; \
		exit 1; \
	fi; \
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn STABLECOIN_TYPE=DOC \
	forge test --match-path "test/mainnet-debug/dex-quote-floor/**" \
		--fork-url $$RSK_MAINNET_RPC_URL --fork-block-number $(FORK_BLOCK_DEX_QUOTE) $(PROBE_VERBOSITY) -j 1

# DexSwaps specific tests (DcaDappTest requires SWAP_TYPE and LENDING_PROTOCOL)
dex:
	@echo "Executing DexSwaps tests with $(LENDING_PROTOCOL) and $(STABLECOIN_TYPE)..."
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=$(LENDING_PROTOCOL) EXPECTED_LENDING_PROTOCOL=$(LENDING_PROTOCOL) STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
dex-none:
	@echo "Executing DexSwaps tests with idle (none) and $(STABLECOIN_TYPE)..."
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=none EXPECTED_LENDING_PROTOCOL=none STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
dex-tropykus:
	@echo "Executing DexSwaps Tropykus tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=tropykus EXPECTED_LENDING_PROTOCOL=tropykus STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
dex-sovryn:
	@echo "Executing DexSwaps Sovryn tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)
dex-layerbank:
	@echo "Executing DexSwaps LayerBank tests with $(STABLECOIN_TYPE)..."
	SWAP_TYPE=dexSwaps LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=$(STABLECOIN_TYPE) $(TEST_CMD)

# Stateful invariant suite (test/ai-generated/fuzz). Not part of TEST_CMD: 64 runs × 512
# depth is ~32k calls and would multiply every unit lane. ComparePurchaseMethods stays excluded.
invariants:
	@echo "Executing invariant tests with LENDING_PROTOCOL=$(LENDING_PROTOCOL)..."
	SWAP_TYPE=mocSwaps LENDING_PROTOCOL=$(LENDING_PROTOCOL) EXPECTED_LENDING_PROTOCOL=$(LENDING_PROTOCOL) STABLECOIN_TYPE=$(STABLECOIN_TYPE) forge test --match-contract InvariantTest -j 1
invariants-layerbank:
	$(MAKE) invariants LENDING_PROTOCOL=layerbank EXPECTED_LENDING_PROTOCOL=layerbank
invariants-sovryn:
	$(MAKE) invariants LENDING_PROTOCOL=sovryn EXPECTED_LENDING_PROTOCOL=sovryn

coverage:
	@echo "Calculating coverage excluding invariant tests..."
	forge coverage --no-match-test invariant

# Help target
help:
	@echo "Available targets:"
	@echo "  make check                     # Build + moc-none/layerbank + dex-none/layerbank + invariants-layerbank"
	@echo "  make ci                        # Build + required CI lanes (dex-none and dex-layerbank each on USDRIF and USDT0)"
	@echo "  make check-deploy              # Same lanes as check, compiled via_ir=true (R60) — slow; run before deploying"
	@echo "  make slither                   # Run slither (must be installed)"
	@echo "  make test SWAP_TYPE=mocSwaps LENDING_PROTOCOL=layerbank STABLECOIN_TYPE=DOC"
	@echo ""
	@echo "  make moc                       # MocSwaps local tests (LENDING_PROTOCOL from env, default tropykus)"
	@echo "  make moc-none                  # MocSwaps + idle handler (index 0)"
	@echo "  make moc-layerbank             # MocSwaps + LayerBank (index 1)"
	@echo "  make moc-tropykus              # MocSwaps + Tropykus (legacy mocks; not in the production map)"
	@echo "  make moc-sovryn                # MocSwaps + Sovryn (legacy mocks; not in the production map)"
	@echo "  make dex                       # DexSwaps local tests (LENDING_PROTOCOL from env, default tropykus)"
	@echo "  make dex-none                  # DexSwaps + idle handler (index 0; USDRIF or USDT0)"
	@echo "  make dex-tropykus              # DexSwaps + Tropykus"
	@echo "  make dex-sovryn                # DexSwaps + Sovryn (legacy)"
	@echo "  make dex-layerbank             # DexSwaps + LayerBank (USDRIF or USDT0)"
	@echo "  make invariants                # Stateful InvariantTest (LENDING_PROTOCOL from env, default tropykus)"
	@echo "  make invariants-layerbank      # InvariantTest + LayerBank (CI lane)"
	@echo "  make invariants-sovryn         # InvariantTest + Sovryn (legacy)"
	@echo ""
	@echo "  make fork                      # Fork tests (reads RSK_MAINNET_RPC_URL from env/.env); tropykus pins block $(FORK_BLOCK_TROPYKUS)"
	@echo "  make fork-none                 # Idle (none) fork tests (MoC: chain tip; SWAP_TYPE=dexSwaps STABLECOIN_TYPE=USDRIF|USDT0: pinned at block $(FORK_BLOCK_DEX))"
	@echo "  make fork-tropykus             # Tropykus fork tests (pinned: kDOC mint paused 2026-04-27)"
	@echo "  make fork-sovryn               # Sovryn fork tests (legacy; pins block $(FORK_BLOCK_SOVRYN))"
	@echo "  make fork-layerbank            # LayerBank fork tests (MoC: chain tip, default mocSwaps; dexSwaps: pinned at block $(FORK_BLOCK_DEX))"
	@echo "  make fork-dex-path             # R52 Dex path allowlist on LayerBank and idle USDRIF Uniswap forks"
	@echo "  make probe-sovryn-exit-fee     # iSUSD burn at block $(FORK_BLOCK_SOVRYN): is SIP-0094's 0.1% fee charging?"
	@echo "  make probe-moc-redeem-free-doc # R71: live MoC redeemFreeDoc alone (no redeemDocRequest)"
	@echo "  make probe-dex-quote-floor     # R51: live Dex pool quotes vs the oracle floor, at a pinned block"
	@echo "  make probe-standing-approvals  # R83: allowance-decrement facts and standing-approval reachability"
	@echo "  make probe-handler-row-gas     # R134: gas of one purchased row for each shipped handler, at a pinned block"
	@echo "  make probe-zealynx             # Zealynx audit fork tests: launch bundle, venue failures, keeper run, LayerBank books"
	@echo ""
	@echo "Environment variables:"
	@echo "  SWAP_TYPE: mocSwaps (default) or dexSwaps"
	@echo "  LENDING_PROTOCOL: tropykus (default, legacy), none, layerbank, or sovryn (legacy)"
	@echo "  STABLECOIN_TYPE: DOC (default), USDRIF, or USDT0"
	@echo ""
	@echo "Example:"
	@echo "  STABLECOIN_TYPE=USDRIF make dex-tropykus"
	@echo ""
	@echo "  make help                      # Show this help message"
