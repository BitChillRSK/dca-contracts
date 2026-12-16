// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {TokenHandler} from "../TokenHandler.sol";

/**
 * @title IdleHandler
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Base for the handlers that hold their stablecoin instead of lending it; each leaf adds a purchase route.
 * @dev Deposits stay on this contract as the stablecoin itself. There is no per-user handler ledger:
 *      schedule `tokenBalance` in DcaManager is the liability, and handler cash is the pooled cover.
 *      Withdrawals and batch funding take the amounts DcaManager supplies; an overstatement against
 *      another user's pooled cash is refused only by schedule ownership and the manager's balance
 *      checks, not by a shadow book here. A withdrawal also reverts unless the transfer lowers this
 *      handler's balance by exactly the amount sent, so a token cannot draw more pooled cash than the
 *      liability it retires.
 */
abstract contract IdleHandler is TokenHandler {
    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /**
     * @param dcaManager The DcaManager allowed to call deposit and withdraw.
     * @param stablecoin The ERC20 stablecoin this handler holds idle.
     */
    constructor(address dcaManager, address stablecoin) TokenHandler(dcaManager, stablecoin) {}

    /*//////////////////////////////////////////////////////////////
                           INTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /**
     * @dev Sum the batch's purchase amounts. Cash already sits on this handler; DcaManager debits
     *      each schedule before the call, so a second per-user book here would only re-store the
     *      same figures.
     */
    function _batchRetrieveStablecoin(address[] calldata, uint256[] memory purchaseAmounts)
        internal
        virtual
        override
        returns (uint256 totalWithdrawn)
    {
        uint256 purchaseCount = purchaseAmounts.length;
        for (uint256 i; i < purchaseCount; ++i) {
            // Each amount is a uint96, so the sum cannot overflow.
            unchecked {
                totalWithdrawn += purchaseAmounts[i];
            }
        }
    }
}
