// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import {Test} from "forge-std/Test.sol";
import {Handlers} from "test/fizz/handlers/Handlers.sol";
import {ZealynxHandler} from "test/fizz/handlers/ZealynxHandler.sol";

/// @notice ZEALYNX (test-only): deterministic controls for the same-handler batches (X1, X2) and SP-78,
///         outside the engines. Repeated buyer A (two fee tiers) plus buyer B on one route,
///         split so A has a row in each batch.
contract ZealynxSameHandlerTest is Test, Handlers, ZealynxHandler {
    modifier asActor() override {
        vm.startPrank(actor);
        _;
        vm.stopPrank();
    }

    function setUp() public {
        vm.roll(1);
        vm.warp(1);
        setup();
    }

    function _seed(uint256 r) internal {
        setCurrentActor(0);
        dcaManager_createDcaSchedule_clamped(r, 2_000 ether, 100 ether, 1);
        dcaManager_createDcaSchedule_clamped(r, 6_000 ether, 1_700 ether, 1);
        setCurrentActor(1);
        dcaManager_createDcaSchedule_clamped(r, 3_000 ether, 400 ether, 1);
        setCurrentActor(0);
        env_skipDays(1, 0);
    }

    function _same(uint256 r) internal {
        _seed(r);
        uint256 c0 = wx_sameHandlerChecked;
        uint256 s0 = wx_sameHandlerSplitBuyer;
        uint256 v0 = wx_sameHandlerVarFee;
        // rows [A1, A2, B]; mask 0b010 sends A2 to batch B: A is split across both batches.
        zealynx_acrossSameHandlerTwice(r, 0, 0x2, 0, false, false);
        assertEq(wx_ok, 1, "same-handler call reverted");
        assertGt(wx_sameHandlerChecked, c0, "SP-78 did not check the same-handler route");
        assertGt(wx_sameHandlerSplitBuyer, s0, "buyer not split across the two batches");
        assertGt(wx_sameHandlerVarFee, v0, "no variable-fee same-handler check");
    }

    function test_x1_idleMoc() public {
        _same(0);
    }

    function test_x1_layerBankMoc() public {
        _same(1);
    }

    function test_x1_idleDex() public {
        _same(3);
    }

    function test_x1_layerBankDex() public {
        _same(4);
    }

    function test_x1_withThirdRoute() public {
        _seed(1);
        _seed(4);
        zealynx_acrossSameHandlerTwice(1, 0, 0x2, 4, true, false);
        assertEq(wx_ok, 1, "three-batch call reverted");
        assertGe(wx_routeChecked, 2, "both routes not checked");
    }

    /// @dev X2: the same schedule in both batches. Record whether the contract accepts it; if it does,
    ///      the suite's SP-27 / GL-17 must hold (they run inside the call).
    function test_x2_dupRowAcrossBatches() public {
        _seed(1);
        zealynx_acrossSameHandlerTwice(1, 0, 0x2, 0, false, true);
        assertEq(wx_dupRowBuilt, 1);
        emit log_named_uint("dup row accepted (1) / rejected (0)", wx_dupRowOk);
        emit log_named_uint("reverted", wx_reverted);
    }

    /// @dev Regression for SP-28 with two batches on one MoC handler in one `batchBuyRbtcAcrossHandlers`
    ///      call (shrunk Echidna counterexample, zero delays). Each batch redeems DOC on MoC separately and
    ///      each redemption floors rBTC, so the route's credit can sit up to one rBTC wei per batch below
    ///      nominal/price. Before ZEALYNX-FIX, SP-28 allowed one wei per route and failed here by 19 wei of
    ///      DOC although each batch spent exactly its nominal amount.
    function test_SP28_twoBatchesOneMocHandler() public {
        adv_createLiveness(
            14131072075254882606159813610168090265490856670640130132731,
            4211578202842161463953170506037060986377117424155234118,
            581112170806930602884705802560426968833890330278935,
            948248961546734965088887609654701581443953
        );
        dcaManager_createDcaSchedule_clamped(757826, 549406660776464025756147485264444675916502047272, 1676, 0);
        zealynx_acrossSameHandlerTwice(
            472273559451232506561647063830939585510546,
            275017360672613689186877639007270894284657493375700401964,
            0,
            0,
            false,
            false
        );
    }
}
