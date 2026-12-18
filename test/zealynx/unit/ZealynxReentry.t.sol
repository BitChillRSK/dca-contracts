// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ZealynxFourLeafBase} from "./ZealynxFourLeafBase.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {toBatch} from "test/utils/BatchBuyOne.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {IDcaManagerAccessControl} from "src/interfaces/IDcaManagerAccessControl.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {MockStablecoin} from "test/mocks/MockStablecoin.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice A schedule owner whose native-rBTC `receive` re-enters a chosen target once and records
///         the outcome, plus the claim it reads mid-call. It never reverts, so the outer claim lands.
contract ZealynxReentrantClaimer {
    address private s_target;
    bytes private s_data;
    address private s_viewHandler;
    bool private s_armed;

    bool public reentryOk;
    bytes4 public reentrySelector;
    uint256 public claimSeenMidCall;
    bool public callbackRan;

    function exec(address target, bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function arm(address target, bytes calldata data, address viewHandler) external {
        s_target = target;
        s_data = data;
        s_viewHandler = viewHandler;
        s_armed = true;
    }

    receive() external payable {
        if (!s_armed) return;
        s_armed = false;
        callbackRan = true;
        claimSeenMidCall = IPurchaseRbtc(s_viewHandler).getAccumulatedRbtcBalance(address(this));
        bytes memory ret;
        (reentryOk, ret) = s_target.call(s_data);
        if (!reentryOk && ret.length >= 4) reentrySelector = bytes4(ret);
    }
}

/**
 * @notice Checklist items "reentrancy surfaces not covered by nonReentrant" and "view functions read
 *         mid-call", on the one place BitChill hands control to an untrusted account: the native
 *         rBTC payout (`PurchaseRbtc._withdrawRbtc`, `user.call{value:}`). Every DcaManager entry
 *         point is re-entered from the payout; each must fail on the transient guard specifically.
 */
contract ZealynxReentryTest is ZealynxFourLeafBase {
    ZealynxReentrantClaimer internal claimer;
    uint64 internal idleId;
    uint64 internal lendId;

    function setUp() public override {
        super.setUp();
        claimer = new ZealynxReentrantClaimer();
        idleId = _claimerCreate(doc, 1_000 ether, 25 ether, 0);
        lendId = _claimerCreate(doc, 10_000 ether, 25 ether, 1);
        uint64 dexId = _claimerCreate(usdx, 1_000 ether, 25 ether, 0);
        vm.startPrank(SWAPPER);
        dca.batchBuyRbtc(toBatch(_ids1(idleId), address(doc), 0));
        dca.batchBuyRbtc(toBatch(_ids1(dexId), address(usdx), 0));
        vm.stopPrank();
        vm.warp(block.timestamp + 365 days); // interest on the lending schedule
        // Spare DOC and allowances so every re-entered call is otherwise valid.
        doc.mint(address(claimer), 1_000 ether);
    }

    function _claimerCreate(MockStablecoin token, uint256 deposit, uint256 purchase, uint256 route)
        private
        returns (uint64 id)
    {
        token.mint(address(claimer), deposit);
        address handler = ops.getHandler(address(token), route);
        claimer.exec(address(token), abi.encodeCall(IERC20.approve, (handler, type(uint256).max)));
        claimer.exec(
            address(dca),
            abi.encodeCall(IDcaManager.createDcaSchedule, (address(token), deposit, purchase, PERIOD, route))
        );
        id = uint64(dca.getSchedulesCreatedCount());
    }

    /*//////////////////////////////////////////////////////////////
                        RE-ENTRY FROM THE rBTC PAYOUT
    //////////////////////////////////////////////////////////////*/

    function test_reentry_createDcaSchedule() external {
        _assertGuarded(abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), 100 ether, 25 ether, PERIOD, 0)));
    }

    function test_reentry_depositToken() external {
        _assertGuarded(abi.encodeCall(IDcaManager.depositToken, (address(doc), idleId, 1 ether)));
    }

    function test_reentry_setPurchaseAmount() external {
        _assertGuarded(abi.encodeCall(IDcaManager.setPurchaseAmount, (address(doc), idleId, 30 ether)));
    }

    function test_reentry_setPurchasePeriod() external {
        _assertGuarded(abi.encodeCall(IDcaManager.setPurchasePeriod, (address(doc), idleId, 14 days)));
    }

    function test_reentry_setSchedulePaused() external {
        _assertGuarded(abi.encodeCall(IDcaManager.setSchedulePaused, (address(doc), idleId, true)));
    }

    function test_reentry_deleteDcaSchedule() external {
        _assertGuarded(abi.encodeCall(IDcaManager.deleteDcaSchedule, (address(doc), idleId, 0)));
    }

    function test_reentry_withdrawToken() external {
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawToken, (address(doc), idleId, 1 ether)));
    }

    function test_reentry_withdrawTokenAndInterest() external {
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (address(doc), lendId, 1 ether)));
    }

    function test_reentry_topUpFromInterest() external {
        _assertGuarded(abi.encodeCall(IDcaManager.topUpFromInterest, (address(doc), lendId, 25 ether)));
    }

    function test_reentry_withdrawAllAccumulatedInterest() external {
        (address[] memory t, uint256[] memory r) = _pair(address(doc), 1);
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (t, r)));
    }

    function test_reentry_withdrawLendingShares() external {
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawLendingShares, (address(doc), 1)));
    }

    function test_reentry_withdrawAllAccumulatedRbtc_otherHandler() external {
        (address[] memory t, uint256[] memory r) = _pair(address(usdx), 0);
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (t, r)));
    }

    function test_reentry_batchBuyRbtc() external {
        _assertGuarded(abi.encodeCall(IDcaManager.batchBuyRbtc, (toBatch(_ids1(idleId), address(doc), 0))));
    }

    function test_reentry_batchBuyRbtcAcrossHandlers() external {
        IDcaManager.Batch[] memory bs = new IDcaManager.Batch[](1);
        bs[0] = toBatch(_ids1(idleId), address(doc), 0);
        _assertGuarded(abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (bs)));
    }

    /// @dev The Dex claim unwraps WRBTC first (2300-gas `transfer` into the handler), then pays.
    function test_reentry_fromDexPayout_depositToken() external {
        claimer.arm(
            address(dca), abi.encodeCall(IDcaManager.depositToken, (address(doc), idleId, 1 ether)), address(idleDex)
        );
        uint256 credit = idleDex.getAccumulatedRbtcBalance(address(claimer));
        _claim(address(usdx), 0);
        _assertOutcome(credit, address(claimer).balance);
    }

    /// @dev Direct handler entry from the payout callback: refused by `onlyDcaManager`.
    function test_reentry_handlerDirect_withdrawAccumulatedRbtc() external {
        claimer.arm(
            address(idleDex),
            abi.encodeCall(IPurchaseRbtc.withdrawAccumulatedRbtc, (address(claimer))),
            address(idleDoc)
        );
        _claim(address(doc), 0);
        assertTrue(claimer.callbackRan());
        assertFalse(claimer.reentryOk());
        assertEq(
            claimer.reentrySelector(), IDcaManagerAccessControl.DcaManagerAccessControl__OnlyDcaManagerCanCall.selector
        );
    }

    /*//////////////////////////////////////////////////////////////
                    CONTROL: THE SAME CALLS OUTSIDE A PAYOUT
    //////////////////////////////////////////////////////////////*/

    /// @dev Each user mutator re-entered above succeeds when called on its own, so the guard is the
    ///      only reason the re-entered call fails (purchases fail on `onlySwapper` instead).
    function test_control_directCallsSucceed() external {
        _direct(abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), 100 ether, 25 ether, PERIOD, 0)));
        _direct(abi.encodeCall(IDcaManager.depositToken, (address(doc), idleId, 1 ether)));
        _direct(abi.encodeCall(IDcaManager.setPurchaseAmount, (address(doc), idleId, 30 ether)));
        _direct(abi.encodeCall(IDcaManager.setPurchasePeriod, (address(doc), idleId, 14 days)));
        _direct(abi.encodeCall(IDcaManager.setSchedulePaused, (address(doc), idleId, true)));
        _direct(abi.encodeCall(IDcaManager.withdrawToken, (address(doc), idleId, 1 ether)));
        _direct(abi.encodeCall(IDcaManager.topUpFromInterest, (address(doc), lendId, 25 ether)));
        _direct(abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (address(doc), lendId, 1 ether)));
        (address[] memory t, uint256[] memory r) = _pair(address(doc), 1);
        _direct(abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (t, r)));
        _direct(abi.encodeCall(IDcaManager.withdrawLendingShares, (address(doc), 1)));
        (t, r) = _pair(address(usdx), 0);
        _direct(abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (t, r)));
        _direct(abi.encodeCall(IDcaManager.deleteDcaSchedule, (address(doc), idleId, 0)));
        (bool ok, bytes4 sel) = _callAs(
            address(claimer),
            address(claimer),
            abi.encodeCall(
                ZealynxReentrantClaimer.exec,
                (address(dca), abi.encodeCall(IDcaManager.batchBuyRbtc, (toBatch(_ids1(lendId), address(doc), 0))))
            )
        );
        assertFalse(ok);
        assertEq(sel, IDcaManager.DcaManager__UnauthorizedSwapper.selector);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _assertGuarded(bytes memory data) private {
        claimer.arm(address(dca), data, address(idleDoc));
        uint256 credit = idleDoc.getAccumulatedRbtcBalance(address(claimer));
        _claim(address(doc), 0);
        _assertOutcome(credit, address(claimer).balance);
    }

    function _assertOutcome(uint256 credit, uint256 nativeBalance) private {
        assertGt(credit, 0);
        assertTrue(claimer.callbackRan(), "payout callback did not run");
        assertFalse(claimer.reentryOk(), "re-entered call succeeded");
        assertEq(claimer.reentrySelector(), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(claimer.claimSeenMidCall(), 0, "mid-call view shows the post-claim state");
        assertEq(nativeBalance, credit, "outer claim paid in full");
    }

    function _claim(address token, uint256 route) private {
        (address[] memory t, uint256[] memory r) = _pair(token, route);
        claimer.exec(address(dca), abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (t, r)));
    }

    function _direct(bytes memory data) private {
        claimer.exec(address(dca), data);
    }
}
