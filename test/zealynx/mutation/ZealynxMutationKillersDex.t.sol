// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IdleHandlerDex} from "src/idle/IdleHandlerDex.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {IPurchaseUniswap} from "src/interfaces/IPurchaseUniswap.sol";
import {IWRBTC} from "src/interfaces/IWRBTC.sol";
import {IUniswapV3SwapRouter} from "src/interfaces/IUniswapV3SwapRouter.sol";
import {ICoinPairPrice} from "src/interfaces/ICoinPairPrice.sol";
import {MockStablecoin} from "../../mocks/MockStablecoin.sol";
import {MockWrbtcToken} from "../../mocks/MockWrbtcToken.sol";
import {MockMocOracle} from "../../mocks/MockMocOracle.sol";
import {MockSwapRouter02} from "../../mocks/MockSwapRouter02.sol";
import "../../Constants.sol";

/// @dev A router that pays part of a swap out of intermediate tokens it already held (e.g. another caller's
///      stranded hop), so its own intermediate balance FALLS during the handler's swap.
contract ZealynxDrainingRouter is MockSwapRouter02 {
    address public drainToken;
    uint256 public drainAmount;

    constructor(MockWrbtcToken wrbtc, uint256 price) MockSwapRouter02(wrbtc, price) {}

    function setDrain(address token, uint256 amount) external {
        drainToken = token;
        drainAmount = amount;
    }

    function _beforePayout() internal override {
        if (drainAmount != 0) IERC20(drainToken).transfer(address(0xdead), drainAmount);
    }
}

/**
 * @notice PurchaseUniswap tests that kill surviving mutants found by the Zealynx mutation campaign
 *         (mewt 4.0.0, 2026-12-14). The handler is deployed with `dcaManager = address(this)`.
 */
contract ZealynxMutationKillersDex is Test {
    MockStablecoin internal stablecoin;
    MockStablecoin internal mid;
    MockWrbtcToken internal wrbtc;
    MockMocOracle internal oracleLow;
    MockMocOracle internal oracleHigh;
    ZealynxDrainingRouter internal router;
    IdleHandlerDex internal handler;
    address internal buyer = address(0xB1);

    function setUp() public {
        stablecoin = new MockStablecoin(address(this));
        mid = new MockStablecoin(address(this));
        wrbtc = new MockWrbtcToken();
        MockMocOracle o1 = new MockMocOracle();
        MockMocOracle o2 = new MockMocOracle();
        (oracleLow, oracleHigh) = address(o1) < address(o2) ? (o1, o2) : (o2, o1);
        router = new ZealynxDrainingRouter(wrbtc, BTC_PRICE);
        vm.deal(address(router), 100 ether);

        address[] memory mids = new address[](1);
        mids[0] = address(mid);
        uint24[] memory fees = new uint24[](2);
        fees[0] = 3000;
        fees[1] = 500;
        handler = new IdleHandlerDex(
            address(this),
            address(stablecoin),
            _settings(mids, fees, oracleHigh),
            address(0xFEE),
            _feeSettings(),
            DEFAULT_AMOUNT_OUT_MINIMUM_PERCENT,
            address(this)
        );

        stablecoin.mint(buyer, 1_000 ether);
        vm.prank(buyer);
        stablecoin.approve(address(handler), type(uint256).max);
        handler.depositToken(buyer, 1_000 ether);
    }

    /// Kills PurchaseUniswap.sol:235 `!=` -> `>`. The handler promises that every intermediate-token
    /// router balance returns to its pre-swap value; the existing tests cover only a rise (stranded input). A FALL
    /// means the router spent tokens it held for someone else inside this purchase, which the check must refuse too.
    function test_routerIntermediateBalanceFallReverts() public {
        mid.mint(address(router), 10 ether);
        router.setDrain(address(mid), 1 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPurchaseUniswap.PurchaseUniswap__IntermediateBalanceChangedInRouter.selector,
                address(mid),
                10 ether,
                9 ether
            )
        );
        _buy(25 ether);
    }

    /// Positive control: with the router balance unchanged the same purchase succeeds.
    function test_routerIntermediateBalanceUnchangedBuys() public {
        mid.mint(address(router), 10 ether);
        _buy(25 ether);
        assertGt(IPurchaseRbtc(address(handler)).getAccumulatedRbtcBalance(buyer), 0);
    }

    /// Kills PurchaseUniswap.sol:171 `==` -> `<=`. Only an identical oracle is "unchanged"; the
    /// mutant also refuses every replacement whose address sorts lower, so the owner could not rotate to it.
    function test_setMocOracleAcceptsALowerAddressReplacement() public {
        assertEq(address(handler.getMocOracle()), address(oracleHigh));
        handler.setMocOracle(address(oracleLow));
        assertEq(address(handler.getMocOracle()), address(oracleLow));

        vm.expectRevert(
            abi.encodeWithSelector(IPurchaseUniswap.PurchaseUniswap__OracleUnchanged.selector, address(oracleLow))
        );
        handler.setMocOracle(address(oracleLow));
    }

    /// Kills PurchaseUniswap.sol:325 `!=` -> `<`. A path needs exactly one more fee than
    /// intermediate tokens; the existing tests reject only too FEW fees. With too many, the mutant encodes a path
    /// that silently drops the middle fees and swaps through a pool the owner did not choose.
    function test_pathWithTooManyFeeRatesReverts() public {
        uint24[] memory fees = new uint24[](2);
        fees[0] = 3000;
        fees[1] = 500;
        vm.expectRevert(
            abi.encodeWithSelector(IPurchaseUniswap.PurchaseUniswap__WrongNumberOfTokensOrFeeRates.selector, 0, 2)
        );
        new IdleHandlerDex(
            address(this),
            address(stablecoin),
            _settings(new address[](0), fees, oracleHigh),
            address(0xFEE),
            _feeSettings(),
            DEFAULT_AMOUNT_OUT_MINIMUM_PERCENT,
            address(this)
        );
    }

    function _settings(address[] memory mids, uint24[] memory fees, MockMocOracle oracle)
        internal
        view
        returns (IPurchaseUniswap.UniswapSettings memory)
    {
        return IPurchaseUniswap.UniswapSettings({
            wrbtc: IWRBTC(address(wrbtc)),
            swapRouter: IUniswapV3SwapRouter(address(router)),
            swapIntermediateTokens: mids,
            swapPoolFeeRates: fees,
            mocOracle: ICoinPairPrice(address(oracle))
        });
    }

    function _feeSettings() internal pure returns (IPurchaseFees.FeeSettings memory) {
        return IPurchaseFees.FeeSettings({
            minFeeRate: MIN_FEE_RATE, maxFeeRate: MAX_FEE_RATE_TEST, feePurchaseLowerBound: FEE_PURCHASE_LOWER_BOUND
        });
    }

    function _buy(uint256 amount) internal {
        address[] memory buyers = new address[](1);
        buyers[0] = buyer;
        uint64[] memory scheduleIds = new uint64[](1);
        scheduleIds[0] = 1;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        IPurchaseRbtc(address(handler)).batchBuyRbtc(buyers, scheduleIds, amounts, 0, 0);
    }
}
