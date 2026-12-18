// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {LendingHarness} from "./HalmosHarnesses.sol";
import {HMockToken, HMockAToken, HMockPool} from "./HalmosMocks.sol";

/// @notice P1: LendingHandler share conversion at the production LayerBank scale (D = RAY).
///         Each property has two entry points:
///           *_idx(k, ...)  : one of seven concrete indices (RAY, RAY+1, 1.018 RAY, 1.5 RAY+1, 2 RAY-1,
///                            2 RAY, 7 RAY+3), every other input symbolic;
///           *_any(..., r)  : symbolic index RAY <= r < 2^128.
///         Amount/share bounds: a, s < 2^128 (purchase amounts are uint96, balances uint128).
contract HalmosLendingMathTest is Test {
    uint256 internal constant RAY = 1e27;
    LendingHarness internal h;
    address internal constant MANAGER = address(0xD1);

    function setUp() public {
        HMockToken token = new HMockToken(18);
        HMockAToken aToken = new HMockAToken(address(token));
        HMockPool pool = new HMockPool(token, aToken);
        aToken.setPool(address(pool));
        h = new LendingHarness(MANAGER, address(token), address(aToken));
    }

    function _idx(uint8 k) internal pure returns (uint256 r) {
        vm.assume(k < 7);
        if (k == 0) r = RAY;
        else if (k == 1) r = RAY + 1;
        else if (k == 2) r = 1_018_000_000_000_000_000_000_000_000;
        else if (k == 3) r = 1_500_000_000_000_000_000_000_000_001;
        else if (k == 4) r = 2 * RAY - 1;
        else if (k == 5) r = 2 * RAY;
        else r = 7 * RAY + 3;
    }

    function _any(uint256 r) internal pure returns (uint256) {
        vm.assume(r >= RAY && r < 2 ** 128);
        return r;
    }

    // ---- P1a: the shares debited for a request are worth at least the request (never under-debits).
    function _p1a(uint256 a, uint256 r) internal view {
        vm.assume(a < 2 ** 128);
        uint256 s = h.toShares(a, r);
        assert(h.toStable(s, r) >= a);
    }

    function check_P1a_idx(uint8 k, uint256 a) public view {
        _p1a(a, _idx(k));
    }

    function check_P1a_any(uint256 a, uint256 r) public view {
        _p1a(a, _any(r));
    }

    // ---- P1b: over-debit below one share's value: (value(ceil shares) - a) * RAY < r.
    function _p1b(uint256 a, uint256 r) internal view {
        vm.assume(a < 2 ** 128);
        uint256 v = h.toStable(h.toShares(a, r), r);
        assert((v - a) * RAY < r);
    }

    function check_P1b_idx(uint8 k, uint256 a) public view {
        _p1b(a, _idx(k));
    }

    function check_P1b_any(uint256 a, uint256 r) public view {
        _p1b(a, _any(r));
    }

    // ---- P1c: a request no larger than the share value never debits more shares than held.
    function _p1c(uint256 a, uint256 s, uint256 r) internal view {
        vm.assume(a < 2 ** 128 && s < 2 ** 128);
        vm.assume(a <= h.toStable(s, r));
        assert(h.toShares(a, r) <= s);
    }

    function check_P1c_idx(uint8 k, uint256 a, uint256 s) public view {
        _p1c(a, s, _idx(k));
    }

    function check_P1c_any(uint256 a, uint256 s, uint256 r) public view {
        _p1c(a, s, _any(r));
    }

    // ---- P1d: shares -> stablecoin -> shares never creates shares.
    function _p1d(uint256 s, uint256 r) internal view {
        vm.assume(s < 2 ** 128);
        assert(h.toShares(h.toStable(s, r), r) <= s);
    }

    function check_P1d_idx(uint8 k, uint256 s) public view {
        _p1d(s, _idx(k));
    }

    function check_P1d_any(uint256 s, uint256 r) public view {
        _p1d(s, _any(r));
    }

    // ---- P1e: at r >= RAY a positive request debits between 1 and a shares.
    function _p1e(uint256 a, uint256 r) internal view {
        vm.assume(a < 2 ** 128);
        uint256 s = h.toShares(a, r);
        assert(s <= a);
        assert(a == 0 ? s == 0 : s >= 1);
    }

    function check_P1e_idx(uint8 k, uint256 a) public view {
        _p1e(a, _idx(k));
    }

    function check_P1e_any(uint256 a, uint256 r) public view {
        _p1e(a, _any(r));
    }
}
