// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// @notice Minimal test doubles for halmos. They model only what the in-scope code reads; none of them
///         re-implements BitChill logic. Venue behaviour (half-up burn, measured payouts) mirrors the
///         assumptions AUDIT_GUIDE.md states for LayerBank, MoC and Uniswap.

contract HMockToken {
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(uint8 d) {
        decimals = d;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function burn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @notice aToken double: scaled balances only (the only quantity BitChill books against).
contract HMockAToken {
    address public immutable UNDERLYING_ASSET_ADDRESS;
    address public POOL;
    mapping(address => uint256) public scaledBalanceOf;

    constructor(address underlying) {
        UNDERLYING_ASSET_ADDRESS = underlying;
    }

    function setPool(address pool) external {
        POOL = pool;
    }

    function setScaled(address who, uint256 amount) external {
        scaledBalanceOf[who] = amount;
    }

    function burnScaled(address from, uint256 amount) external {
        require(msg.sender == POOL, "only pool");
        scaledBalanceOf[from] -= amount;
    }

    /// @dev Underlying-denominated transfer moving the half-up rayDiv of `amount` in scaled units
    ///      (live LayerBank behaviour per AUDIT_GUIDE.md:214 and LayerBankHandler.sol:101-106).
    function transfer(address to, uint256 amount) external returns (bool) {
        uint256 index = HMockPool(POOL).index();
        uint256 scaled = (amount * 1e27 + index / 2) / index;
        scaledBalanceOf[msg.sender] -= scaled;
        scaledBalanceOf[to] += scaled;
        return true;
    }
}

/// @notice Aave-v3-style pool double: half-up rayDiv burn on withdraw (the live LayerBank rounding
///         AUDIT_GUIDE.md:341-345 assumes), unlimited liquidity, index set by the test.
contract HMockPool {
    uint256 internal constant RAY = 1e27;
    HMockToken public immutable asset;
    HMockAToken public immutable aToken;
    uint256 public index = RAY;
    uint256 public lastWithdrawAmount;

    constructor(HMockToken a, HMockAToken aTok) {
        asset = a;
        aToken = aTok;
    }

    function setIndex(uint256 i) external {
        index = i;
    }

    function getReserveNormalizedIncome(address) external view returns (uint256) {
        return index;
    }

    function supply(address, uint256, address, uint16) external pure {
        revert("unused");
    }

    function withdraw(address, uint256 amount, address to) external returns (uint256) {
        uint256 burn = (amount * RAY + index / 2) / index;
        aToken.burnScaled(msg.sender, burn);
        asset.mint(to, amount);
        lastWithdrawAmount = amount;
        return amount;
    }
}

/// @notice MoC double: burns exactly the DOC requested from the caller and pays a preset native amount.
contract HMockMocProxy {
    HMockToken public immutable doc;
    uint256 public payout;

    constructor(HMockToken d) {
        doc = d;
    }

    function setPayout(uint256 p) external {
        payout = p;
    }

    function redeemFreeDoc(uint256 docAmount) external {
        doc.burn(msg.sender, docAmount);
        (bool ok,) = msg.sender.call{value: payout}("");
        require(ok, "pay");
    }

    receive() external payable {}
}

/// @notice MoC BTC/USD oracle double (18 decimals).
contract HMockOracle {
    uint256 public price;
    bool public valid = true;

    function setPrice(uint256 p) external {
        price = p;
    }

    function getPriceInfo() external view returns (uint256, bool, uint256) {
        return (price, valid, block.number);
    }
}
