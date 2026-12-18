// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/**
 * Zealynx. Can an outsider, who owns no row in the batch, break or degrade the keeper's weekly run?
 *
 * Stack: DeployFinal._mainnetConfig() on a pinned Rootstock fork (block 9,487,320), launch scope (KEEPER_TOKENS=DOC):
 * the idle and LayerBank DOC handlers on MoC. Two victims per handler, 100 DOC a week.
 *
 * Keeper model (swapper-bot 2e6bdc5, src/core/batchBuyRbtc.ts): read the rows; quote each DOC group from MoC
 * (docsToBtc less the RBTC commission, less 200 bps); keep only the DOC groups that fit MoC free-DOC capacity in order
 * (applyMocLimits / fitFreeDocCapacity); simulate; send one batchBuyRbtcAcrossHandlers one block later. After an
 * on-chain revert (or a reverting estimate) with more than one group, re-read the MoC limits, re-quote, simulate and
 * send each group once. It never calls activateProtectedPurchaseWindow.
 *
 * The outsider acts either before the keeper's read (BEFORE) or between the keeper's simulation and its send's
 * inclusion (BETWEEN). Every outcome is compared with the untouched baseline from the same snapshot.
 *
 * test_10: outcome differential (run without --isolate).
 * test_20: gas margin, keeper limit = 1.2 x estimate (run with --isolate: each call is its own transaction).
 * test_30: MoC free-DOC capacity cannot be drained by an outsider (PASHOV-L20 trigger).
 * test_05: harness control (an owner edit between simulation and send is detected).
 */
import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {ILendingHandler} from "../../../src/interfaces/ILendingHandler.sol";

interface IMocStateKR {
    function docsToBtc(uint256) external view returns (uint256);
    function freeDoc() external view returns (uint256);
    function maxBProxBtcValue(bytes32) external view returns (uint256);
    function globalCoverage() external view returns (uint256);
    function absoluteMaxDoc() external view returns (uint256);
}

interface IMocInrateKR {
    function REDEEM_DOC_FEES_RBTC() external view returns (uint8);
    function calcCommissionValue(uint256 rbtcAmount, uint8 txType) external view returns (uint256);
}

interface IMocKR {
    function redeemFreeDoc(uint256 docAmount) external;
    function mintDoc(uint256 btcToMint) external payable;
    function mintBProx(bytes32 bucket, uint256 btcToMint) external payable;
    function redeemBProx(bytes32 bucket, uint256 bproxAmount) external;
    function bproxBalanceOf(bytes32 bucket, address account) external view returns (uint256);
}

interface IPriceFeedKR {
    function peek() external view returns (bytes32, bool);
}

interface IPoolKR {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function mintToTreasury(address[] calldata assets) external;
}

interface IRestoreKR {
    function restoreLendingApproval() external;
}

interface IVmStateKR {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

contract ZealynxKeeperRunDeployer is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

contract ZealynxKeeperRunBreakers is Test {
    uint256 internal constant FORK_BLOCK = 9_487_320;
    address internal constant DOC = 0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db;
    address internal constant ADOC = 0x3F04280C66314b78E9712A41BF8C1A214460cAa2; // LayerBank lRooDOC
    address internal constant POOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9; // ADOC.POOL()
    address internal constant MOC = 0xf773B590aF754D597770937Fa8ea7AbDf2668370; // MoC proxy
    address internal constant MOC_STATE = 0xb9C42EFc8ec54490a37cA91c423F7285Fa01e257;
    address internal constant MOC_INRATE = 0xc0f9B54c41E3d0587Ce0F7540738d8d649b0A3F3;
    address internal constant MOC_BTC_FEED = 0xe2927A0620b82A66D67F678FC9b826B0E01B1bFD;
    address internal constant MOC_TOKEN = 0x9AC7fE28967B30E3A4e6e03286d715b42B453D10; // MoCState.getMoCToken()
    bytes32 internal constant X2 = bytes32("X2");
    uint256 internal constant DOC_TOL_BPS = 200; // swapper-bot DOC_QUOTE_TOLERANCE_BPS default
    uint256 internal constant MIN = 25 ether;
    uint256 internal constant SUPPLY_CAP = 1_000_000 ether; // DOC reserve supply cap (config bits 116-151)
    IVmStateKR internal constant VMS = IVmStateKR(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint8 internal constant BEFORE = 0; // before the keeper's read, in the block it simulates in
    uint8 internal constant BETWEEN = 1; // after the keeper's simulation, before its send (front-run)

    // Outsider actions. None needs a row in the batch.
    uint8 internal constant A_NONE = 0;
    uint8 internal constant A_DONATE_DOC = 1; // DOC to both handlers and DcaManager
    uint8 internal constant A_DONATE_ADOC = 2; // aDOC to the LayerBank handler and DcaManager; supply onBehalfOf handler
    uint8 internal constant A_DONATE_RBTC = 3; // rBTC to both handlers (receive) and DcaManager (forced transfer)
    uint8 internal constant A_DONATE_MOC = 4; // MoC tokens to both handlers (MoC commission branch)
    uint8 internal constant A_RESTORE_APPROVAL = 5; // permissionless restoreLendingApproval()
    uint8 internal constant A_FILL_SUPPLY_CAP = 6; // supply DOC until the LayerBank DOC supply cap
    uint8 internal constant A_MINT_TO_TREASURY = 7; // permissionless Pool.mintToTreasury([DOC])
    uint8 internal constant A_TOUCH_RESERVE = 8; // 1 DOC supply: updates the reserve in this block
    uint8 internal constant A_MOC_REDEEM = 9; // redeemFreeDoc of the outsider's own 1,000 DOC
    uint8 internal constant A_MOC_MINT_DOC = 10; // mintDoc with 1 rBTC
    uint8 internal constant A_OUTSIDER_ROWS = 11; // create 2 rows per handler and delete one (id/index churn)
    uint8 internal constant A_ALL = 12; // every action above, in order
    uint8 internal constant ACTIONS = 13;

    DcaManager internal mgr;
    address internal bot;
    address internal outsider;
    address[2] internal handler; // docIdle, docLayerBank
    uint256[2] internal route = [uint256(0), 1];
    address[4] internal victim;
    uint64[][2] internal victimIds;
    uint64[][2] internal outsiderIds;

    struct Outcome {
        bool simOk; // the keeper's combined simulation passed
        bool combinedOk; // the combined send succeeded
        uint256 groupsBought; // groups bought in this run, combined or isolated
        uint256 capacityDrops; // groups the keeper's MoC free-DOC check kept out
        uint256[4] credited; // rBTC credited to each victim by this run
    }

    function setUp() public {
        if (DOC.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
        bot = makeAddr("keeper");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(bot));
        vm.setEnv("LENDING_PROTOCOL", "layerbank");
        ZealynxKeeperRunDeployer deployer = new ZealynxKeeperRunDeployer();
        DeployFinal.FinalStack memory s = deployer.deployStack(deployer.mainnetConfig());
        mgr = s.dcaManager;
        handler = [s.docIdle, s.docLayerBank];
        // Environment only: keep the fork-block BTC price valid (a fork gets no new publications).
        (bytes32 price, bool valid) = IPriceFeedKR(MOC_BTC_FEED).peek();
        require(valid, "feed valid at the fork block");
        vm.mockCall(MOC_BTC_FEED, abi.encodeWithSelector(IPriceFeedKR.peek.selector), abi.encode(price, true));
        outsider = makeAddr("outsider");
        vm.deal(outsider, 200 ether);
        for (uint256 h; h < 2; ++h) {
            for (uint256 j; j < 2; ++j) {
                victim[2 * h + j] = makeAddr(string.concat("victim", vm.toString(2 * h + j)));
                victimIds[h].push(_create(victim[2 * h + j], h, 100 ether, 400 ether));
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 TESTS
    //////////////////////////////////////////////////////////////*/

    /// Harness control: an owner edit between simulation and send is detected as a failed combined send, and the
    /// isolated recovery buys only the untouched group. Shows the run model reports a break when one happens.
    function test_05_controlOwnerEditIsDetected() public {
        IDcaManager.Batch[] memory groups;
        uint256 drops;
        (groups, drops) = _readAndQuote();
        assertEq(groups.length, 2, "both groups due");
        assertTrue(_simulate(groups), "simulation passes");
        _nextBlock();
        vm.prank(victim[0]);
        mgr.setSchedulePaused(DOC, victimIds[0][0], true);
        assertFalse(_send(groups), "combined send reverts");
        uint256 bought = _isolated(groups);
        assertEq(bought, 1, "only the untouched group buys in isolation");
        assertEq(mgr.getAccumulatedRbtcBalance(victim[1], DOC, 0), 0, "idle victim not bought");
        assertGt(mgr.getAccumulatedRbtcBalance(victim[2], DOC, 1), 0, "LayerBank victim bought");
    }

    /// Outcome differential: every outsider action, at both timings, leaves the keeper's run identical to the baseline:
    /// the combined send succeeds, no group is dropped, and every victim is credited the baseline rBTC (2-wei slack for
    /// batch-composition rounding when the outsider's own rows join the batch).
    function test_10_outsiderActionsLeaveTheRunUnchanged() public {
        uint256 snap = VMS.snapshotState();
        Outcome memory base = _run(A_NONE, BEFORE);
        VMS.revertToState(snap);
        assertTrue(base.combinedOk, "baseline combined send succeeds");
        assertEq(base.groupsBought, 2, "baseline buys both groups");
        for (uint256 i; i < 4; ++i) {
            assertGt(base.credited[i], 0, "baseline credits every victim");
        }
        for (uint8 a = 1; a < ACTIONS; ++a) {
            for (uint8 w; w < 2; ++w) {
                snap = VMS.snapshotState();
                Outcome memory o = _run(a, w);
                console2.log(
                    string.concat(
                        "action=",
                        _name(a),
                        " when=",
                        w == BEFORE ? "BEFORE" : "BETWEEN",
                        " combinedOk=",
                        o.combinedOk ? "1" : "0",
                        " groupsBought=",
                        vm.toString(o.groupsBought),
                        " capacityDrops=",
                        vm.toString(o.capacityDrops)
                    )
                );
                assertTrue(o.simOk, "simulation passes");
                assertTrue(o.combinedOk, "combined send succeeds");
                assertEq(o.groupsBought, 2, "both groups bought");
                assertEq(o.capacityDrops, 0, "no capacity drop");
                for (uint256 i; i < 4; ++i) {
                    assertApproxEqAbs(o.credited[i], base.credited[i], 2, "victim credit equals the baseline");
                }
                VMS.revertToState(snap);
            }
        }
    }

    /// Third-party lending state: no outsider action changes a victim's booked shares, so no victim row can be driven
    /// into the clamp or LendingHandler__ZeroShareValue by someone else.
    function test_11_victimSharesUntouchedByOutsiders() public {
        uint256[2] memory before = [
            ILendingHandler(handler[1]).getUserShares(victim[2]), ILendingHandler(handler[1]).getUserShares(victim[3])
        ];
        _act(A_ALL);
        assertEq(ILendingHandler(handler[1]).getUserShares(victim[2]), before[0], "victim 2 shares unchanged");
        assertEq(ILendingHandler(handler[1]).getUserShares(victim[3]), before[1], "victim 3 shares unchanged");
    }

    /// Supply cap: the fill is effective (a new LayerBank deposit reverts, the known KANN-L-04 effect on DOC), yet the
    /// keeper's purchase on the same handler is unaffected (purchases only withdraw).
    function test_12_supplyCapFillBlocksDepositsNotPurchases() public {
        _act(A_FILL_SUPPLY_CAP);
        address late = makeAddr("late");
        deal(DOC, late, 100 ether);
        vm.startPrank(late);
        IERC20(DOC).approve(handler[1], 100 ether);
        vm.expectRevert();
        mgr.createDcaSchedule(DOC, 100 ether, 100 ether, 7 days, 1);
        vm.stopPrank();
        Outcome memory o = _run(A_NONE, BEFORE);
        assertTrue(o.combinedOk, "purchase unaffected by the full cap");
        assertEq(o.groupsBought, 2, "both groups bought");
    }

    /// Gas margin. The keeper sends with min(1.2 x estimate, block gas limit). For every outsider action at both timings
    /// and for the combined call and each group alone, the send needs no more than 1.2 x the estimate. Run with
    /// --isolate so each call is its own transaction (intrinsic gas, cold access, per-transaction SSTORE originals).
    function test_20_gasMarginHoldsUnderOutsiderActions() public {
        uint256 worstRatioBps;
        int256 worstDelta;
        for (uint8 scope; scope < 3; ++scope) {
            for (uint8 a; a < ACTIONS; ++a) {
                for (uint8 w; w < 2; ++w) {
                    uint256 snap = VMS.snapshotState();
                    if (w == BEFORE) _act(a);
                    (IDcaManager.Batch[] memory groups,) = _readAndQuote();
                    if (scope > 0) groups = _alone(groups, scope - 1);
                    (bool simOk, uint256 simGas) = _gasOf(groups, true);
                    require(simOk, "simulation passes");
                    _nextBlock();
                    if (w == BETWEEN) _act(a);
                    (bool sendOk, uint256 sendGas) = _gasOf(groups, false);
                    require(sendOk, "send succeeds with unbounded gas");
                    uint256 ratioBps = sendGas * 10_000 / simGas;
                    int256 delta = int256(sendGas) - int256(simGas);
                    console2.log(
                        string.concat(
                            "scope=",
                            scope == 0 ? "combined" : (scope == 1 ? "idle" : "layerbank"),
                            " action=",
                            _name(a),
                            " when=",
                            w == BEFORE ? "BEFORE" : "BETWEEN",
                            " sim=",
                            vm.toString(simGas),
                            " send=",
                            vm.toString(sendGas),
                            " ratioBps=",
                            vm.toString(ratioBps)
                        )
                    );
                    if (ratioBps > worstRatioBps) worstRatioBps = ratioBps;
                    if (delta > worstDelta) worstDelta = delta;
                    assertLe(sendGas * 10, simGas * 12, "send fits the keeper's 1.2x limit");
                    VMS.revertToState(snap);
                }
            }
        }
        console2.log("worst send/estimate ratio (bps)", worstRatioBps);
        console2.log("worst send - estimate (gas)", worstDelta);
    }

    /// PASHOV-L20 outsider trigger. MoC redeems at most freeDoc, and the keeper keeps out any DOC group that does not fit
    /// it. At the fork block freeDoc equals the DOC total supply (all DOC sits in bucket C0), and MoC refuses leveraged
    /// (BTCx) minting, the one public call that moved C0 DOC without burning it. Minting and burning DOC move freeDoc and
    /// the supply together. The DOC a keeper group redeems is itself part of the supply, so no outsider can push the
    /// keeper's DOC groups out of MoC capacity while leveraged minting stays disabled.
    function test_30_mocCapacityCannotBeDrainedByOutsiders() public {
        uint256 f0 = IMocStateKR(MOC_STATE).freeDoc();
        uint256 maxBtcx = IMocStateKR(MOC_STATE).maxBProxBtcValue(X2);
        console2.log("freeDoc at fork block (DOC wei)", f0);
        console2.log("DOC totalSupply (wei)", IERC20(DOC).totalSupply());
        console2.log("maxBProxBtcValue(X2) (rBTC wei)", maxBtcx);
        assertEq(f0, IERC20(DOC).totalSupply(), "all DOC is free (bucket C0)");
        // The capacity-moving call is closed.
        vm.deal(outsider, maxBtcx * 2);
        vm.prank(outsider);
        vm.expectRevert(bytes("Mint Leveraged position is disabled. See: http://bit.ly/3XPiKUA"));
        IMocKR(MOC).mintBProx{value: maxBtcx * 11 / 10}(X2, maxBtcx);
        // Real DOC minted with rBTC and burnt again: freeDoc tracks the supply both ways.
        vm.startPrank(outsider);
        IMocKR(MOC).mintDoc{value: 1.01 ether}(1 ether);
        uint256 minted = IERC20(DOC).balanceOf(outsider);
        assertGt(minted, 0, "DOC minted");
        assertEq(IMocStateKR(MOC_STATE).freeDoc(), IERC20(DOC).totalSupply(), "freeDoc == supply after mint");
        IMocKR(MOC).redeemFreeDoc(minted);
        vm.stopPrank();
        assertEq(IERC20(DOC).balanceOf(outsider), 0, "all minted DOC burnt");
        assertEq(IMocStateKR(MOC_STATE).freeDoc(), IERC20(DOC).totalSupply(), "freeDoc == supply after burn");
        // The keeper's capacity check keeps both groups.
        Outcome memory o = _run(A_NONE, BEFORE);
        assertEq(o.capacityDrops, 0, "no capacity drop");
        assertEq(o.groupsBought, 2, "both groups bought");
    }

    /*//////////////////////////////////////////////////////////////
                              KEEPER MODEL
    //////////////////////////////////////////////////////////////*/

    function _run(uint8 action, uint8 when) internal returns (Outcome memory o) {
        if (when == BEFORE) _act(action);
        IDcaManager.Batch[] memory groups;
        (groups, o.capacityDrops) = _readAndQuote();
        if (groups.length == 0) {
            _credited(o);
            return o;
        }
        o.simOk = _simulate(groups);
        _nextBlock();
        if (when == BETWEEN) _act(action);
        if (o.simOk) {
            o.combinedOk = _send(groups);
            if (o.combinedOk) o.groupsBought = groups.length;
        }
        if (!o.combinedOk && groups.length > 1) {
            uint256 dropsBefore = _capacityDrops(groups);
            o.capacityDrops += dropsBefore;
            o.groupsBought = _isolated(groups);
        }
        _credited(o);
    }

    /// Isolated recovery: re-read the MoC limits over the group list, then re-quote, simulate and send each fitting group
    /// once.
    function _isolated(IDcaManager.Batch[] memory groups) internal returns (uint256 bought) {
        bool[] memory fits = _fits(groups);
        for (uint256 h; h < groups.length; ++h) {
            if (!fits[h]) continue;
            IDcaManager.Batch[] memory one = new IDcaManager.Batch[](1);
            one[0] = groups[h];
            one[0].minRbtcOut = _mocMin(groups[h].quotedStablecoinIn);
            if (_simulate(one) && _send(one)) ++bought;
        }
    }

    function _readAndQuote() internal view returns (IDcaManager.Batch[] memory groups, uint256 drops) {
        IDcaManager.Batch[] memory all = new IDcaManager.Batch[](2);
        uint256 n;
        for (uint256 h; h < 2; ++h) {
            IDcaManager.Batch memory b = _quote(h);
            if (b.scheduleIds.length > 0) all[n++] = b;
        }
        assembly {
            mstore(all, n)
        }
        bool[] memory fits = _fits(all);
        groups = new IDcaManager.Batch[](n);
        uint256 k;
        for (uint256 i; i < n; ++i) {
            if (fits[i]) groups[k++] = all[i];
            else ++drops;
        }
        assembly {
            mstore(groups, k)
        }
    }

    /// fitFreeDocCapacity: the running total of kept DOC inputs must stay within MoC freeDoc.
    function _fits(IDcaManager.Batch[] memory groups) internal view returns (bool[] memory fits) {
        uint256 remaining = IMocStateKR(MOC_STATE).freeDoc();
        fits = new bool[](groups.length);
        for (uint256 i; i < groups.length; ++i) {
            uint256 input = groups[i].quotedStablecoinIn;
            if (input > 0 && input <= remaining) {
                remaining -= input;
                fits[i] = true;
            }
        }
    }

    function _capacityDrops(IDcaManager.Batch[] memory groups) internal view returns (uint256 drops) {
        bool[] memory fits = _fits(groups);
        for (uint256 i; i < fits.length; ++i) {
            if (!fits[i]) ++drops;
        }
    }

    /// The keeper's row read: every row that exists, is not paused, is funded for one purchase and is due.
    function _quote(uint256 h) internal view returns (IDcaManager.Batch memory b) {
        uint256 total = victimIds[h].length + outsiderIds[h].length;
        uint64[] memory ids = new uint64[](total);
        uint256 n;
        uint256 sum;
        for (uint256 i; i < total; ++i) {
            uint64 id = i < victimIds[h].length ? victimIds[h][i] : outsiderIds[h][i - victimIds[h].length];
            (bool ok, uint256 amount) = _due(id);
            if (!ok) continue;
            ids[n++] = id;
            sum += amount;
        }
        assembly {
            mstore(ids, n)
        }
        b = IDcaManager.Batch({
            scheduleIds: ids, token: DOC, routeIndex: route[h], minRbtcOut: 0, quotedStablecoinIn: sum
        });
        if (sum > 0) b.minRbtcOut = _mocMin(sum);
    }

    function _mocMin(uint256 docIn) internal view returns (uint256) {
        uint256 btc = IMocStateKR(MOC_STATE).docsToBtc(docIn);
        uint256 out =
            btc - IMocInrateKR(MOC_INRATE).calcCommissionValue(btc, IMocInrateKR(MOC_INRATE).REDEEM_DOC_FEES_RBTC());
        return out * (10_000 - DOC_TOL_BPS) / 10_000;
    }

    function _due(uint64 id) internal view returns (bool, uint256) {
        try mgr.getDcaSchedule(DOC, id) returns (IDcaManager.DcaSchedule memory d) {
            if (d.paused || d.purchaseAmount > d.tokenBalance) return (false, 0);
            if (
                d.cadenceAnchor != 0
                    && block.timestamp - (block.timestamp % 1 days) < d.cadenceAnchor + d.purchasePeriod
            ) {
                return (false, 0);
            }
            return (true, d.purchaseAmount);
        } catch {
            return (false, 0);
        }
    }

    function _simulate(IDcaManager.Batch[] memory groups) internal returns (bool ok) {
        uint256 snap = VMS.snapshotState();
        vm.prank(bot);
        (ok,) = address(mgr).call(abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (groups)));
        VMS.revertToState(snap);
    }

    function _send(IDcaManager.Batch[] memory groups) internal returns (bool ok) {
        vm.prank(bot);
        (ok,) = address(mgr).call(abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (groups)));
    }

    /// Gas of one keeper call; `revertAfter` makes it a simulation.
    function _gasOf(IDcaManager.Batch[] memory groups, bool revertAfter) internal returns (bool ok, uint256 used) {
        uint256 snap = VMS.snapshotState();
        bytes memory data = abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (groups));
        vm.prank(bot);
        uint256 g0 = gasleft();
        (ok,) = address(mgr).call(data);
        used = g0 - gasleft();
        if (revertAfter) VMS.revertToState(snap);
    }

    function _alone(IDcaManager.Batch[] memory groups, uint256 h)
        internal
        pure
        returns (IDcaManager.Batch[] memory one)
    {
        one = new IDcaManager.Batch[](1);
        one[0] = groups[h];
    }

    function _credited(Outcome memory o) internal view {
        for (uint256 i; i < 4; ++i) {
            o.credited[i] = mgr.getAccumulatedRbtcBalance(victim[i], DOC, route[i / 2]);
        }
    }

    function _nextBlock() internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 30);
    }

    /*//////////////////////////////////////////////////////////////
                                OUTSIDER
    //////////////////////////////////////////////////////////////*/

    function _act(uint8 a) internal {
        if (a == A_NONE) return;
        if (a == A_ALL) {
            for (uint8 i = 1; i < A_ALL; ++i) {
                _act(i);
            }
            return;
        }
        if (a == A_DONATE_DOC) {
            deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + 3_000 ether);
            vm.startPrank(outsider);
            IERC20(DOC).transfer(handler[0], 1_000 ether);
            IERC20(DOC).transfer(handler[1], 1_000 ether);
            IERC20(DOC).transfer(address(mgr), 1_000 ether);
            vm.stopPrank();
        } else if (a == A_DONATE_ADOC) {
            deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + 3_000 ether);
            vm.startPrank(outsider);
            IERC20(DOC).approve(POOL, 3_000 ether);
            IPoolKR(POOL).supply(DOC, 2_500 ether, outsider, 0);
            IERC20(ADOC).transfer(handler[1], 1_000 ether);
            IERC20(ADOC).transfer(address(mgr), 1_000 ether);
            IPoolKR(POOL).supply(DOC, 500 ether, handler[1], 0);
            vm.stopPrank();
        } else if (a == A_DONATE_RBTC) {
            vm.startPrank(outsider);
            (bool ok0,) = handler[0].call{value: 1 ether}("");
            (bool ok1,) = handler[1].call{value: 1 ether}("");
            require(ok0 && ok1, "rBTC donation");
            vm.deal(address(mgr), address(mgr).balance + 1 ether); // a forced transfer (selfdestruct) it cannot refuse
            vm.stopPrank();
        } else if (a == A_DONATE_MOC) {
            deal(MOC_TOKEN, outsider, 2_000_000 ether);
            vm.startPrank(outsider);
            IERC20(MOC_TOKEN).transfer(handler[0], 1_000_000 ether);
            IERC20(MOC_TOKEN).transfer(handler[1], 1_000_000 ether);
            vm.stopPrank();
        } else if (a == A_RESTORE_APPROVAL) {
            vm.prank(outsider);
            IRestoreKR(handler[1]).restoreLendingApproval();
        } else if (a == A_FILL_SUPPLY_CAP) {
            _fillSupplyCap();
        } else if (a == A_MINT_TO_TREASURY) {
            address[] memory assets = new address[](1);
            assets[0] = DOC;
            vm.prank(outsider);
            IPoolKR(POOL).mintToTreasury(assets);
        } else if (a == A_TOUCH_RESERVE) {
            deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + 1 ether);
            vm.startPrank(outsider);
            IERC20(DOC).approve(POOL, 1 ether);
            // Under a full cap (A_ALL) the touch reverts; the reserve was then touched by the fill itself.
            try IPoolKR(POOL).supply(DOC, 1 ether, outsider, 0) {} catch {}
            vm.stopPrank();
        } else if (a == A_MOC_REDEEM) {
            deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + 1_000 ether);
            vm.prank(outsider);
            IMocKR(MOC).redeemFreeDoc(1_000 ether);
        } else if (a == A_MOC_MINT_DOC) {
            vm.prank(outsider);
            IMocKR(MOC).mintDoc{value: 1.01 ether}(1 ether);
        } else if (a == A_OUTSIDER_ROWS) {
            for (uint256 h; h < 2; ++h) {
                // Under a full cap (A_ALL) the LayerBank creates revert; the idle ones still churn ids.
                uint64 first = _tryCreate(outsider, h, MIN, MIN);
                uint64 second = _tryCreate(outsider, h, MIN, MIN);
                if (first != 0) {
                    (uint64[] memory ids,) = mgr.getDcaSchedules(outsider, DOC);
                    uint256 index;
                    for (uint256 i; i < ids.length; ++i) {
                        if (ids[i] == first) index = i;
                    }
                    vm.prank(outsider);
                    mgr.deleteDcaSchedule(DOC, first, index);
                }
                if (second != 0) outsiderIds[h].push(second);
            }
        }
    }

    function _fillSupplyCap() internal {
        uint256 room = SUPPLY_CAP - IERC20(ADOC).totalSupply();
        deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + room);
        vm.startPrank(outsider);
        IERC20(DOC).approve(POOL, room);
        // accruedToTreasury also counts toward the cap: back off until the supply fits.
        uint256 amount = room - 1 ether;
        bool filled;
        for (uint256 i; i < 12 && !filled; ++i) {
            try IPoolKR(POOL).supply(DOC, amount, outsider, 0) {
                filled = true;
            } catch {
                amount -= 100 ether * (i + 1);
            }
        }
        require(filled, "cap fill");
        // Non-vacuity: the cap is reached within 1,000 DOC.
        deal(DOC, outsider, IERC20(DOC).balanceOf(outsider) + 1_000 ether);
        IERC20(DOC).approve(POOL, 1_000 ether);
        (bool more,) = POOL.call(abi.encodeCall(IPoolKR.supply, (DOC, 1_000 ether, outsider, uint16(0))));
        require(!more, "cap reached");
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _create(address user, uint256 h, uint256 purchase, uint256 deposit) internal returns (uint64) {
        deal(DOC, user, IERC20(DOC).balanceOf(user) + deposit);
        vm.startPrank(user);
        IERC20(DOC).approve(handler[h], deposit);
        mgr.createDcaSchedule(DOC, deposit, purchase, 7 days, route[h]);
        vm.stopPrank();
        return uint64(mgr.getSchedulesCreatedCount());
    }

    function _tryCreate(address user, uint256 h, uint256 purchase, uint256 deposit) internal returns (uint64) {
        deal(DOC, user, IERC20(DOC).balanceOf(user) + deposit);
        vm.startPrank(user);
        IERC20(DOC).approve(handler[h], deposit);
        (bool ok,) =
            address(mgr).call(abi.encodeCall(IDcaManager.createDcaSchedule, (DOC, deposit, purchase, 7 days, route[h])));
        vm.stopPrank();
        return ok ? uint64(mgr.getSchedulesCreatedCount()) : 0;
    }

    function _name(uint8 a) internal pure returns (string memory) {
        string[13] memory n = [
            "NONE",
            "DONATE_DOC",
            "DONATE_ADOC",
            "DONATE_RBTC",
            "DONATE_MOC",
            "RESTORE_APPROVAL",
            "FILL_SUPPLY_CAP",
            "MINT_TO_TREASURY",
            "TOUCH_RESERVE",
            "MOC_REDEEM",
            "MOC_MINT_DOC",
            "OUTSIDER_ROWS",
            "ALL"
        ];
        return n[a];
    }
}
