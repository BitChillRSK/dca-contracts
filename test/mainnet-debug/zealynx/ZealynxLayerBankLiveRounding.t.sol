// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ILayerBankAToken} from "src/layerbank/ILayerBankAToken.sol";
import {ILayerBankPool} from "src/layerbank/ILayerBankPool.sol";

/**
 * @notice Zealynx probe. Extends the half-up burn and transfer checks of `LayerBankLivePoolProbe`, which cover the
 *         DOC market, to the USDRIF and 6-decimal USDT0 markets that the launch Dex handlers use.
 */
contract ZealynxLayerBankLiveRounding is Test {
    address internal constant POOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9;
    address internal constant USDRIF = 0x3A15461d8aE0F0Fb5Fa2629e9DA7D66A794a6e37;
    address internal constant USDT0 = 0x779Ded0c9e1022225f8E0630b35a9b54bE713736;
    address internal constant A_USDRIF = 0xc96fBD12bE56Dd565b258d243344bCf792A51128;
    address internal constant A_USDT0 = 0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0;
    /// @dev Block the checks were last run at; each test rolls the fork here.
    uint256 internal constant FORK_BLOCK = 9_484_547;

    function setUp() public {
        if (A_USDT0.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
    }

    function _fund(address token, uint256 amount) internal {
        deal(token, address(this), amount);
        assertEq(IERC20(token).balanceOf(address(this)), amount, "deal failed");
        IERC20(token).approve(POOL, amount);
        ILayerBankPool(POOL).supply(token, amount, address(this), 0);
    }

    function _burnProbe(address token, address aToken, uint256 supplied, uint256 unit) internal {
        _fund(token, supplied);
        uint256 index = ILayerBankPool(POOL).getReserveNormalizedIncome(token);
        console2.log("index", index);
        uint256 separating;
        uint256 halfUpHits;
        uint256 roundUpHits;
        for (uint256 i; i < 16; ++i) {
            uint256 amount = unit + i * 7;
            uint256 halfUp = (amount * 1e27 + index / 2) / index;
            uint256 roundUp = (amount * 1e27 + index - 1) / index;
            uint256 before = ILayerBankAToken(aToken).scaledBalanceOf(address(this));
            ILayerBankPool(POOL).withdraw(token, amount, address(this));
            uint256 burned = before - ILayerBankAToken(aToken).scaledBalanceOf(address(this));
            if (halfUp != roundUp) {
                ++separating;
                if (burned == halfUp) ++halfUpHits;
                if (burned == roundUp) ++roundUpHits;
            }
            assertTrue(burned == halfUp || burned == roundUp, "burn is neither half-up nor round-up");
        }
        console2.log("separating samples", separating);
        console2.log("half-up matches", halfUpHits);
        console2.log("round-up matches", roundUpHits);
        assertGt(separating, 0, "no separating sample");
        assertEq(halfUpHits, separating, "live Pool no longer burns half-up");
    }

    function _transferProbe(address token, address aToken, uint256 supplied, uint256 unit) internal {
        _fund(token, supplied);
        uint256 index = ILayerBankPool(POOL).getReserveNormalizedIncome(token);
        address recipient = makeAddr("recipient");
        uint256 separating;
        uint256 halfUpHits;
        for (uint256 i; i < 16; ++i) {
            uint256 amount = unit + i * 7;
            uint256 halfUp = (amount * 1e27 + index / 2) / index;
            uint256 roundUp = (amount * 1e27 + index - 1) / index;
            uint256 before = ILayerBankAToken(aToken).scaledBalanceOf(recipient);
            IERC20(aToken).transfer(recipient, amount);
            uint256 moved = ILayerBankAToken(aToken).scaledBalanceOf(recipient) - before;
            if (halfUp != roundUp) {
                ++separating;
                if (moved == halfUp) ++halfUpHits;
            }
        }
        console2.log("transfer separating", separating);
        console2.log("transfer half-up matches", halfUpHits);
        assertGt(separating, 0, "no separating sample");
        assertEq(halfUpHits, separating, "live aToken no longer transfers half-up");
    }

    function test_usdrif_burnHalfUp() public {
        _burnProbe(USDRIF, A_USDRIF, 1000 ether, 1 ether);
    }

    function test_usdt0_burnHalfUp() public {
        _burnProbe(USDT0, A_USDT0, 1000e6, 1e6);
    }

    function test_usdt0_transferHalfUp() public {
        _transferProbe(USDT0, A_USDT0, 1000e6, 1e6);
    }
}
