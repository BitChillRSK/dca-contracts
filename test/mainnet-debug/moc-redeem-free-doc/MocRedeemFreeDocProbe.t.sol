// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMocProxy} from "src/interfaces/IMocProxy.sol";

/// @dev MoC's request entry, which `IMocProxy` omits because BitChill never calls it.
interface IMocRedeemDocRequest {
    function redeemDocRequest(uint256 docAmount) external;
}

/**
 * @title MocRedeemFreeDocProbe
 * @notice R71 evidence: live MoC `redeemFreeDoc` alone redeems DOC for rBTC. No prior
 *         `redeemDocRequest` is required for free DOC, and the request call itself pays nothing.
 *         BitChill purchases therefore call `redeemFreeDoc` only.
 * @dev Excluded from `make check` / `make fork-*` / CI (`test/mainnet-debug/`).
 *      Run: `make probe-moc-redeem-free-doc` (needs `RSK_MAINNET_RPC_URL`).
 *      MoC rejects high tx gas prices; pin under its live `maxGasPrice()`
 *      (30_300_000 wei = 0.0303 gwei on 2026-09-07; RSK network price was 0.026 gwei).
 */
contract MocRedeemFreeDocProbe is Test {
    address constant DOC = 0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db;
    address constant MOC_PROXY = 0xf773B590aF754D597770937Fa8ea7AbDf2668370;
    uint256 constant REDEEM_AMOUNT = 10 ether;
    /// @dev Funded with `deal` in each test, so the probe does not depend on a live holder's balance.
    address internal holder = makeAddr("docHolder");
    /// @dev RSK gas prices are ~1000x below Ethereum norms and MoC caps them; Anvil fork defaults
    ///      can exceed the cap. 20_000_000 wei is 0.02 gwei, under the 0.0303 gwei observed on
    ///      2026-09-07. Re-read `maxGasPrice()` on the MoC proxy if this ever reverts.
    uint256 constant MOC_SAFE_TX_GAS_PRICE = 20_000_000; // 0.02 gwei

    function test_redeemFreeDocAlonePaysRbtcWithoutPriorRequest() external {
        vm.txGasPrice(MOC_SAFE_TX_GAS_PRICE);

        deal(DOC, holder, REDEEM_AMOUNT);
        uint256 docBefore = IERC20(DOC).balanceOf(holder);

        uint256 rbtcBefore = holder.balance;

        vm.startPrank(holder);
        IERC20(DOC).approve(MOC_PROXY, REDEEM_AMOUNT);
        // No redeemDocRequest — free DOC redeems immediately.
        IMocProxy(MOC_PROXY).redeemFreeDoc(REDEEM_AMOUNT);
        vm.stopPrank();

        uint256 docSpent = docBefore - IERC20(DOC).balanceOf(holder);
        uint256 rbtcReceived = holder.balance - rbtcBefore;

        console2.log("block", block.number);
        console2.log("txGasPrice", tx.gasprice);
        console2.log("DOC spent", docSpent);
        console2.log("rBTC received", rbtcReceived);

        assertEq(docSpent, REDEEM_AMOUNT, "DOC not pulled for free redeem");
        assertGt(rbtcReceived, 0, "redeemFreeDoc alone must pay rBTC");
    }

    function test_redeemDocRequestDoesNotPayImmediateRbtc() external {
        vm.txGasPrice(MOC_SAFE_TX_GAS_PRICE);

        deal(DOC, holder, REDEEM_AMOUNT);
        uint256 docBefore = IERC20(DOC).balanceOf(holder);

        uint256 rbtcBefore = holder.balance;

        vm.startPrank(holder);
        // The deployed request function returns without moving tokens. It must not be required
        // before redeemFreeDoc, and it must not itself pay immediate rBTC.
        try IMocRedeemDocRequest(MOC_PROXY).redeemDocRequest(REDEEM_AMOUNT) {
            console2.log("redeemDocRequest: succeeded");
        } catch (bytes memory reason) {
            console2.log("redeemDocRequest: reverted (acceptable for this probe)");
            console2.logBytes(reason);
        }
        vm.stopPrank();

        uint256 rbtcDelta = holder.balance - rbtcBefore;
        uint256 docDelta = docBefore - IERC20(DOC).balanceOf(holder);

        console2.log("block", block.number);
        console2.log("DOC delta after request", docDelta);
        console2.log("rBTC delta after request", rbtcDelta);

        assertEq(rbtcDelta, 0, "redeemDocRequest must not pay immediate rBTC");
    }
}
