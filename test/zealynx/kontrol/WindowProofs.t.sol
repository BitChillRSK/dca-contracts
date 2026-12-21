// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {KontrolBase} from "./KontrolBase.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";

/**
 * @dev K1: the protected purchase window (DcaManager.sol:18-20, 80-84, 353-364, 505-510).
 *
 *      K1a: activated at block N, each of the eight guarded user calls reverts with
 *           UserMutationsLocked(N + 5) for every caller, every argument and every block in [N, N+4];
 *           from N+5 on the guard no longer refuses; re-activation is refused inside the window.
 *      K1b (the four unguarded calls), K1c and K2 are in CaseProofs.t.sol.
 *
 *      Test names start with `test` so Forge runs the same bodies as concrete fuzz checks.
 */
contract WindowProofs is KontrolBase {
    /*//////////////////////////////////////////////////////////////
                                  K1a
    //////////////////////////////////////////////////////////////*/

    function _assertLocked(bool ok, bytes memory ret) internal {
        assertFalse(ok, "guarded call succeeded inside the window");
        assertEq(
            keccak256(ret),
            keccak256(abi.encodeWithSelector(IDcaManager.DcaManager__UserMutationsLocked.selector, N + 5)),
            "wrong revert"
        );
    }

    function _enterWindow(uint256 k) internal {
        vm.assume(k < 5);
        _activateAt(N);
        vm.roll(N + k);
    }

    function test_K1a_setPurchaseAmount(address caller, address token, uint64 id, uint256 amount, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.setPurchaseAmount, (token, id, amount)));
        _assertLocked(ok, ret);
    }

    function test_K1a_setPurchasePeriod(address caller, address token, uint64 id, uint256 period, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.setPurchasePeriod, (token, id, period)));
        _assertLocked(ok, ret);
    }

    function test_K1a_setSchedulePaused(address caller, address token, uint64 id, bool paused, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.setSchedulePaused, (token, id, paused)));
        _assertLocked(ok, ret);
    }

    function test_K1a_deleteDcaSchedule(address caller, address token, uint64 id, uint256 index, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.deleteDcaSchedule, (token, id, index)));
        _assertLocked(ok, ret);
    }

    function test_K1a_withdrawToken(address caller, address token, uint64 id, uint256 amount, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) = address(dca).call(abi.encodeCall(IDcaManager.withdrawToken, (token, id, amount)));
        _assertLocked(ok, ret);
    }

    function test_K1a_withdrawTokenAndInterest(address caller, address token, uint64 id, uint256 amount, uint256 k)
        public
    {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (token, id, amount)));
        _assertLocked(ok, ret);
    }

    function test_K1a_withdrawAllAccumulatedInterest(
        address caller,
        address t0,
        uint256 r0,
        address t1,
        uint256 r1,
        uint256 k
    ) public {
        _enterWindow(k);
        (address[] memory tokens, uint256[] memory routes) = _pair(t0, r0, t1, r1);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (tokens, routes)));
        _assertLocked(ok, ret);
    }

    function test_K1a_withdrawLendingShares(address caller, address token, uint256 route, uint256 k) public {
        _enterWindow(k);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(dca).call(abi.encodeCall(IDcaManager.withdrawLendingShares, (token, route)));
        _assertLocked(ok, ret);
    }

    /// @dev The window ends: from N+5 on, for every later block, the owner's guarded call goes through.
    function test_K1a_reopensAtNPlus5(uint256 j, bool paused) public {
        vm.assume(j < 2 ** 64);
        _activateAt(N);
        vm.roll(N + 5 + j);
        vm.prank(ALICE);
        dca.setSchedulePaused(address(doc), 1, paused);
        assertEq(dca.getDcaSchedule(address(doc), 1).paused, paused);
    }

    /// @dev A second activation inside [N, N+4] is refused, so the window cannot be extended from inside.
    function test_K1a_noReactivationInside(uint256 k) public {
        _enterWindow(k);
        vm.prank(SWAPPER);
        (bool ok, bytes memory ret) = address(dca).call(abi.encodeCall(IDcaManager.activateProtectedPurchaseWindow, ()));
        assertFalse(ok);
        assertEq(
            keccak256(ret),
            keccak256(
                abi.encodeWithSelector(IDcaManager.DcaManager__ProtectedPurchaseWindowStillActive.selector, N + 5)
            )
        );
        assertEq(dca.getUserMutationsAllowedFromBlock(), N + 5);
    }
}
