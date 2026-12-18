// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MockWrbtcToken} from "test/mocks/MockWrbtcToken.sol";
import {IUniswapV3SwapRouter} from "src/interfaces/IUniswapV3SwapRouter.sol";

/// @notice ZEALYNX (test-only): decimal-aware linear SwapRouter02 stand-in for a 6-decimal stablecoin.
///         The repo's MockSwapRouter02 prices `amountIn` as if it had 18 decimals, so it cannot model
///         USDT0. Output = amountIn · 10^(18 − decimals) · 997 / (1000 · price), price in whole USD per
///         BTC. Pulls the whole input (full fill) and pays WRBTC to the caller, like the repo mock.
contract ZealynxRouter6 is IUniswapV3SwapRouter {
    MockWrbtcToken private immutable i_wrbtc;
    uint256 public s_price;

    constructor(MockWrbtcToken wrbtc, uint256 price) {
        i_wrbtc = wrbtc;
        s_price = price;
    }

    function setPrice(uint256 price) external {
        s_price = price;
    }

    function quote(address tokenIn, uint256 amountIn) public view returns (uint256) {
        uint256 scale = 10 ** (18 - IERC20Metadata(tokenIn).decimals());
        return amountIn * scale * 997 / (1000 * s_price);
    }

    function exactInput(ExactInputParams calldata params) external payable override returns (uint256 amountOut) {
        require(params.amountIn > 0, "AmountIn must be greater than zero");
        require(params.path.length >= 20, "Path too short");
        address tokenIn = address(uint160(bytes20(params.path[:20])));
        amountOut = quote(tokenIn, params.amountIn);
        require(params.amountOutMinimum <= amountOut, "Insufficient output amount");
        require(IERC20(tokenIn).transferFrom(msg.sender, address(this), params.amountIn), "transferFrom failed");
        i_wrbtc.deposit{value: amountOut}(msg.sender);
    }

    receive() external payable {}
}
