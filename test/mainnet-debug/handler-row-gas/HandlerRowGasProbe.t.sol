// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DeployBase} from "../../../script/DeployBase.s.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {OperationsAdmin} from "../../../src/OperationsAdmin.sol";
import {ICoinPairPrice} from "../../../src/interfaces/ICoinPairPrice.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../../Constants.sol";

/// @dev `DeployFinal` with the mainnet map exposed and the environment forced live, the way
///      `FinalDeploymentTest` does, so the handlers are built with the release constructor arguments
///      (production fee settings, the shipped Uniswap paths, the 97% oracle floor).
contract HandlerRowGasDeploy is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

address constant WRBTC = 0x542fDA317318eBF1d3DEAf76E0b632741A7e677d;
address constant DOC = 0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db;
address constant USDRIF = 0x3A15461d8aE0F0Fb5Fa2629e9DA7D66A794a6e37;
address constant USDT0 = 0x779Ded0c9e1022225f8E0630b35a9b54bE713736;

/**
 * @title HandlerRowGasProbe
 * @notice Gas of one purchased row, for each handler the release ships, on a Rootstock mainnet fork.
 * @dev Run with `make probe-handler-row-gas`. Excluded from `check` / `fork` / CI like every other
 *      `test/mainnet-debug/` probe: it prints a table, it does not guard `src/`.
 *
 *      The six launch handlers are DOC, USDRIF and USDT0, each idle and on LayerBank. For every one of
 *      them the probe creates `N` schedules from `N` distinct users at the token's minimum purchase
 *      amount, then calls `batchBuyRbtc` as the swapper for those rows.
 *
 *      Why one contract per (handler, size, kind) rather than one test that loops. A Foundry test runs
 *      as one transaction, so any slot an earlier step touched is already warm when a later step
 *      reads it. `setUp` is a separate transaction from the test, though, so a batch whose schedules
 *      were created in `setUp` starts from the cold access list a swapper's transaction starts from.
 *      `--isolate` would give each call its own transaction too, but it breaks the deploy script's
 *      `console.log` calls, so the lane does not use it. The price is that every size repeats `setUp`;
 *      the fork's RPC reads are shared across them, so only the first run is slow.
 *
 *      Two kinds. `first` is a schedule's first purchase, which takes a different branch from every
 *      later one and is what the whole book does in the first week; `steady` is the purchase a weekly
 *      batch is made of afterwards (`setUp` buys once and waits a period).
 *
 *      Figures are on Foundry's Cancun gas schedule, not Rootstock's. `docs/relaunch/R134-handler-row-gas.md`
 *      says how far to trust them.
 *
 *      Output lines start with `ROWGAS`: `ROWGAS handler kind ok|REVERT rows execGas intrinsicGas`.
 *      `execGas` is what the call burned, measured around the call as in `R64BatchGasBenchmark`;
 *      `intrinsicGas` is the transaction's intrinsic cost on Rootstock's schedule (21,000 plus the
 *      calldata, see `_intrinsicGas`).
 */
abstract contract RowGasCase is Test {
    /// @dev Money on Chain refuses a gas price above its own cap; 0.02 gwei is under it (see the
    ///      `moc-redeem-free-doc` probe README).
    uint256 internal constant MOC_SAFE_GAS_PRICE = 20_000_000;
    uint256 internal constant PERIOD = 7 days;

    address internal immutable i_token;
    uint256 internal immutable i_route;
    string internal s_label;
    uint256 internal immutable i_rows;
    /// @dev `true`: `setUp` has already bought once and waited a period, so the test is a steady one.
    bool internal immutable i_steady;

    DcaManager internal dca;
    OperationsAdmin internal ops;
    address internal swapper;
    uint256 internal userCursor;
    uint64[] internal s_ids;

    /// @dev Scratch for `_reprice`: which (account, slot) pairs and accounts the measured call has
    ///      already touched, and each slot's value when the call began.
    mapping(bytes32 slotKey => bool touched) internal s_slotTouched;
    mapping(bytes32 slotKey => bytes32 value) internal s_slotOriginal;
    mapping(address account => bool touched) internal s_accountTouched;

    constructor(address token, uint256 route, string memory label, uint256 rows, bool steady) {
        i_token = token;
        i_route = route;
        s_label = label;
        i_rows = rows;
        i_steady = steady;
    }

    function setUp() public virtual {
        if (WRBTC.code.length == 0) vm.skip(true); // not on a Rootstock fork
        swapper = makeAddr("rowGasSwapper");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(swapper));
        vm.txGasPrice(MOC_SAFE_GAS_PRICE);

        HandlerRowGasDeploy deployer = new HandlerRowGasDeploy();
        DeployFinal.FinalStack memory stack = deployer.deployStack(deployer.mainnetConfig());
        dca = stack.dcaManager;
        ops = stack.operationsAdmin;

        s_ids = _createRows(i_token, i_route, i_rows);
        vm.warp(block.timestamp + 1 days);
        if (i_steady) {
            (,, bool primed) = _buy(_batch(i_token, i_route, s_ids));
            require(primed, "priming purchase failed");
            vm.warp(block.timestamp + PERIOD + 1 days);
        }
    }

    function test_measure() public virtual {
        _loosenOracleFloorIfNeeded();
        bytes memory data = abi.encodeCall(IDcaManager.batchBuyRbtc, (_batch(i_token, i_route, s_ids)));
        _measureAndReport(s_label, i_steady ? "steady" : "first", i_rows, data);
    }

    /// @dev A Uniswap handler's own floor is 97% of the oracle price. The steady-state batches at 200 and
    ///      300 rows spend a second `rows * 25` tokens into a pool that `setUp`'s first purchase has
    ///      already moved, with no arbitrage in between, and that second swap falls under the floor and
    ///      reverts. The first purchases of the same sizes, up to 300 rows, pass it. So what binds is the
    ///      volume a pool takes between arbitrages (between 5,000 and 10,000 tokens here), not the rows in
    ///      one transaction. That leaves no gas to read for those batches, so for them only the oracle's
    ///      reported BTC price is doubled, which halves the rBTC floor and admits the fill. The swap, its
    ///      transfers and its accounting are untouched; the oracle's own read is replaced by a mock,
    ///      worth a few thousand gas once per batch.
    function _loosenOracleFloorIfNeeded() internal {
        if (i_token == DOC || !i_steady || i_rows < 200) return;
        ICoinPairPrice oracle = ICoinPairPrice(0xe2927A0620b82A66D67F678FC9b826B0E01B1bFD);
        (uint256 price,, uint256 lastPubBlock) = oracle.getPriceInfo();
        vm.mockCall(
            address(oracle), abi.encodeCall(ICoinPairPrice.getPriceInfo, ()), abi.encode(price * 2, true, lastPubBlock)
        );
    }

    /// @dev Sends the call as the swapper with the state diff recording, reports Foundry's execution gas
    ///      and a repricing of the same call on Rootstock's schedule.
    function _measureAndReport(string memory label, string memory kind, uint256 rows, bytes memory data) internal {
        uint256 intrinsic = _intrinsicGas(data);
        vm.startStateDiffRecording();
        vm.prank(swapper);
        uint256 execGas = gasleft();
        (bool ok, bytes memory ret) = address(dca).call(data);
        execGas -= gasleft();
        Vm.AccountAccess[] memory diff = vm.stopAndReturnStateDiff();
        _emit(label, kind, rows, ok, execGas, intrinsic);
        if (!ok) console2.logBytes(ret);
        // A revert is not a gas figure. Fail the run so a later table cannot be copied from it.
        require(ok, "measured purchase failed");
        Repriced memory r = _reprice(diff);
        console2.log(
            string.concat("ROWGASRSK ", label, " ", kind),
            rows,
            execGas + r.rootstock - r.foundry,
            string.concat("foundryAccess=", vm.toString(r.foundry), " rootstockAccess=", vm.toString(r.rootstock))
        );
        console2.log(
            string.concat("ROWGASOPS ", label, " ", kind),
            rows,
            string.concat(
                "sloads=",
                vm.toString(r.sloads),
                " sstores=",
                vm.toString(r.sstores),
                " distinctSlots=",
                vm.toString(r.distinctSlots),
                " clears=",
                vm.toString(r.clears),
                " calls=",
                vm.toString(r.calls),
                " distinctAccounts=",
                vm.toString(r.distinctAccounts)
            )
        );
    }

    struct Repriced {
        uint256 foundry; // gas Foundry charged for the storage and account accesses below
        uint256 rootstock; // what Rootstock charges for the same accesses
        uint256 sloads;
        uint256 sstores;
        uint256 distinctSlots;
        uint256 clears;
        uint256 calls;
        uint256 distinctAccounts;
    }

    /**
     * @dev Reprices the storage and account accesses of one call from Foundry's Cancun schedule to
     *      Rootstock's, from the state diff Foundry recorded. Everything else (compute, memory, logs) is
     *      the same on both and stays in `execGas`.
     *
     *      Cancun: a first access to a slot costs 2,100 and a repeat 100 for a read; a write costs 20,000
     *      from a slot that began the call at zero, 2,900 from another nonzero slot, 100 once the slot is
     *      dirty, plus the 2,100 if it was the slot's first access. A first access to an account costs
     *      2,600 and a repeat 100.
     *      Rootstock: every read 200, every write 20,000 into an empty slot and 5,000 otherwise, every
     *      call 700, `BALANCE` and `EXTCODEHASH` 400, `EXTCODESIZE` and `EXTCODECOPY` 700. Refunds are
     *      applied after execution on both, so they are counted (`clears`) and not netted.
     *
     *      Limits: Foundry's diff folds consecutive writes to one slot into one entry, which hides
     *      repeat writes that Rootstock charges in full, and it lists accesses frame by frame rather
     *      than in global order, so "first access" is the first in that listing. The result is an
     *      estimate, not a Rootstock measurement.
     */
    function _reprice(Vm.AccountAccess[] memory diff) internal returns (Repriced memory r) {
        // Warm before the call starts: the manager (the transaction's target), the swapper, and the
        // precompiles.
        s_accountTouched[address(dca)] = true;
        s_accountTouched[swapper] = true;
        for (uint256 i; i < diff.length; ++i) {
            Vm.AccountAccess memory a = diff[i];
            if (a.accessor != address(this)) _repriceAccount(a, r);
            for (uint256 j; j < a.storageAccesses.length; ++j) {
                _repriceStorage(a.account, a.storageAccesses[j], r);
            }
        }
    }

    function _repriceAccount(Vm.AccountAccess memory a, Repriced memory r) internal {
        VmSafe.AccountAccessKind k = a.kind;
        if (
            k == VmSafe.AccountAccessKind.Create || k == VmSafe.AccountAccessKind.SelfDestruct
                || k == VmSafe.AccountAccessKind.Resume || uint160(a.account) < 0x100
        ) return;
        uint256 rootstock =
            (k == VmSafe.AccountAccessKind.Balance || k == VmSafe.AccountAccessKind.Extcodehash) ? 400 : 700;
        r.rootstock += rootstock;
        if (s_accountTouched[a.account]) {
            r.foundry += 100;
        } else {
            r.foundry += 2600;
            s_accountTouched[a.account] = true;
            ++r.distinctAccounts;
        }
        if (
            k == VmSafe.AccountAccessKind.Call || k == VmSafe.AccountAccessKind.StaticCall
                || k == VmSafe.AccountAccessKind.DelegateCall || k == VmSafe.AccountAccessKind.CallCode
        ) ++r.calls;
    }

    function _repriceStorage(address account, Vm.StorageAccess memory x, Repriced memory r) internal {
        bytes32 key = keccak256(abi.encode(account, x.slot));
        bool first = !s_slotTouched[key];
        if (first) {
            s_slotTouched[key] = true;
            s_slotOriginal[key] = x.previousValue;
            ++r.distinctSlots;
        }
        if (!x.isWrite) {
            ++r.sloads;
            r.foundry += first ? 2100 : 100;
            r.rootstock += 200;
            return;
        }
        ++r.sstores;
        uint256 foundryCost = first ? 2100 : 0;
        if (x.newValue == x.previousValue) {
            foundryCost += 100;
        } else if (x.previousValue == s_slotOriginal[key]) {
            foundryCost += x.previousValue == bytes32(0) ? 20_000 : 2900;
        } else {
            foundryCost += 100;
        }
        r.foundry += foundryCost;
        r.rootstock += (x.previousValue == bytes32(0) && x.newValue != bytes32(0)) ? 20_000 : 5000;
        if (x.previousValue != bytes32(0) && x.newValue == bytes32(0)) ++r.clears;
    }

    /*//////////////////////////////////////////////////////////////
                               INTERNALS
    //////////////////////////////////////////////////////////////*/

    /// @dev `n` new schedules from `n` new users, each funded and approved. One schedule per user, as
    ///      the common shape, so every row touches its own buyer's accounts. Deposit is four purchases.
    function _createRows(address token, uint256 routeIndex, uint256 n) internal returns (uint64[] memory ids) {
        uint256 purchaseAmount = token == USDT0 ? USDT0_MIN_PURCHASE_AMOUNT : MIN_PURCHASE_AMOUNT;
        address handler = ops.getHandler(token, routeIndex);
        ids = new uint64[](n);
        uint256 nextId = dca.getSchedulesCreatedCount();
        for (uint256 i; i < n; ++i) {
            address user = address(uint160(uint256(keccak256(abi.encode("rowgas.user", userCursor++)))));
            deal(token, user, 4 * purchaseAmount);
            vm.startPrank(user);
            IERC20(token).approve(handler, 4 * purchaseAmount);
            dca.createDcaSchedule(token, 4 * purchaseAmount, purchaseAmount, PERIOD, routeIndex);
            vm.stopPrank();
            ids[i] = uint64(++nextId);
        }
    }

    /// @dev A valid, deliberately loose caller minimum: 1 wei of rBTC for the whole batch. It is
    ///      positive, so the handler runs its scaling and its check; it is far below any real fill, so
    ///      the venue's own floor is what decides whether a batch buys. `quotedStablecoinIn` is the
    ///      batch's gross input, so the scaling is the identity.
    function _batch(address token, uint256 routeIndex, uint64[] memory ids)
        internal
        pure
        returns (IDcaManager.Batch memory)
    {
        uint256 purchaseAmount = token == USDT0 ? USDT0_MIN_PURCHASE_AMOUNT : MIN_PURCHASE_AMOUNT;
        return IDcaManager.Batch({
            scheduleIds: ids,
            token: token,
            routeIndex: routeIndex,
            minRbtcOut: 1,
            quotedStablecoinIn: ids.length * purchaseAmount
        });
    }

    function _buy(IDcaManager.Batch memory batch) internal returns (uint256, uint256, bool) {
        return _send(abi.encodeCall(IDcaManager.batchBuyRbtc, (batch)));
    }

    /// @dev One call as the swapper.
    function _send(bytes memory data) internal returns (uint256 execGas, uint256 intrinsic, bool ok) {
        intrinsic = _intrinsicGas(data);
        vm.prank(swapper);
        execGas = gasleft();
        (ok,) = address(dca).call(data);
        execGas -= gasleft();
    }

    function _emit(string memory label, string memory kind, uint256 rows, bool ok, uint256 execGas, uint256 intrinsic)
        internal
        pure
    {
        console2.log(string.concat("ROWGAS ", label, " ", kind, " ", ok ? "ok" : "REVERT"), rows, execGas, intrinsic);
    }

    /**
     * @dev Rootstock's intrinsic transaction cost for the exact bytes sent: the 21,000 base, 4 gas per
     *      zero byte and 16 per non-zero, plus 12 for every 32-byte word. Same rule as
     *      `R64BatchGasBenchmark._intrinsicCalldataGas`, which measured it against Rootstock mainnet,
     *      with the base added.
     */
    function _intrinsicGas(bytes memory data) internal pure returns (uint256 gasCost) {
        gasCost = 21_000;
        for (uint256 i; i < data.length; ++i) {
            gasCost += data[i] == 0 ? 4 : 16;
        }
        gasCost += 12 * ((data.length + 31) / 32);
    }
}

/**
 * @dev `batchBuyRbtcAcrossHandlers` over the two DOC handlers, `n` rows on each, steady state. Compare
 *      it with the two matching single-handler `steady` contracts at the same `n`: their sum pays the
 *      manager's fixed part twice, this pays it once.
 */
contract RowGasAcross is RowGasCase {
    uint64[] internal s_bankIds;

    constructor(uint256 rows) RowGasCase(DOC, IDLE_INDEX, "DOC_idle+DOC_layerbank_across", rows, true) {}

    function setUp() public override {
        if (WRBTC.code.length == 0) vm.skip(true);
        swapper = makeAddr("rowGasSwapper");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(swapper));
        vm.txGasPrice(MOC_SAFE_GAS_PRICE);
        HandlerRowGasDeploy deployer = new HandlerRowGasDeploy();
        DeployFinal.FinalStack memory stack = deployer.deployStack(deployer.mainnetConfig());
        dca = stack.dcaManager;
        ops = stack.operationsAdmin;

        s_ids = _createRows(DOC, IDLE_INDEX, i_rows);
        s_bankIds = _createRows(DOC, LAYERBANK_INDEX, i_rows);
        vm.warp(block.timestamp + 1 days);
        (,, bool idlePrimed) = _buy(_batch(DOC, IDLE_INDEX, s_ids));
        (,, bool bankPrimed) = _buy(_batch(DOC, LAYERBANK_INDEX, s_bankIds));
        require(idlePrimed && bankPrimed, "priming purchase failed");
        vm.warp(block.timestamp + PERIOD + 1 days);
    }

    function test_measure() public override {
        IDcaManager.Batch[] memory both = new IDcaManager.Batch[](2);
        both[0] = _batch(DOC, IDLE_INDEX, s_ids);
        both[1] = _batch(DOC, LAYERBANK_INDEX, s_bankIds);
        _measureAndReport(s_label, "steady", 2 * i_rows, abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (both)));
    }
}

// DOC_idle
contract RowGas_DOC_idle_first_001 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 1, false) {}

contract RowGas_DOC_idle_steady_001 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 1, true) {}

contract RowGas_DOC_idle_first_010 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 10, false) {}

contract RowGas_DOC_idle_steady_010 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 10, true) {}

contract RowGas_DOC_idle_first_050 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 50, false) {}

contract RowGas_DOC_idle_steady_050 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 50, true) {}

contract RowGas_DOC_idle_first_100 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 100, false) {}

contract RowGas_DOC_idle_steady_100 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 100, true) {}

contract RowGas_DOC_idle_first_200 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 200, false) {}

contract RowGas_DOC_idle_steady_200 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 200, true) {}

contract RowGas_DOC_idle_first_300 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 300, false) {}

contract RowGas_DOC_idle_steady_300 is RowGasCase(DOC, IDLE_INDEX, "DOC_idle", 300, true) {}

// DOC_layerbank
contract RowGas_DOC_layerbank_first_001 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 1, false) {}

contract RowGas_DOC_layerbank_steady_001 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 1, true) {}

contract RowGas_DOC_layerbank_first_010 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 10, false) {}

contract RowGas_DOC_layerbank_steady_010 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 10, true) {}

contract RowGas_DOC_layerbank_first_050 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 50, false) {}

contract RowGas_DOC_layerbank_steady_050 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 50, true) {}

contract RowGas_DOC_layerbank_first_100 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 100, false) {}

contract RowGas_DOC_layerbank_steady_100 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 100, true) {}

contract RowGas_DOC_layerbank_first_200 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 200, false) {}

contract RowGas_DOC_layerbank_steady_200 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 200, true) {}

contract RowGas_DOC_layerbank_first_300 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 300, false) {}

contract RowGas_DOC_layerbank_steady_300 is RowGasCase(DOC, LAYERBANK_INDEX, "DOC_layerbank", 300, true) {}

// USDRIF_idle
contract RowGas_USDRIF_idle_first_001 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 1, false) {}

contract RowGas_USDRIF_idle_steady_001 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 1, true) {}

contract RowGas_USDRIF_idle_first_010 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 10, false) {}

contract RowGas_USDRIF_idle_steady_010 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 10, true) {}

contract RowGas_USDRIF_idle_first_050 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 50, false) {}

contract RowGas_USDRIF_idle_steady_050 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 50, true) {}

contract RowGas_USDRIF_idle_first_100 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 100, false) {}

contract RowGas_USDRIF_idle_steady_100 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 100, true) {}

contract RowGas_USDRIF_idle_first_200 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 200, false) {}

contract RowGas_USDRIF_idle_steady_200 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 200, true) {}

contract RowGas_USDRIF_idle_first_300 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 300, false) {}

contract RowGas_USDRIF_idle_steady_300 is RowGasCase(USDRIF, IDLE_INDEX, "USDRIF_idle", 300, true) {}

// USDRIF_layerbank
contract RowGas_USDRIF_layerbank_first_001 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 1, false) {}

contract RowGas_USDRIF_layerbank_steady_001 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 1, true) {}

contract RowGas_USDRIF_layerbank_first_010 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 10, false) {}

contract RowGas_USDRIF_layerbank_steady_010 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 10, true) {}

contract RowGas_USDRIF_layerbank_first_050 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 50, false) {}

contract RowGas_USDRIF_layerbank_steady_050 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 50, true) {}

contract RowGas_USDRIF_layerbank_first_100 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 100, false) {}

contract RowGas_USDRIF_layerbank_steady_100 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 100, true) {}

contract RowGas_USDRIF_layerbank_first_200 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 200, false) {}

contract RowGas_USDRIF_layerbank_steady_200 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 200, true) {}

contract RowGas_USDRIF_layerbank_first_300 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 300, false) {}

contract RowGas_USDRIF_layerbank_steady_300 is RowGasCase(USDRIF, LAYERBANK_INDEX, "USDRIF_layerbank", 300, true) {}

// USDT0_idle
contract RowGas_USDT0_idle_first_001 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 1, false) {}

contract RowGas_USDT0_idle_steady_001 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 1, true) {}

contract RowGas_USDT0_idle_first_010 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 10, false) {}

contract RowGas_USDT0_idle_steady_010 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 10, true) {}

contract RowGas_USDT0_idle_first_050 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 50, false) {}

contract RowGas_USDT0_idle_steady_050 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 50, true) {}

contract RowGas_USDT0_idle_first_100 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 100, false) {}

contract RowGas_USDT0_idle_steady_100 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 100, true) {}

contract RowGas_USDT0_idle_first_200 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 200, false) {}

contract RowGas_USDT0_idle_steady_200 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 200, true) {}

contract RowGas_USDT0_idle_first_300 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 300, false) {}

contract RowGas_USDT0_idle_steady_300 is RowGasCase(USDT0, IDLE_INDEX, "USDT0_idle", 300, true) {}

// USDT0_layerbank
contract RowGas_USDT0_layerbank_first_001 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 1, false) {}

contract RowGas_USDT0_layerbank_steady_001 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 1, true) {}

contract RowGas_USDT0_layerbank_first_010 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 10, false) {}

contract RowGas_USDT0_layerbank_steady_010 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 10, true) {}

contract RowGas_USDT0_layerbank_first_050 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 50, false) {}

contract RowGas_USDT0_layerbank_steady_050 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 50, true) {}

contract RowGas_USDT0_layerbank_first_100 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 100, false) {}

contract RowGas_USDT0_layerbank_steady_100 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 100, true) {}

contract RowGas_USDT0_layerbank_first_200 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 200, false) {}

contract RowGas_USDT0_layerbank_steady_200 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 200, true) {}

contract RowGas_USDT0_layerbank_first_300 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 300, false) {}

contract RowGas_USDT0_layerbank_steady_300 is RowGasCase(USDT0, LAYERBANK_INDEX, "USDT0_layerbank", 300, true) {}

// Combined call over the two DOC handlers.
contract RowGas_across_001 is RowGasAcross(1) {}

contract RowGas_across_010 is RowGasAcross(10) {}

contract RowGas_across_050 is RowGasAcross(50) {}
