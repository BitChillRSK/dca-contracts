// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {LayerBankHandler} from "../../../src/layerbank/LayerBankHandler.sol";
import {PurchaseFees} from "../../../src/PurchaseFees.sol";
import {IdleDocHandlerMoc} from "../../../src/idle/IdleDocHandlerMoc.sol";
import {IdleHandlerDex} from "../../../src/idle/IdleHandlerDex.sol";

/// @notice Exposes LendingHandler internals through the production LayerBank adapter (RAY scale).
///         Nothing here re-implements BitChill arithmetic: every function forwards to the real code.
contract LendingHarness is LayerBankHandler {
    constructor(address dcaManager, address stablecoin, address aToken)
        LayerBankHandler(dcaManager, stablecoin, aToken)
    {}

    function toShares(uint256 stablecoinAmount, uint256 rate) external view returns (uint256) {
        return _stablecoinToShares(stablecoinAmount, rate);
    }

    function toStable(uint256 shares, uint256 rate) external view returns (uint256) {
        return _sharesToStablecoin(shares, rate);
    }

    /// @dev Production `_batchRetrieveStablecoin`; returns the (possibly clamped) weights too.
    function batchRetrieve(address[] calldata users, uint256[] memory purchaseAmounts)
        external
        returns (uint256 retrieved, uint256[] memory weights)
    {
        retrieved = _batchRetrieveStablecoin(users, purchaseAmounts);
        weights = purchaseAmounts;
    }

    /// @dev Production `_protocolRedeem` (reaches private `_underlyingForExactScaledBurn`).
    function protocolRedeem(uint256 shares, uint256 rate) external {
        _protocolRedeem(shares, rate);
    }
}

/// @notice Exposes the production fee computation.
contract FeeHarness is PurchaseFees {
    constructor(address collector, FeeSettings memory settings, address owner_)
        PurchaseFees(collector, settings, owner_)
    {}

    function fees(uint256[] memory purchaseAmounts)
        external
        view
        returns (uint256 totalFee, uint256[] memory netWeights, uint256 purchaseAmountsSum)
    {
        return _calculateFeeAndNetWeights(purchaseAmounts);
    }
}

/// @notice Production IdleHandlerDex leaf; exposes only the oracle floor reader.
contract DexFloorHarness is IdleHandlerDex {
    constructor(
        address dcaManager,
        address stablecoin,
        UniswapSettings memory uniswapSettings,
        address feeCollector,
        FeeSettings memory feeSettings,
        uint256 amountOutMinimumPercent,
        address initialOwner
    )
        IdleHandlerDex(
            dcaManager, stablecoin, uniswapSettings, feeCollector, feeSettings, amountOutMinimumPercent, initialOwner
        )
    {}

    function lowerBound(uint256 stablecoinAmount) external view returns (uint256) {
        return _getAmountOutLowerBound(stablecoinAmount);
    }
}
