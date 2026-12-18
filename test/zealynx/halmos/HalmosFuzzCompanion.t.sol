// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {HalmosLendingMathTest} from "./HalmosLendingMath.t.sol";
import {HalmosLendingBatchTest} from "./HalmosLendingBatch.t.sol";
import {HalmosFeesTest} from "./HalmosFees.t.sol";
import {HalmosCreditTest} from "./HalmosCredit.t.sol";
import {HalmosScalingTest} from "./HalmosScaling.t.sol";

/// @notice SAMPLED (not proven) companion: Foundry fuzz runs of the same check_ bodies with bound() inputs,
///         plus targeted boundary partitions. Used (1) to show each check's setup is non-vacuous and
///         (2) as the labelled fallback for any property halmos could not close.
contract FuzzLendingMath is HalmosLendingMathTest {
    uint256 constant RAY_ = 1e27;

    function _r(uint256 r, uint8 sel) internal pure returns (uint256) {
        if (sel % 4 == 0) return bound(r, RAY_, RAY_ + 1000); // just above RAY
        if (sel % 4 == 1) return bound(r, 2 * RAY_ - 1000, 2 * RAY_ + 1000); // around 2x
        if (sel % 4 == 2) return bound(r, RAY_, 2 ** 128 - 1); // anywhere
        return bound(r, 1_010_000_000_000_000_000_000_000_000, 1_030_000_000_000_000_000_000_000_000); // live band
    }

    function testFuzz_P1a(uint256 a, uint256 r, uint8 sel) public view {
        check_P1a_any(bound(a, 0, 2 ** 128 - 1), _r(r, sel));
    }

    function testFuzz_P1b(uint256 a, uint256 r, uint8 sel) public view {
        check_P1b_any(bound(a, 0, 2 ** 128 - 1), _r(r, sel));
    }

    function testFuzz_P1c(uint256 a, uint256 s, uint256 r, uint8 sel) public view {
        r = _r(r, sel);
        s = bound(s, 0, 2 ** 128 - 1);
        a = bound(a, 0, h.toStable(s, r));
        check_P1c_any(a, s, r);
    }

    function testFuzz_P1d(uint256 s, uint256 r, uint8 sel) public view {
        check_P1d_any(bound(s, 0, 2 ** 128 - 1), _r(r, sel));
    }

    function testFuzz_P1e(uint256 a, uint256 r, uint8 sel) public view {
        check_P1e_any(bound(a, 0, 2 ** 128 - 1), _r(r, sel));
    }
}

contract FuzzLendingBatch is HalmosLendingBatchTest {
    function _s(uint256 s, uint8 sel) internal pure returns (uint256) {
        if (sel % 3 == 0) return bound(s, 0, 1000); // tiny: forces clamp / zero-value rows
        if (sel % 3 == 1) return bound(s, 1e18, 1e24); // realistic
        return bound(s, 0, 2 ** 120 - 1);
    }

    function testFuzz_P1g(uint8 k, uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint8 sel)
        public
    {
        r = bound(r, 1e27, 2 ** 100 - 1);
        a0 = uint96(bound(a0, 1, type(uint96).max));
        a1 = uint96(bound(a1, 1, type(uint96).max));
        try this.p1g(k, r, _s(sA, sel), _s(sB, sel >> 2), _s(sC, sel >> 4), a0, a1) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1g(uint8 k, uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) external {
        _p1g(k, r, sA, sB, sC, a0, a1);
    }

    function testFuzz_P1h(
        uint8 k,
        uint256 r,
        uint256 sA,
        uint256 sB,
        uint256 sC,
        uint96 a0,
        uint96 a1,
        uint96 a2,
        uint8 sel
    ) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        a0 = uint96(bound(a0, 1, type(uint96).max));
        a1 = uint96(bound(a1, 1, type(uint96).max));
        a2 = uint96(bound(a2, 1, type(uint96).max));
        try this.p1h(k, r, _s(sA, sel), _s(sB, sel >> 2), _s(sC, sel >> 4), a0, a1, a2) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1h(uint8 k, uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) external {
        _p1h(k, r, sA, sB, sC, a0, a1, a2);
    }

    function testFuzz_P1i(uint8 k, uint256 r, uint256 sA, uint256 sC, uint128 amount, uint8 sel) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        amount = uint128(bound(amount, 1, type(uint128).max));
        try this.p1i(k, r, _s(sA, sel), _s(sC, sel >> 2), amount) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1i(uint8 k, uint256 r, uint256 sA, uint256 sC, uint128 amount) external {
        _p1i(k, r, sA, sC, amount);
    }

    function testFuzz_P1j(uint8 k, uint256 r, uint256 sA, uint256 sC, uint8 sel) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        _p1j(k, r, bound(_s(sA, sel), 1, 2 ** 120 - 1), _s(sC, sel >> 2));
    }

    function testFuzz_P1k(uint8 k, uint256 r, uint256 s, uint8 sel) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        _p1k(k, r, bound(_s(s, sel), 1, 2 ** 120 - 1));
    }

    function testFuzz_P1gSpec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint8 sel) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        a0 = uint96(bound(a0, 1, type(uint96).max));
        a1 = uint96(bound(a1, 1, type(uint96).max));
        try this.p1gSpec(r, _s(sA, sel), _s(sB, sel >> 2), _s(sC, sel >> 4), a0, a1) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1gSpec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) external {
        check_P1g_spec(r, sA, sB, sC, a0, a1);
    }

    function testFuzz_P1hSpec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2, uint8 sel)
        public
    {
        r = bound(r, 1e27, 2 ** 100 - 1);
        a0 = uint96(bound(a0, 1, type(uint96).max));
        a1 = uint96(bound(a1, 1, type(uint96).max));
        a2 = uint96(bound(a2, 1, type(uint96).max));
        try this.p1hSpec(r, _s(sA, sel), _s(sB, sel >> 2), _s(sC, sel >> 4), a0, a1, a2) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1hSpec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) external {
        check_P1h_spec(r, sA, sB, sC, a0, a1, a2);
    }

    function testFuzz_P1iSpec(uint256 r, uint256 sA, uint256 sC, uint128 amount, uint8 sel) public {
        r = bound(r, 1e27, 2 ** 100 - 1);
        amount = uint128(bound(amount, 1, type(uint128).max));
        try this.p1iSpec(r, _s(sA, sel), _s(sC, sel >> 2), amount) {}
        catch (bytes memory e) {
            _onlyBenign(e);
        }
    }

    function p1iSpec(uint256 r, uint256 sA, uint256 sC, uint128 amount) external {
        check_P1i_spec(r, sA, sC, amount);
    }

    /// Reverts that are documented behaviour (zero-value row, zero redeem) are not property failures;
    /// a Panic(0x01) assertion failure is.
    function _onlyBenign(bytes memory e) internal pure {
        require(!(e.length >= 4 && bytes4(e) == 0x4e487b71 && e.length == 36 && uint8(e[35]) == 0x01), "assert");
    }
}

contract FuzzFees is HalmosFeesTest {
    function _set(uint256 m, uint256 M, uint256 L, uint8 sel) internal pure returns (uint256, uint256, uint256) {
        M = bound(M, 0, 500);
        m = bound(m, 0, M);
        if (sel % 3 == 0) L = bound(L, 0, 1000);
        else if (sel % 3 == 1) L = bound(L, 1e6, 1e24);
        else L = bound(L, 0, type(uint112).max);
        return (m, M, L);
    }

    function _x(uint256 x, uint256 L, uint8 sel) internal pure returns (uint256) {
        if (sel % 2 == 0 && L < 2 ** 96 - 4) return bound(x, L > 2 ? L - 2 : 0, L + 2); // tier boundary
        return bound(x, 0, 2 ** 96 - 2);
    }

    function testFuzz_P3a(uint256 m, uint256 M, uint256 L, uint256 x, uint8 sel) public {
        (m, M, L) = _set(m, M, L, sel);
        check_P3a_any(m, M, L, _x(x, L, sel >> 2));
    }

    function testFuzz_P3b(uint256 m, uint256 M, uint256 L, uint256 x, uint8 sel) public {
        (m, M, L) = _set(m, M, L, sel);
        check_P3b_any(m, M, L, _x(x, L, sel >> 2));
    }

    function testFuzz_P3c(uint256 m, uint256 M, uint256 L, uint256 x, uint8 sel) public {
        (m, M, L) = _set(m, M, L, sel);
        vm.assume(L < 2 ** 96 - 2);
        check_P3c_any(m, M, L, bound(x, L + 1, 2 ** 96 - 1));
    }

    function testFuzz_P3d(uint256 m, uint256 M, uint256 L, uint256 x, uint8 sel) public {
        (m, M, L) = _set(m, M, L, sel);
        check_P3d_any(m, M, L, _x(x, L, sel >> 2));
    }

    function testFuzz_P3e(uint256 m, uint256 M, uint256 L, uint256 x, uint256 y, uint256 z, uint8 sel) public {
        (m, M, L) = _set(m, M, L, sel);
        check_P3e_any(m, M, L, _x(x, L, sel >> 2), _x(y, L, sel >> 3), _x(z, L, sel >> 4));
    }
}

contract FuzzCredit is HalmosCreditTest {
    function _q(uint256 q, uint8 sel) internal pure returns (uint256) {
        if (sel % 3 == 0) return bound(q, 1, 1000);
        if (sel % 3 == 1) return bound(q, 1e15, 1e21);
        return bound(q, 1, 2 ** 85 - 1);
    }

    function _a(uint96 x, uint8 sel) internal pure returns (uint96) {
        if (sel % 2 == 0) return uint96(bound(x, 1, 1000));
        return uint96(bound(x, 1, type(uint96).max));
    }

    function testFuzz_P2a1(uint256 rate, uint96 x0, uint256 q, uint8 sel) public {
        check_P2a_exact1(bound(rate, 0, 500), _a(x0, sel), _q(q, sel >> 1));
    }

    function testFuzz_P2a2(uint256 rate, uint96 x0, uint96 x1, uint256 q, uint8 sel) public {
        check_P2a_exact2(bound(rate, 0, 500), _a(x0, sel), _a(x1, sel >> 1), _q(q, sel >> 2));
    }

    function testFuzz_P2a3(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q, uint8 sel) public {
        check_P2a_exact3(bound(rate, 0, 500), _a(x0, sel), _a(x1, sel >> 1), _a(x2, sel >> 2), _q(q, sel >> 3));
    }

    function testFuzz_P2b(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q, uint8 sel) public {
        check_P2b_exactRepeated3(bound(rate, 0, 500), _a(x0, sel), _a(x1, sel >> 1), _a(x2, sel >> 2), _q(q, sel >> 3));
    }

    function testFuzz_P2c1(uint256 rate, uint96 x0, uint256 q, uint8 sel) public {
        check_P2c_conserve1(bound(rate, 0, 500), _a(x0, sel), _q(q, sel >> 1));
    }

    function testFuzz_P2c2(uint256 rate, uint96 x0, uint96 x1, uint256 q, uint8 sel) public {
        check_P2c_conserve2(bound(rate, 0, 500), _a(x0, sel), _a(x1, sel >> 1), _q(q, sel >> 2));
    }

    function testFuzz_P2c3(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q, uint8 sel) public {
        check_P2c_conserve3(bound(rate, 0, 500), _a(x0, sel), _a(x1, sel >> 1), _a(x2, sel >> 2), _q(q, sel >> 3));
    }

    function testFuzz_P2d(uint256 m, uint256 M, uint256 L, uint96 x0, uint96 x1, uint256 q, uint8 sel) public {
        M = bound(M, 0, 500);
        m = bound(m, 0, M);
        L = bound(L, 0, sel % 2 == 0 ? 1e6 : type(uint112).max);
        check_P2d_variableBounds2(m, M, L, _a(x0, sel >> 1), _a(x1, sel >> 2), _q(q, sel >> 3));
    }

    function testFuzz_P2e(uint256 m, uint256 M, uint256 L, uint96 x0, uint96 x1, uint96 x2, uint256 q, uint8 sel)
        public
    {
        M = bound(M, 0, 500);
        m = bound(m, 0, M);
        L = bound(L, 0, sel % 2 == 0 ? 1e6 : type(uint112).max);
        check_P2e_variableExact3(m, M, L, _a(x0, sel >> 1), _a(x1, sel >> 2), _a(x2, sel >> 3), _q(q, sel >> 4));
    }
}

contract FuzzScaling is HalmosScalingTest {
    function testFuzz_P4a(uint256 a, uint256 price, uint256 pct) public {
        check_P4a_decimalInvariance(
            bound(a, 0, 2 ** 100 - 1), bound(price, 1, 2 ** 128 - 1), bound(pct, 0.95 ether, 1 ether)
        );
    }

    function testFuzz_P4a3(uint256 a, uint256 price, uint256 pct) public {
        check_P4a3_scaleSpec(bound(a, 0, 2 ** 100 - 1), bound(price, 1, 2 ** 128 - 1), bound(pct, 0.95 ether, 1 ether));
    }

    function testFuzz_P4a2(uint256 a, uint256 price, uint256 pct) public {
        check_P4a2_floorWithinOracleValue(
            bound(a, 0, 2 ** 100 - 1), bound(price, 1, 2 ** 128 - 1), bound(pct, 0.95 ether, 1 ether)
        );
    }

    function testFuzz_P4b(uint256 a, uint256 d, uint256 price, uint256 pct) public {
        a = bound(a, 0, 2 ** 99);
        d = bound(d, 0, 2 ** 99 - 1);
        check_P4b_noRevertMonotone(a, d, bound(price, 1, 2 ** 128 - 1), bound(pct, 0.95 ether, 1 ether));
    }

    function testFuzz_P4c(uint96 x0, uint256 q, uint256 minOut, uint256 quoted, uint8 sel) public {
        x0 = uint96(bound(x0, 1, type(uint96).max));
        q = bound(q, 1, 2 ** 85 - 1);
        quoted = bound(quoted, 1, 2 ** 100 - 1);
        if (sel % 2 == 0) {
            // boundary partition: minOut at the exact price threshold for this fill, +-2
            uint256 t = (q * quoted) / uint256(x0);
            minOut = bound(minOut, t > 2 ? t - 2 : 0, t + 2);
            if (minOut >= 2 ** 85) minOut = 2 ** 85 - 1;
        } else {
            minOut = bound(minOut, 0, 2 ** 85 - 1);
        }
        check_P4c_scaledMinimumSound(x0, q, minOut, quoted);
    }
}
