// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {FeeHarness} from "./HalmosHarnesses.sol";
import {IPurchaseFees} from "../../../src/interfaces/IPurchaseFees.sol";

/// @notice P3: PurchaseFees for any amount x < 2^96 (uint96 schedule amount; clamped weights are smaller).
///         Settings: *_cfg(k, ...) = one of seven concrete owner settings (launch DOC/USDRIF, launch USDT0,
///         extremes, flat, zero, L above every amount, L = 1); *_any(m, M, L, ...) = every storable setting
///         0 <= m <= M <= 500, L <= uint112.max. Specs are IPurchaseFees.sol:18-21 and docs/PURCHASE_FEES.md.
contract HalmosFeesTest is Test {
    uint256 internal constant B = 10_000;
    address internal constant OWNER = address(0xA11CE);
    FeeHarness internal h;

    function setUp() public {
        h = new FeeHarness(
            address(0xFEE),
            IPurchaseFees.FeeSettings({minFeeRate: 20, maxFeeRate: 100, feePurchaseLowerBound: 250e18}),
            OWNER
        );
    }

    function _cfg(uint8 k) internal returns (uint256 m, uint256 M, uint256 L) {
        vm.assume(k < 7);
        if (k == 0) (m, M, L) = (20, 100, 250e18); // launch DOC / USDRIF
        else if (k == 1) (m, M, L) = (20, 100, 250e6); // launch USDT0
        else if (k == 2) (m, M, L) = (0, 500, 1e6); // widest spread
        else if (k == 3) (m, M, L) = (500, 500, 7); // flat at the cap
        else if (k == 4) (m, M, L) = (0, 0, 0); // zero fee
        else if (k == 5) (m, M, L) = (1, 500, type(uint112).max); // every uint96 amount on the flat segment
        else (m, M, L) = (499, 500, 1); // curve from x = 2
        if (!(m == 20 && M == 100 && L == 250e18)) {
            vm.prank(OWNER);
            h.setFeeRateParams(m, M, L);
        }
    }

    function _anyCfg(uint256 m, uint256 M, uint256 L) internal {
        vm.assume(M <= 500 && m <= M && L <= type(uint112).max);
        vm.prank(OWNER);
        h.setFeeRateParams(m, M, L);
    }

    function _one(uint256 x) internal view returns (uint256 fee, uint256 net, uint256 sum) {
        uint256[] memory a = new uint256[](1);
        a[0] = x;
        uint256[] memory nets;
        (fee, nets, sum) = h.fees(a);
        net = nets[0];
    }

    // ---- P3a: fee <= amount, net + fee = amount, floor(m*x/B) <= F(x) <= floor(M*x/B).
    function _p3a(uint256 m, uint256 M, uint256 x) internal view {
        vm.assume(x < 2 ** 96);
        (uint256 fee, uint256 net, uint256 sum) = _one(x);
        assert(sum == x);
        assert(fee <= x);
        assert(net + fee == x);
        assert(fee <= x * M / B);
        assert(fee >= x * m / B);
    }

    function check_P3a_cfg(uint8 k, uint256 x) public {
        (uint256 m, uint256 M,) = _cfg(k);
        _p3a(m, M, x);
    }

    function check_P3a_any(uint256 m, uint256 M, uint256 L, uint256 x) public {
        _anyCfg(m, M, L);
        _p3a(m, M, x);
    }

    // ---- P3b: tier selection: x <= L -> floor(M*x/B); L == 0 -> floor(m*x/B); m == M -> floor(M*x/B).
    /// Spec arithmetic is unchecked and ordered as in PurchaseFees.sol:197-215, with the same uint16/uint112
    /// storage widths, because halmos treats symbolic products as non-commutative uninterpreted functions.
    /// No wrap for x < 2^96: numerator < 2^203, denominator < 2^110 (lemma L9, lemmas/lemmas_z3_fee.py).
    function _flatSpec(uint256 x, uint256 rate) internal pure returns (uint256 f) {
        unchecked {
            f = x * uint256(uint16(rate)) / B;
        }
    }

    function _curvedSpec(uint256 m, uint256 M, uint256 L, uint256 x) internal pure returns (uint256 f) {
        uint256 mm = uint16(m);
        uint256 MM = uint16(M);
        uint256 LL = uint112(L);
        unchecked {
            f = (mm * x * x + (MM - mm) * LL * (2 * x - LL)) / (x * B);
        }
    }

    // ---- P3b: tier selection. m == M -> flat floor(M*x/B) for every x; x <= L -> floor(M*x/B).
    //      (L == 0 needs no own case: every x > 0 is then on the curve, P3c, whose numerator is m*x^2.)
    function _p3b(uint256 m, uint256 M, uint256 L, uint256 x) internal view {
        vm.assume(x < 2 ** 96);
        (uint256 fee,,) = _one(x);
        if (m == M) assert(fee == _flatSpec(x, m));
        else if (x <= L) assert(fee == _flatSpec(x, M));
    }

    function check_P3b_cfg(uint8 k, uint256 x) public {
        (uint256 m, uint256 M, uint256 L) = _cfg(k);
        _p3b(m, M, L, x);
    }

    function check_P3b_any(uint256 m, uint256 M, uint256 L, uint256 x) public {
        _anyCfg(m, M, L);
        _p3b(m, M, L, x);
    }

    // ---- P3c: curved branch (m < M, x > L) == documented closed form IPurchaseFees.sol:18-19.
    function _p3c(uint256 m, uint256 M, uint256 L, uint256 x) internal view {
        vm.assume(x < 2 ** 96 && x > L && m != M);
        (uint256 fee,,) = _one(x);
        assert(fee == _curvedSpec(m, M, L, x));
    }

    function check_P3c_cfg(uint8 k, uint256 x) public {
        (uint256 m, uint256 M, uint256 L) = _cfg(k);
        _p3c(m, M, L, x);
    }

    function check_P3c_any(uint256 m, uint256 M, uint256 L, uint256 x) public {
        _anyCfg(m, M, L);
        _p3c(m, M, L, x);
    }

    // ---- P3d: monotone (documented): F(x+1) >= F(x) and net(x+1) >= net(x).
    function _p3d(uint256 x) internal view {
        vm.assume(x + 1 < 2 ** 96);
        (uint256 f0, uint256 n0,) = _one(x);
        (uint256 f1, uint256 n1,) = _one(x + 1);
        assert(f1 >= f0);
        assert(n1 >= n0);
    }

    function check_P3d_cfg(uint8 k, uint256 x) public {
        _cfg(k);
        _p3d(x);
    }

    function check_P3d_any(uint256 m, uint256 M, uint256 L, uint256 x) public {
        _anyCfg(m, M, L);
        _p3d(x);
    }

    // ---- P3e: per-row independence (fees are per purchase), n = 3 unrolled; totals = row sums.
    function check_P3e_any(uint256 m, uint256 M, uint256 L, uint256 x, uint256 y, uint256 z) public {
        _anyCfg(m, M, L);
        vm.assume(x < 2 ** 96 && y < 2 ** 96 && z < 2 ** 96);
        uint256[] memory a = new uint256[](3);
        a[0] = x;
        a[1] = y;
        a[2] = z;
        (uint256 total, uint256[] memory nets, uint256 sum) = h.fees(a);
        (uint256 fx, uint256 nx,) = _one(x);
        (uint256 fy, uint256 ny,) = _one(y);
        (uint256 fz, uint256 nz,) = _one(z);
        assert(nets[0] == nx && nets[1] == ny && nets[2] == nz);
        assert(total == fx + fy + fz);
        assert(sum == x + y + z);
    }
}
