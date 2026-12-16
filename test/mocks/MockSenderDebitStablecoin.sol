// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice ERC20 whose `transfer` can debit one chosen sender by more, or less, than the recipient gets.
/// @dev Models a listed upgradeable stablecoin that starts charging the *sender* a surcharge, or credits it a rebate,
/// on `transfer`. Only `transfer` is affected, so deposits through `transferFrom` stay 1:1.
contract MockSenderDebitStablecoin is ERC20 {
    /// @notice The only account whose outgoing transfers are altered.
    address public affectedSender;
    /// @notice Extra tokens burned from `affectedSender` on each of its transfers, on top of the amount sent.
    uint256 public senderSurcharge;
    /// @notice Tokens minted to `affectedSender` on each of its transfers, so its balance can end higher.
    uint256 public senderRebate;

    constructor() ERC20("SenderDebitStablecoin", "SDB") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setAffectedSender(address sender) external {
        affectedSender = sender;
    }

    function setSenderSurcharge(uint256 surcharge) external {
        senderSurcharge = surcharge;
    }

    function setSenderRebate(uint256 rebate) external {
        senderRebate = rebate;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        address from = _msgSender();
        _transfer(from, to, amount);
        if (from == affectedSender) {
            if (senderSurcharge > 0) _burn(from, senderSurcharge);
            if (senderRebate > 0) _mint(from, senderRebate);
        }
        return true;
    }
}
