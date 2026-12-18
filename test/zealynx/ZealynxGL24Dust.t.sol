// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {FoundryTester} from "test/fizz/FoundryTester.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {stdError} from "forge-std/StdError.sol";

/// @notice ZEALYNX (test-only): pins the GL-24 counterexample Medusa found (three calls, shrunk). Alice
///         deposits 25e18 + 1 DOC on LayerBank at index ~1.0000000396 RAY; one 25e18 purchase burns
///         ceil(25e18 * RAY / index) shares, which is all of them, leaving 1 wei of principal with zero
///         shares. The residue is below one share's value and no value moves to anyone else, so this is
///         harness strictness, not a loss. It is LayerBank (a launch venue), not only Sovryn.
///         When GL-24 gets a one-share value threshold, replace the expectRevert with a plain call.
contract ZealynxGL24Dust is FoundryTester {
    function test_GL24_layerBankDustRemainder() public {
        vm.roll(26);
        vm.warp(26);
        adv_createLiveness(
            115792089237316195423570985008687907853269984665640564039452584007913112931001,
            1,
            89963649260882311152330262445113011278103413271037992709310192844204544795562,
            1427247692705959881058285969449495136382746687
        );
        IDcaManager.DcaSchedule memory s = dcaManager.getDcaSchedule(address(doc), 1);
        assertEq(s.tokenBalance, 25e18 + 1, "deposit");
        assertEq(s.routeIndex, 1, "LayerBank DOC route");
        uint256 index = layerBankATokenDoc.getNormalizedIncome();
        assertGt(index, RAY, "index above par");

        dcaManager_batchBuyRbtcAcrossHandlers_clamped(
            42396921305417091885400444614881969113582575912432547060266962041447213021026,
            2649917559132030896850492809549743657187070163028539548021502537926506707854
        );
        s = dcaManager.getDcaSchedule(address(doc), 1);
        assertEq(s.tokenBalance, 1, "1 wei of principal left");
        assertEq(shares(actors[0], routes[1].handler), 0, "no shares left behind it");
        assertLt(s.tokenBalance * RAY, index + RAY, "residue is below one share's value (+1 wei)");

        vm.expectRevert(stdError.assertionError);
        this.property_principalHasSharesNoLoss();
    }
}
