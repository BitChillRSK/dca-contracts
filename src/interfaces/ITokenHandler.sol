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
     * @dev `amount` is the stablecoin this handler paid out. It equals the measured decrease in this
     *      handler's balance, which a transfer that debits any other amount reverts. A lending payout is
     *      the measured redemption proceeds, so it can differ from the requested principal. A zero lending
     *      payout emits no `TokenWithdrawn`.
     */
    event TokenHandler__TokenWithdrawn(address indexed token, address indexed user, uint256 amount);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/
    /**
     * @notice The measured stablecoin receipt does not match the requested deposit.
     * @dev Fee-on-transfer is not a supported token class. This error covers shortfalls, including a
     *      zero receipt for a positive request, and over-delivery.
     * @param requested The amount the DCA manager asked this handler to pull from the user.
     * @param received The `balanceOf(address(this))` delta measured around `transferFrom`.
     */
    error TokenHandler__DepositAmountMismatch(uint256 requested, uint256 received);

    /**
     * @notice The measured fall in this handler's stablecoin balance does not match the amount it paid out.
     * @dev A transfer that debits the handler by more or less than it sends is not a supported token
     *      behaviour, and an idle handler pays from cash that backs every schedule on the route. A
     *      balance that rises across the payout reverts earlier, in the checked subtraction.
     * @param requested The amount this handler transferred to the user.
     * @param withdrawn The decrease in `balanceOf(address(this))` measured around `transfer`.
     */
    error TokenHandler__WithdrawAmountMismatch(uint256 requested, uint256 withdrawn);

    /*//////////////////////////////////////////////////////////////
                           EXTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Pull `amount` of this handler's stablecoin from `user` for DCA.
     * @param user The user making the deposit. Must have approved this handler.
     * @param amount The amount requested from the user.
     * @dev The measured `transferFrom` receipt must equal `amount`. A lending handler also requires
     *      exact market consumption and credits the measured receipt-share gain. Zero gained shares revert.
     */
    function depositToken(address user, uint256 amount) external;

    /**
     * @notice Withdraw stablecoin for `user` against the requested principal.
     * @param user The user receiving the withdrawal.
     * @param amount The amount requested. A lending handler may clamp first to the user's position;
     *        an idle handler pays the requested amount from pooled cash (schedule liability is the book).
     * @return withdrawnAmount The stablecoin paid out. The transfer itself must debit this handler by
     *         exactly that amount, so it equals the request on an idle handler and the redemption proceeds
     *         on a lending handler.
     * @dev The measured decrease in this handler's balance around the payout must equal the amount sent,
     *      or the call reverts `TokenHandler__WithdrawAmountMismatch`. Each lending redemption requires
     *      the external share decrease to equal the virtual share debit. A lending handler pays measured
     *      redemption proceeds, which can differ from the request through rounding, fees, or realized loss.
     *      A position worth zero stablecoin returns zero without redemption or transfer.
     *      The withdrawal clamp emits no dedicated event.
     */
    function withdrawToken(address user, uint256 amount) external returns (uint256 withdrawnAmount);
}
