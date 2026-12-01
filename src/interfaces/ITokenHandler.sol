// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IStablecoinSource} from "./IStablecoinSource.sol";

/**
 * @title ITokenHandler
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Deposit and withdraw the handler's stablecoin. Called only by DcaManager.
 */
interface ITokenHandler is IStablecoinSource {
    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/
    /// @notice Stablecoin was pulled from `user` onto this handler.
    event TokenHandler__TokenDeposited(address indexed token, address indexed user, uint256 amount);
    /**
     * @notice Principal left this handler to `user`. Interest payouts emit `InterestWithdrawn` instead.
     * @dev `amount` is the measured decrease in this handler's stablecoin balance. It can differ from
     *      requested principal on a lending route. A zero lending payout makes no transfer and emits
     *      no `TokenWithdrawn`; neither lending clamp emits a dedicated adjustment event.
     */
    event TokenHandler__TokenWithdrawn(address indexed token, address indexed user, uint256 amount);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/
    /**
     * @notice A nonnegative stablecoin receipt differs from the requested deposit after `transferFrom`.
     * @dev Fee-on-transfer is not a supported token class. A shortfall, zero receipt for a positive
     *      request, or over-delivery reverts with this error. A falling handler balance causes an
     *      arithmetic panic before this error check.
     * @param requested The amount the DCA manager asked this handler to pull from the user.
     * @param received The `balanceOf(address(this))` delta measured around `transferFrom`.
     */
    error TokenHandler__DepositAmountMismatch(uint256 requested, uint256 received);

    /*//////////////////////////////////////////////////////////////
                           EXTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Pull `amount` of this handler's stablecoin from `user` for DCA.
     * @param user The user making the deposit. Must have approved this handler.
     * @param amount The amount requested from the user.
     * @dev Measures a `balanceOf` delta around `transferFrom` and reverts `TokenHandler__DepositAmountMismatch`
     *      unless it equals `amount`. Callers credit `amount`; a successful call never received something else.
     *      A lending handler then requires the market to consume exactly that deposit and credits
     *      only the measured receipt-share gain; zero gained shares revert.
     */
    function depositToken(address user, uint256 amount) external;

    /**
     * @notice Send `amount` of this handler's stablecoin to `user`.
     * @param user The user receiving the withdrawal.
     * @param amount The amount requested. A lending handler may clamp first to the user's position;
     *        an idle handler pays the requested amount from pooled cash (schedule liability is the book).
     * @return withdrawnAmount The amount that left this contract, measured as a `balanceOf(address(this))`
     *         delta around `safeTransfer`. This measures handler cash, not the user's balance, and it is
     *         not what a schedule's principal is debited by: principal is reduced by the amount requested.
     *         On a lending route every redemption requires the external share decrease to equal the
     *         virtual share debit. Rounding, fees, or realized loss can reduce the payout without
     *         reducing the principal debit. A zero-value position returns zero without redemption, transfer,
     *         or a `TokenWithdrawn` event. Share rounding can also make the measured payout exceed the
     *         request, including by one token base unit. Neither the withdrawal clamp nor the batch
     *         funding clamp emits a dedicated adjustment event.
     */
    function withdrawToken(address user, uint256 amount) external returns (uint256 withdrawnAmount);
}
