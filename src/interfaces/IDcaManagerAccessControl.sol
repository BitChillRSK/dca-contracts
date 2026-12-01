// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

/**
 * @title IDcaManagerAccessControl
 * @author BitChill team: Antonio Rodríguez-Ynyesto
 * @notice Handler manager identity and access-control errors.
 * @dev Construction rejects a zero DcaManager. Only the pinned address may call `onlyDcaManager` entry points.
 */
interface IDcaManagerAccessControl {
    /*//////////////////////////////////////////////////////////////
                                GETTERS
    //////////////////////////////////////////////////////////////*/

    /// @notice The DcaManager allowed to call this handler's entry points.
    function i_dcaManager() external view returns (address);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/
    /// @notice Caller is not the DcaManager this handler was constructed with.
    error DcaManagerAccessControl__OnlyDcaManagerCanCall();
    /// @notice The DcaManager passed at construction is the zero address.
    error DcaManagerAccessControl__ZeroDcaManager();
}
