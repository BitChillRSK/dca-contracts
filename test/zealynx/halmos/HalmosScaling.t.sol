// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {DexFloorHarness} from "./HalmosHarnesses.sol";
import {IdleDocHandlerMoc} from "../../../src/idle/IdleDocHandlerMoc.sol";
import {IPurchaseFees} from "../../../src/interfaces/IPurchaseFees.sol";
import {IPurchaseUniswap} from "../../../src/interfaces/IPurchaseUniswap.sol";
import {IWRBTC} from "../../../src/interfaces/IWRBTC.sol";
import {IUniswapV3SwapRouter} from "../../../src/interfaces/IUniswapV3SwapRouter.sol";
import {ICoinPairPrice} from "../../../src/interfaces/ICoinPairPrice.sol";
import {HMockToken, HMockOracle, HMockMocProxy} from "./HalmosMocks.sol";

/// @notice P4: decimal scaling and floors.
///   - PurchaseUniswap._getAmountOutLowerBound (PurchaseUniswap.sol:254-263) on two production IdleHandlerDex
///     leaves, one on a 6-decimal (USDT0-like) and one on an 18-decimal stablecoin, sharing one oracle.
///   - PurchaseRbtc.sol:63-65 caller-minimum scaling, through production batchBuyRbtc on IdleDocHandlerMoc.
contract HalmosScalingTest is Test {
    address internal constant MANAGER = address(0xD1);
    address internal constant OWNER = address(0xA11CE);
    address internal constant COLLECTOR = address(0xC011);
    address internal constant U0 = address(0xA1);

    HMockOracle internal oracle;
    DexFloorHarness internal h6;
    DexFloorHarness internal h18;
    IdleDocHandlerMoc internal moch;
    HMockToken internal doc;
    HMockMocProxy internal moc;

    function setUp() public {
        oracle = new HMockOracle();
        HMockToken t6 = new HMockToken(6);
        HMockToken t18 = new HMockToken(18);
        IPurchaseFees.FeeSettings memory fs =
            IPurchaseFees.FeeSettings({minFeeRate: 20, maxFeeRate: 100, feePurchaseLowerBound: 250e6});
        address[] memory mids = new address[](0);
        uint24[] memory feesArr = new uint24[](1);
        feesArr[0] = 500;
        IPurchaseUniswap.UniswapSettings memory us = IPurchaseUniswap.UniswapSettings({
            wrbtc: IWRBTC(address(0xBEEF)),
            swapRouter: IUniswapV3SwapRouter(address(0xCAFE)),
            swapIntermediateTokens: mids,
            swapPoolFeeRates: feesArr,
            mocOracle: ICoinPairPrice(address(oracle))
        });
        h6 = new DexFloorHarness(MANAGER, address(t6), us, COLLECTOR, fs, 0.97 ether, OWNER);
        h18 = new DexFloorHarness(MANAGER, address(t18), us, COLLECTOR, fs, 0.97 ether, OWNER);

        doc = new HMockToken(18);
        moc = new HMockMocProxy(doc);
        moch = new IdleDocHandlerMoc(MANAGER, address(doc), COLLECTOR, address(moc), fs, OWNER);
    }

    function _pct(uint256 pct) internal {
        vm.assume(pct >= 0.95 ether && pct <= 1 ether);
        if (pct != 0.97 ether) {
            vm.startPrank(OWNER);
            h6.setAmountOutMinimumPercent(pct);
            h18.setAmountOutMinimumPercent(pct);
            vm.stopPrank();
        }
    }

    /// P4a: the same dollar amount gives the same floor on a 6- and an 18-decimal stablecoin.
    ///      Bounds: a < 2^100 base units of the 6-dec token, 1 <= price < 2^128, pct in [0.95e18, 1e18].
    function check_P4a_decimalInvariance(uint256 a, uint256 price, uint256 pct) public {
        _pct(pct);
        vm.assume(a < 2 ** 100 && price > 0 && price < 2 ** 128);
        oracle.setPrice(price);
        assert(h6.lowerBound(a) == h18.lowerBound(a * 1e12));
    }

    /// P4a3: absolute scale. The floor equals the documented formula a * 10^(18 - decimals) * pct / price for
    ///       both leaves (written in the production's checked form so the products line up for halmos).
    function check_P4a3_scaleSpec(uint256 a, uint256 price, uint256 pct) public {
        _pct(pct);
        vm.assume(a < 2 ** 100 && price > 0 && price < 2 ** 128);
        oracle.setPrice(price);
        uint256 scale6 = 1e12;
        uint256 scale18 = 1;
        assert(h6.lowerBound(a) == (a * scale6 * pct) / price);
        assert(h18.lowerBound(a) == (a * scale18 * pct) / price);
    }

    /// P4a2: the floor never exceeds the oracle-implied output (floor * price <= usd18 * 1e18) and is at
    ///       least pct of it minus one wei (floor * price > usd18 * pct - price).
    function check_P4a2_floorWithinOracleValue(uint256 a, uint256 price, uint256 pct) public {
        _pct(pct);
        vm.assume(a < 2 ** 100 && price > 0 && price < 2 ** 128);
        oracle.setPrice(price);
        uint256 f6 = h6.lowerBound(a);
        assert(f6 * price <= a * 1e12 * 1e18);
        assert(f6 * price + price > a * 1e12 * pct);
    }

    /// P4b: floor never reverts on overflow for any batch input a < 2^100 (both decimals) and is
    ///      monotone in the input.
    function check_P4b_noRevertMonotone(uint256 a, uint256 d, uint256 price, uint256 pct) public {
        _pct(pct);
        vm.assume(a < 2 ** 100 && d < 2 ** 100 && a + d < 2 ** 100 && price > 0 && price < 2 ** 128);
        oracle.setPrice(price);
        try h6.lowerBound(a) returns (uint256 lo) {
            assert(h6.lowerBound(a + d) >= lo);
        } catch {
            assert(false);
        }
        try h18.lowerBound(a) returns (uint256 lo18) {
            assert(h18.lowerBound(a + d) >= lo18);
        } catch {
            assert(false);
        }
    }

    /// P4c: a batch that succeeds was paid at least the caller's quoted price for the input actually
    ///      retrieved: Q * quoted >= minRbtcOut * retrieved (PurchaseRbtc.sol:63-65, 84-86). One idle row.
    function check_P4c_scaledMinimumSound(uint96 x0, uint256 q, uint256 minOut, uint256 quoted) public {
        vm.assume(x0 > 0 && q > 0 && q < 2 ** 85);
        vm.assume(minOut < 2 ** 85 && quoted > 0 && quoted < 2 ** 100);
        doc.mint(address(moch), x0);
        vm.deal(address(moc), q);
        moc.setPayout(q);
        address[] memory b = new address[](1);
        b[0] = U0;
        uint64[] memory ids = new uint64[](1);
        ids[0] = 1;
        uint256[] memory a = new uint256[](1);
        a[0] = x0;
        vm.prank(MANAGER);
        try moch.batchBuyRbtc(b, ids, a, minOut, quoted) {
            assert(q * quoted >= minOut * uint256(x0));
        } catch {
            // P4d (liveness, exactness of the ceil): a fill at or above the quoted price never reverts.
            assert(q * quoted < minOut * uint256(x0));
        }
    }
}
