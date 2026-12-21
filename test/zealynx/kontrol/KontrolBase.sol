// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {OperationsAdmin} from "../../../src/OperationsAdmin.sol";
import {IPurchaseFees} from "../../../src/interfaces/IPurchaseFees.sol";
import {IdleDocHandlerMoc} from "../../../src/idle/IdleDocHandlerMoc.sol";
import {LayerBankDocHandlerMoc} from "../../../src/layerbank/LayerBankDocHandlerMoc.sol";
import {MockStablecoin} from "../../mocks/MockStablecoin.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "../../mocks/MockLayerBank.sol";
import {MockMocProxy} from "../../mocks/MockMocProxy.sol";

/**
 * @dev Zealynx Kontrol harness (test-only). A concrete, reachable start state built
 *      only through real entry points: one DOC token on an idle route (0) and a LayerBank lending route
 *      (1), two users with a schedule on each route, one executed batch on each route (cadence anchors
 *      set, claimable rBTC credited), then LayerBank index growth (interest accrued) and two days of time
 *      (every schedule due again). The protected window is NOT active at the end of setUp.
 *
 *      Ids: 1 = ALICE idle, 2 = ALICE lending, 3 = BOB idle, 4 = BOB lending.
 *      Everything in setUp is concrete: block and time are fixed before the first deployment so no
 *      deployed immutable depends on a symbolic environment value.
 */
abstract contract KontrolBase is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant T0 = 1767603600; // Monday 2026-01-05 09:00 UTC
    uint256 internal constant B0 = 1000;
    uint256 internal constant N = 2000; // activation block used by the window proofs

    address internal constant OWNER = address(0x10000);
    address internal constant SWAPPER = address(0x20000);
    address internal constant FEE_COLLECTOR = address(0x30000);
    address internal constant ALICE = address(0x40000);
    address internal constant BOB = address(0x50000);

    MockStablecoin internal doc;
    OperationsAdmin internal ops;
    DcaManager internal dca;
    MockLayerBankAToken internal aToken;
    MockLayerBankPool internal pool;
    MockMocProxy internal moc;
    IdleDocHandlerMoc internal idle;
    LayerBankDocHandlerMoc internal lb;

    function setUp() public virtual {
        vm.warp(T0);
        vm.roll(B0);

        doc = new MockStablecoin(address(this));
        ops = new OperationsAdmin(OWNER);
        dca = new DcaManager(address(ops), 1 days, 10, OWNER);

        aToken = new MockLayerBankAToken(address(doc));
        pool = new MockLayerBankPool(aToken);
        aToken.setPool(address(pool));
        aToken.setNormalizedIncome(RAY, true);

        moc = new MockMocProxy(address(doc));
        vm.deal(address(moc), 100 ether);

        IPurchaseFees.FeeSettings memory fees =
            IPurchaseFees.FeeSettings({minFeeRate: 100, maxFeeRate: 100, feePurchaseLowerBound: 0});
        idle = new IdleDocHandlerMoc(address(dca), address(doc), FEE_COLLECTOR, address(moc), fees, OWNER);
        lb = new LayerBankDocHandlerMoc(
            address(dca), address(doc), address(aToken), FEE_COLLECTOR, address(moc), fees, OWNER
        );

        vm.startPrank(OWNER);
        ops.registerRoute(1, true);
        ops.assignHandler(address(doc), 0, address(idle));
        ops.assignHandler(address(doc), 1, address(lb));
        ops.addSwapper(SWAPPER);
        dca.setTokenMinPurchaseAmount(address(doc), 10e18);
        vm.stopPrank();

        // Mock adapter, as in the repo's unit tests (DcaManagerBatchHandlersTest.t.sol:60): the real MoC
        // burns DOC from the caller, the mock pulls it with transferFrom, so each handler approves it.
        vm.prank(address(idle));
        doc.approve(address(moc), type(uint256).max);
        vm.prank(address(lb));
        doc.approve(address(moc), type(uint256).max);

        _fundAndCreate(ALICE);
        _fundAndCreate(BOB);

        // One executed batch per route: anchors move off zero and both users hold claimable rBTC.
        uint64[] memory idleIds = new uint64[](2);
        idleIds[0] = 1;
        idleIds[1] = 3;
        uint64[] memory lendIds = new uint64[](2);
        lendIds[0] = 2;
        lendIds[1] = 4;
        vm.startPrank(SWAPPER);
        dca.batchBuyRbtc(IDcaManager.Batch(idleIds, address(doc), 0, 0, 0));
        dca.batchBuyRbtc(IDcaManager.Batch(lendIds, address(doc), 1, 0, 0));
        vm.stopPrank();

        // Index growth: 20% on LayerBank, so both lending users have accrued interest.
        aToken.setNormalizedIncome(RAY + RAY / 5, true);

        // Two days later every schedule is due again.
        vm.warp(T0 + 2 days);
        vm.roll(B0 + 100);
    }

    function _fundAndCreate(address user) internal {
        doc.mint(user, 10_000e18);
        vm.startPrank(user);
        // Standing approvals, as the dApp grants them: a third party must never be able to use them.
        doc.approve(address(idle), type(uint256).max);
        doc.approve(address(lb), type(uint256).max);
        dca.createDcaSchedule(address(doc), 1_000e18, 100e18, 1 days, 0);
        dca.createDcaSchedule(address(doc), 1_000e18, 100e18, 2 days, 1);
        vm.stopPrank();
    }

    function _activateAt(uint256 blockNumber) internal {
        vm.roll(blockNumber);
        vm.prank(SWAPPER);
        dca.activateProtectedPurchaseWindow();
    }

    function _ids(address user) internal view returns (uint64[] memory ids) {
        (ids,) = dca.getDcaSchedules(user, address(doc));
    }

    function _pair(address t0, uint256 r0, address t1, uint256 r1)
        internal
        pure
        returns (address[] memory tokens, uint256[] memory routes)
    {
        tokens = new address[](2);
        routes = new uint256[](2);
        tokens[0] = t0;
        tokens[1] = t1;
        routes[0] = r0;
        routes[1] = r1;
    }
}
