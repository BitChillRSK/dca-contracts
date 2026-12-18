// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import {FoundryTester} from "test/fizz/FoundryTester.sol";

/// @notice ZEALYNX (test-only): deterministic reachability control for Fizz SP-31.
///         One batch on a route holds a repeated buyer whose two rows sit in different fee tiers
///         (below and above the 250-token variable-fee lower bound), plus a second buyer. The SP-31
///         check must complete on it and the witness counters must move. Under a planted
///         misallocation of rBTC between rows, the same sequence must fail with an SP-31 message.
contract ZealynxReachSP31 is FoundryTester {
    function _seedRoute(uint256 r) internal {
        setCurrentActor(0);
        dcaManager_createDcaSchedule_clamped(r, 2_000 ether, 100 ether, 1); // A1: max-rate tier
        dcaManager_createDcaSchedule_clamped(r, 6_000 ether, 1_700 ether, 1); // A2: variable tier
        setCurrentActor(1);
        dcaManager_createDcaSchedule_clamped(r, 3_000 ether, 400 ether, 1); // B: variable tier
        setCurrentActor(0);
        env_skipDays(1, 0);
    }

    function _assertMoved(uint256 c0, uint256 rep0, uint256 var0, uint256 dx0) internal {
        assertGt(w31_checked, c0, "SP-31 check did not complete");
        assertGt(w31_repeated, rep0, "no repeated-buyer SP-31 check");
        assertGt(w31_varFeeDistinct, var0, "no variable-fee SP-31 check");
        assertGt(w31_distinctX, dx0, "no distinct-x SP-31 check");
    }

    function _reach(uint256 r) internal {
        _seedRoute(r);
        (uint256 c0, uint256 rep0, uint256 var0, uint256 dx0) =
            (w31_checked, w31_repeated, w31_varFeeDistinct, w31_distinctX);
        dcaManager_batchBuyRbtc_clamped(r, 0, 0);
        _assertMoved(c0, rep0, var0, dx0);
    }

    function test_routeTable() public {
        assertTrue(!routes[0].lending && !routes[0].dex, "k0 DOC idle MoC");
        assertTrue(routes[1].lending && !routes[1].dex, "k1 DOC LayerBank MoC");
        assertTrue(routes[2].lending && !routes[2].dex, "k2 DOC Sovryn MoC");
        assertTrue(!routes[3].lending && routes[3].dex, "k3 USDRIF idle Dex");
        assertTrue(routes[4].lending && routes[4].dex, "k4 USDRIF LayerBank Dex");
    }

    function test_reach_idleMoc() public {
        _reach(0);
    }

    function test_reach_layerBankMoc() public {
        _reach(1);
    }

    function test_reach_idleDex() public {
        _reach(3);
    }

    function test_reach_layerBankDex() public {
        _reach(4);
    }

    /// @dev Across-handler call: LayerBank MoC and LayerBank Dex in one transaction.
    function test_reach_acrossLayerBank() public {
        _seedRoute(1);
        _seedRoute(4);
        (uint256 c0, uint256 rep0, uint256 var0, uint256 dx0) =
            (w31_checked, w31_repeated, w31_varFeeDistinct, w31_distinctX);
        uint256 a0 = w31_acrossRepeated;
        dcaManager_batchBuyRbtcAcrossHandlers_clamped((1 << 1) | (1 << 4), 0);
        _assertMoved(c0, rep0, var0, dx0);
        assertGt(w31_acrossRepeated, a0, "no across-handler repeated-buyer SP-31 check");
    }
}
