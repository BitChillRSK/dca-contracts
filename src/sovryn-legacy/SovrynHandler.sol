// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {LendingHandler} from "../LendingHandler.sol";
import {IiToken} from "./IiToken.sol";

/**
 * @title SovrynHandler
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Sovryn adapter: iToken mint/burn. Share accounting lives on LendingHandler.
 * @dev Test-only adapter, excluded from production deployment; local and fork lanes retain coverage.
 */
abstract contract SovrynHandler is LendingHandler {
    /*//////////////////////////////////////////////////////////////
                            STATE VARIABLES
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Sovryn iToken exchange-rate scale (1e18).
     * @return Always `1e18` for this protocol.
     */
    uint256 public constant EXCHANGE_RATE_DECIMALS = 1e18;

    /// @notice Sovryn iToken this handler mints and burns.
    IiToken public immutable i_iToken;

    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /**
     * @param dcaManager The DcaManager allowed to call this handler.
     * @param stablecoin The stablecoin this handler lends.
     * @param iToken Sovryn iToken for that stablecoin.
     */
    constructor(address dcaManager, address stablecoin, address iToken)
        LendingHandler(dcaManager, stablecoin, EXCHANGE_RATE_DECIMALS)
    {
        i_iToken = IiToken(iToken);
        if (i_iToken.loanTokenAddress() != stablecoin) {
            revert LendingHandler__UnderlyingMismatch();
        }
        _approveLendingSpender();
    }

    /*//////////////////////////////////////////////////////////////
                           INTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function _viewExchangeRate() internal view override returns (uint256) {
        return i_iToken.tokenPrice();
    }

    function _lendingSpender() internal view override returns (address) {
        return address(i_iToken);
    }

    /// @dev Mint only; the base credits the measured iToken gain, never `mint()`'s return value.
    function _protocolDeposit(uint256 stablecoinAmount) internal override {
        i_iToken.mint(address(this), stablecoinAmount);
    }

    /**
     * @dev Redeem iToken onto this contract. `burn()` can return GROSS while paying NET once an
     *      exit fee is on; the return is ignored and the base measures cash and iToken deltas.
     */
    function _protocolRedeem(uint256 sharesAmount, uint256) internal override {
        i_iToken.burn(address(this), sharesAmount);
    }

    function _receiptSharesBalance() internal view override returns (uint256) {
        return i_iToken.balanceOf(address(this));
    }

    /// @dev iToken transfers move share units, so the base's default transfer applies.
    function _receiptToken() internal view override returns (address) {
        return address(i_iToken);
    }
}
