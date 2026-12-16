// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {ITokenHandler} from "./interfaces/ITokenHandler.sol";
import {DcaManagerAccessControl} from "./DcaManagerAccessControl.sol";
import {StablecoinSource} from "./StablecoinSource.sol";

/**
 * @title TokenHandler
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Base contract for depositing and withdrawing a handler's stablecoin.
 */
abstract contract TokenHandler is ITokenHandler, ERC165, DcaManagerAccessControl, StablecoinSource {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /**
     * @param dcaManager The DcaManager allowed to call deposit and withdraw.
     * @param stablecoin The stablecoin this handler holds.
     */
    constructor(address dcaManager, address stablecoin)
        DcaManagerAccessControl(dcaManager)
        StablecoinSource(stablecoin)
    {}

    /*//////////////////////////////////////////////////////////////
                           EXTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc ITokenHandler
    function depositToken(address user, uint256 amount) external override onlyDcaManager {
        _depositToken(user, amount);
    }

    /// @inheritdoc ITokenHandler
    function withdrawToken(address user, uint256 amount)
        external
        override
        onlyDcaManager
        returns (uint256 withdrawnAmount)
    {
        return _withdrawToken(user, amount);
    }

    /*//////////////////////////////////////////////////////////////
                                GETTERS
    //////////////////////////////////////////////////////////////*/

    /// @dev ERC-165: `ITokenHandler` plus whatever the parent advertises.
    function supportsInterface(bytes4 interfaceID) public view virtual override returns (bool) {
        return interfaceID == type(ITokenHandler).interfaceId || super.supportsInterface(interfaceID);
    }

    /*//////////////////////////////////////////////////////////////
                           INTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @dev Pull `depositAmount` from `user` and revert unless the measured balance delta matches.
    function _depositToken(address user, uint256 depositAmount) internal virtual {
        uint256 balanceBefore = i_stablecoin.balanceOf(address(this));
        i_stablecoin.safeTransferFrom(user, address(this), depositAmount);
        // A falling balance breaks the deposit invariant and the checked subtraction panics.
        uint256 depositedAmount = i_stablecoin.balanceOf(address(this)) - balanceBefore;
        if (depositedAmount != depositAmount) {
            revert TokenHandler__DepositAmountMismatch(depositAmount, depositedAmount);
        }
        emit TokenHandler__TokenDeposited(address(i_stablecoin), user, depositAmount);
    }

    /// @dev Pay `withdrawalAmount` of the stablecoin to `user` and revert unless the measured balance delta matches.
    function _withdrawToken(address user, uint256 withdrawalAmount) internal virtual returns (uint256 withdrawnAmount) {
        uint256 balanceBefore = i_stablecoin.balanceOf(address(this));
        i_stablecoin.safeTransfer(user, withdrawalAmount);
        // A rising balance breaks the withdrawal invariant and the checked subtraction panics.
        withdrawnAmount = balanceBefore - i_stablecoin.balanceOf(address(this));
        if (withdrawnAmount != withdrawalAmount) {
            revert TokenHandler__WithdrawAmountMismatch(withdrawalAmount, withdrawnAmount);
        }
        emit TokenHandler__TokenWithdrawn(address(i_stablecoin), user, withdrawnAmount);
    }
}
