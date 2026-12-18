// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {IdleDocHandlerMoc} from "../../../src/idle/IdleDocHandlerMoc.sol";
import {IPurchaseFees} from "../../../src/interfaces/IPurchaseFees.sol";
import {FeeHarness} from "./HalmosHarnesses.sol";
import {HMockToken, HMockMocProxy} from "./HalmosMocks.sol";

/// @notice P2: production `batchBuyRbtc` -> `_calculateFeeAndNetWeights` -> `_creditPurchases` / `_creditFee`
///         on the production IdleDocHandlerMoc leaf (idle weights = nominal amounts). The MoC double burns
///         exactly the DOC requested and pays Q native wei. Spec (AUDIT_GUIDE.md:222-233, IPurchaseRbtc.sol:70-72):
///         buyer i gets floor(Q*net_i/G), collector floor(Q*F/G), dust < 1 wei per term.
///         Bounds: amounts 1..2^96-1 (uint96), 1 <= Q < 2^85 (all rBTC ever: 2.1e25 < 2^85).
///         Exactness checks (P2a/P2b/P2e) and conservation checks (P2c) are split so that one cannot mask
///         the other.
contract HalmosCreditTest is Test {
    uint256 internal constant B = 10_000;
    address internal constant MANAGER = address(0xD1);
    address internal constant OWNER = address(0xA11CE);
    address internal constant COLLECTOR = address(0xC011);
    address internal constant U0 = address(0xA1);
    address internal constant U1 = address(0xB1);
    address internal constant U2 = address(0xE1);

    IdleDocHandlerMoc internal h;
    FeeHarness internal feeRef;
    HMockToken internal doc;
    HMockMocProxy internal moc;

    function setUp() public {
        doc = new HMockToken(18);
        moc = new HMockMocProxy(doc);
        IPurchaseFees.FeeSettings memory fs =
            IPurchaseFees.FeeSettings({minFeeRate: 20, maxFeeRate: 100, feePurchaseLowerBound: 250e18});
        h = new IdleDocHandlerMoc(MANAGER, address(doc), COLLECTOR, address(moc), fs, OWNER);
        feeRef = new FeeHarness(COLLECTOR, fs, OWNER);
    }

    function _buy(address[] memory buyers, uint256[] memory amts, uint256 q, uint256 minOut, uint256 quoted) internal {
        uint256 s;
        for (uint256 i; i < amts.length; ++i) {
            s += amts[i];
        }
        doc.mint(address(h), s);
        vm.deal(address(moc), q);
        moc.setPayout(q);
        uint64[] memory ids = new uint64[](amts.length);
        for (uint256 i; i < amts.length; ++i) {
            ids[i] = uint64(i + 1);
        }
        vm.prank(MANAGER);
        h.batchBuyRbtc(buyers, ids, amts, minOut, quoted);
    }

    function _flat(uint256 rate) internal {
        vm.assume(rate <= 500);
        vm.prank(OWNER);
        h.setFeeRateParams(rate, rate, 0);
    }

    /// @dev Spec arithmetic written exactly as production orders it (PurchaseFees.sol:214, PurchaseRbtc.sol:91/167),
    ///      unchecked like production. halmos abstracts symbolic products/quotients as uninterpreted functions,
    ///      which are not commutative, so operand order must match for the congruence proof. No wrap: q < 2^85,
    ///      weights < 2^96, rate < 2^16, so every product < 2^181.
    function _feeAt(uint256 x, uint256 rate) internal pure returns (uint256 f) {
        unchecked {
            f = x * uint256(uint16(rate)) / B;
        }
    }

    function _share(uint256 q, uint256 w, uint256 g) internal pure returns (uint256 c) {
        unchecked {
            c = q * w / g;
        }
    }

    function _cred(address u) internal view returns (uint256) {
        return h.getAccumulatedRbtcBalance(u);
    }

    function _rows(uint256 n, uint96 x0, uint96 x1, uint96 x2, bool repeat)
        internal
        pure
        returns (address[] memory b, uint256[] memory a)
    {
        b = new address[](n);
        a = new uint256[](n);
        b[0] = U0;
        a[0] = x0;
        if (n > 1) {
            b[1] = U1;
            a[1] = x1;
        }
        if (n > 2) {
            b[2] = repeat ? U0 : U2;
            a[2] = x2;
        }
    }

    // ------------------------------------------------------------------ exactness (flat fee)

    /// P2a: n distinct buyers, flat fee: each buyer floor(Q*(x_i - floor(x_i*rate/B))/G), collector
    ///      floor(Q*F/G).
    function check_P2a_exact1(uint256 rate, uint96 x0, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(1, x0, 0, 0, false);
        _buy(b, a, q, 0, 0);
        uint256 f0 = _feeAt(x0, rate);
        assert(_cred(U0) == _share(q, x0 - f0, x0));
        assert(_cred(COLLECTOR) == _share(q, f0, x0));
    }

    function check_P2a_exact2(uint256 rate, uint96 x0, uint96 x1, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && x1 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(2, x0, x1, 0, false);
        _buy(b, a, q, 0, 0);
        uint256 g = uint256(x0) + x1;
        uint256 f0 = _feeAt(x0, rate);
        uint256 f1 = _feeAt(x1, rate);
        assert(_cred(U0) == _share(q, x0 - f0, g));
        assert(_cred(U1) == _share(q, x1 - f1, g));
        assert(_cred(COLLECTOR) == _share(q, f0 + f1, g));
    }

    function check_P2a_exact3(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && x1 > 0 && x2 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(3, x0, x1, x2, false);
        _buy(b, a, q, 0, 0);
        uint256 g = uint256(x0) + x1 + x2;
        uint256 f0 = _feeAt(x0, rate);
        uint256 f1 = _feeAt(x1, rate);
        uint256 f2 = _feeAt(x2, rate);
        assert(_cred(U0) == _share(q, x0 - f0, g));
        assert(_cred(U1) == _share(q, x1 - f1, g));
        assert(_cred(U2) == _share(q, x2 - f2, g));
        assert(_cred(COLLECTOR) == _share(q, f0 + f1 + f2, g));
    }

    /// P2b: repeated buyer (U0, U1, U0), flat fee: U0 gets the sum of its two floored rows, U1 only its own.
    function check_P2b_exactRepeated3(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && x1 > 0 && x2 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(3, x0, x1, x2, true);
        _buy(b, a, q, 0, 0);
        uint256 g = uint256(x0) + x1 + x2;
        uint256 f0 = _feeAt(x0, rate);
        uint256 f1 = _feeAt(x1, rate);
        uint256 f2 = _feeAt(x2, rate);
        assert(_cred(U0) == _share(q, x0 - f0, g) + _share(q, x2 - f2, g));
        assert(_cred(U1) == _share(q, x1 - f1, g));
        assert(_cred(COLLECTOR) == _share(q, f0 + f1 + f2, g));
    }

    // ------------------------------------------------------------------ exactness (variable fee)

    /// P2e: any valid (m, M, L), three distinct buyers: credits are floor(Q*net_i/G) and floor(Q*F/G) for the
    ///      net weights and fee the production fee module returns for the same rows (a separate FeeHarness
    ///      instance with the same settings), i.e. allocation uses exactly the per-row fees.
    function check_P2e_variableExact3(uint256 m, uint256 M, uint256 L, uint96 x0, uint96 x1, uint96 x2, uint256 q)
        public
    {
        vm.assume(M <= 500 && m <= M && L <= type(uint112).max);
        vm.startPrank(OWNER);
        h.setFeeRateParams(m, M, L);
        feeRef.setFeeRateParams(m, M, L);
        vm.stopPrank();
        vm.assume(x0 > 0 && x1 > 0 && x2 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(3, x0, x1, x2, false);
        (uint256 tf, uint256[] memory nets, uint256 g) = feeRef.fees(a);
        _buy(b, a, q, 0, 0);
        assert(_cred(U0) == _share(q, nets[0], g));
        assert(_cred(U1) == _share(q, nets[1], g));
        assert(_cred(U2) == _share(q, nets[2], g));
        assert(_cred(COLLECTOR) == _share(q, tf, g));
    }

    // ------------------------------------------------------------------ conservation

    /// P2c: total credited (buyers + collector) <= Q, and the uncredited dust <= n (one wei per floored
    ///      buyer term; the collector term's dust is included in the n+1 terms' sum < n+1).
    function check_P2c_conserve1(uint256 rate, uint96 x0, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(1, x0, 0, 0, false);
        _buy(b, a, q, 0, 0);
        uint256 tot = _cred(U0) + _cred(COLLECTOR);
        assert(tot <= q && q - tot <= 1);
    }

    function check_P2c_conserve2(uint256 rate, uint96 x0, uint96 x1, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && x1 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(2, x0, x1, 0, false);
        _buy(b, a, q, 0, 0);
        uint256 tot = _cred(U0) + _cred(U1) + _cred(COLLECTOR);
        assert(tot <= q && q - tot <= 2);
    }

    function check_P2c_conserve3(uint256 rate, uint96 x0, uint96 x1, uint96 x2, uint256 q) public {
        _flat(rate);
        vm.assume(x0 > 0 && x1 > 0 && x2 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(3, x0, x1, x2, false);
        _buy(b, a, q, 0, 0);
        uint256 tot = _cred(U0) + _cred(U1) + _cred(U2) + _cred(COLLECTOR);
        assert(tot <= q && q - tot <= 3);
    }

    /// P2d (variable fee, two distinct buyers): no row receives more than its gross share, none less than
    ///      its net share at the max rate, total <= Q.
    function check_P2d_variableBounds2(uint256 m, uint256 M, uint256 L, uint96 x0, uint96 x1, uint256 q) public {
        vm.assume(M <= 500 && m <= M && L <= type(uint112).max);
        vm.prank(OWNER);
        h.setFeeRateParams(m, M, L);
        vm.assume(x0 > 0 && x1 > 0 && q > 0 && q < 2 ** 85);
        (address[] memory b, uint256[] memory a) = _rows(2, x0, x1, 0, false);
        _buy(b, a, q, 0, 0);
        uint256 g = uint256(x0) + x1;
        assert(_cred(U0) <= q * x0 / g && _cred(U1) <= q * x1 / g);
        assert(_cred(U0) >= q * (x0 - uint256(x0) * M / B) / g);
        assert(_cred(U1) >= q * (x1 - uint256(x1) * M / B) / g);
        assert(_cred(U0) + _cred(U1) + _cred(COLLECTOR) <= q);
    }
}
