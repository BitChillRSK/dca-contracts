// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {ZealynxSixHandlers} from "./ZealynxSixHandlers.sol";

/// @notice ZEALYNX (test-only): deterministic reachability control for the 6-decimal USDT0 harness.
///         Each test drives the engine entry points directly along the shortest valid sequence to
///         the state the engines must reach, and asserts the witness counters moved.
contract ZealynxSixControl is Test, ZealynxSixHandlers {
    function setUp() public {
        vm.warp(30 days + 1);
        vm.roll(1000);
        _setup();
    }

    /// @dev Actor 0 holds two LayerBank rows (repeated buyer) on both sides of the 250e6 fee bound;
    ///      actor 1 one LayerBank row; three idle rows across all actors.
    function _seed() internal {
        // Period seed 0 maps to 1 day (clamp 1..7); deposit and purchase seeds map to seed + 25e6.
        six_create(0, 1, 2_000e6, 100e6, 0); // LayerBank, 125e6 per row (max fee band)
        six_create(0, 1, 6_000e6, 1_700e6, 0); // LayerBank, 1,725e6 per row (tapered fee)
        six_create(1, 1, 3_000e6, 400e6, 0); // LayerBank, 425e6 per row
        six_create(0, 0, 2_000e6, 100e6, 0); // idle
        six_create(2, 0, 9_000e6, 3_000e6, 0); // idle
        six_create(1, 0, 1_000e6, 300e6, 0); // idle
        assertEq(tracked.length, 6, "seed: six schedules");
    }

    function test_six_singleLayerBank() public {
        _seed();
        six_batch(1, 0, 0, 0, 0);
        assertEq(w6_batchOk, 1, "batch ok");
        assertEq(w6_okLending, 1, "lending");
        assertEq(w6_okRepeatedBuyer, 1, "repeated buyer");
        assertEq(w6_okVarFee, 1, "variable fee rows");
        assertEq(w6_creditChecked, 1, "credits checked");
        assertEq(w6_clampPredicted, 0, "no clamp");
    }

    function test_six_singleIdle() public {
        _seed();
        six_batch(0, 0, 0, 0, 0);
        assertEq(w6_batchOk, 1, "batch ok");
        assertEq(w6_okVarFee, 1, "variable fee rows");
        assertEq(w6_creditChecked, 1, "credits checked");
    }

    function test_six_sameHandlerTwice() public {
        _seed();
        six_batch(1, 0, 1, 0x2, 0); // row 1 to batch B, rows 0 and 2 stay in A
        assertEq(w6_okSameHandlerTwice, 1, "same handler twice");
        assertEq(w6_creditChecked, 1, "credits checked once per route");
    }

    function test_six_bothRoutes() public {
        _seed();
        six_batch(0, 0, 2, 0, 0);
        assertEq(w6_okBothRoutes, 1, "both routes");
        assertEq(w6_creditChecked, 2, "credits checked on both routes");
    }

    /// @dev Venue below the oracle floor: the batch must revert, and SIX-LIVE must not fire.
    function test_six_floorBinds() public {
        _seed();
        six_setDexPrice(53_000 - 48_000); // clamp maps this to 53,000
        six_setOraclePrice(48_000 - 48_000); // 48,000
        six_batch(1, 0, 0, 0, 0);
        assertEq(w6_batchOk, 0, "no batch");
        assertEq(w6_floorRevert, 1, "floor revert witnessed");
    }

    /// @dev Venue 0.5% above the floor: the batch must succeed and record a near-binding floor.
    function test_six_floorNearBinding() public {
        _seed();
        // floor per USD = 0.97/oracle; venue = 0.997/dex. dex = 51,000, oracle = 50,000 -> venue/floor ~ 1.0077.
        six_setDexPrice(51_000 - 48_000);
        six_setOraclePrice(50_000 - 48_000);
        six_batch(0, 0, 2, 0, 0);
        assertEq(w6_batchOk, 1, "batch ok");
        assertEq(w6_floorNearBinding, 2, "near-binding floor on both routes");
    }

    /// @dev Keeper quote 0.5% under the venue: succeeds and the output covers it (seed 3·k -> 9,900 + k bps).
    function test_six_quoteSlack() public {
        _seed();
        six_batch(0, 0, 2, 0, 3 * 50 + 1); // 9,950 bps on both routes
        assertEq(w6_batchOk, 1, "batch ok");
        assertEq(w6_quoted, 1, "quoted batch");
    }

    /// @dev Keeper quote 0.5% above the venue: the batch must revert, and SIX-LIVE must not fire.
    function test_six_quoteBinds() public {
        _seed();
        six_batch(1, 0, 1, 0x2, 3 * 150 + 1); // 10,050 bps, LayerBank split in two batches
        assertEq(w6_batchOk, 0, "no batch");
        assertEq(w6_quoteRevert, 1, "quote revert witnessed");
    }

    function test_six_lifecycle() public {
        _seed();
        six_batch(0, 0, 2, 0, 0);
        six_skipDays(1);
        six_bumpIndex(200);
        six_withdrawInterest(0);
        assertEq(w6_interestPaid, 1, "interest paid");
        six_bumpIndex(300);
        // tracked[0] holds 1,900e6 after one 125e6 buy; ~3% interest on ~6,200e6 funds another buy.
        uint256 acc = dcaManager.getAccruedInterest(actors[0], address(usdt0), 1);
        six_topUpFromInterest(0, acc - 1); // clamp maps acc - 1 to acc
        assertEq(w6_topUp, 1, "top-up");
        six_batch(1, 0, 1, 0x4, 0);
        assertEq(w6_okSameHandlerTwice, 1, "split after index growth");
        six_withdraw(2, 77e6);
        six_delete(0);
        six_claim(0);
        six_claim(1);
        assertEq(w6_claimPaid, 2, "claims");
        six_exitShares(1);
        six_skipDays(2);
        six_batch(0, 0, 0, 0, 0);
        assertEq(w6_batchOk, 3, "three batches");
    }
}
