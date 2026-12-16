// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, stdError} from "forge-std/Test.sol";
import {DcaManager} from "../../src/DcaManager.sol";
import {OperationsAdmin} from "../../src/OperationsAdmin.sol";
import {IdleDocHandlerMoc} from "../../src/idle/IdleDocHandlerMoc.sol";
import {TropykusDocHandlerMoc} from "../../src/tropykus-legacy/TropykusDocHandlerMoc.sol";
import {IDcaManager} from "../../src/interfaces/IDcaManager.sol";
import {ITokenHandler} from "../../src/interfaces/ITokenHandler.sol";
import {ILendingHandler} from "../../src/interfaces/ILendingHandler.sol";
import {IPurchaseFees} from "../../src/interfaces/IPurchaseFees.sol";
import {MockSenderDebitStablecoin} from "../mocks/MockSenderDebitStablecoin.sol";
import {MockKdocToken} from "../mocks/MockKdocToken.sol";
import {MockMocProxy} from "../mocks/MockMocProxy.sol";
import "../Constants.sol";
import {scheduleIdAt, scheduleCount, scheduleAt} from "test/utils/ScheduleAt.sol";

/**
 * @notice R133: a payout reverts unless the handler's own balance falls by exactly the amount it sent.
 * @dev The stablecoin mock starts 1:1. A test points it at one handler and has it debit that handler by more than
 * it sends (a surcharge on the sender) or credit it back (a rebate), around a withdrawal or a schedule deletion.
 * An idle handler pays from pooled cash that backs every schedule on the route, so the surcharge would come out of
 * other users' backing; a lending handler pays redeemed cash, so the surcharge can only draw on unbooked stray cash.
 * Either way the payout fails closed, with the schedule and the books untouched.
 */
contract OutboundBalanceMismatchTest is Test {
    address internal constant OWNER = address(0x1111);
    address internal constant ADMIN = address(0x2222);
    address internal constant SWAPPER = address(0x3333);
    address internal constant FEE_COLLECTOR = address(0x5555);
    address internal constant USER = address(0xA11CE);
    address internal constant OTHER = address(0xB0B);

    uint256 internal constant SURCHARGE = 1 ether; // extra debit on the handler per payout
    uint256 internal constant REQUESTED = 100 ether;
    uint256 internal constant STRAY_CASH = 10 ether; // unbooked cash sitting on a lending handler
    uint256 internal constant LENDING_ROUNDING_SLACK = 100;

    DcaManager internal dcaManager;
    OperationsAdmin internal operationsAdmin;
    MockSenderDebitStablecoin internal token;
    MockMocProxy internal mocProxy;

    IdleDocHandlerMoc internal idleHandler;
    TropykusDocHandlerMoc internal tropykusHandler;
    MockKdocToken internal kToken;

    function setUp() public {
        vm.prank(OWNER);
        operationsAdmin = new OperationsAdmin(OWNER);

        vm.prank(OWNER);
        dcaManager = new DcaManager(address(operationsAdmin), MIN_PURCHASE_PERIOD, MAX_SCHEDULES_PER_TOKEN, OWNER);

        // Starts 1:1; each test opts into a sender-side debit where it wants one.
        token = new MockSenderDebitStablecoin();

        vm.prank(OWNER);
        dcaManager.setTokenMinPurchaseAmount(address(token), MIN_PURCHASE_AMOUNT);

        mocProxy = new MockMocProxy(address(token));
        vm.deal(address(mocProxy), 100 ether);

        IPurchaseFees.FeeSettings memory feeSettings = IPurchaseFees.FeeSettings({
            minFeeRate: MIN_FEE_RATE, maxFeeRate: MAX_FEE_RATE_TEST, feePurchaseLowerBound: FEE_PURCHASE_LOWER_BOUND
        });

        idleHandler = new IdleDocHandlerMoc(
            address(dcaManager), address(token), FEE_COLLECTOR, address(mocProxy), feeSettings, OWNER
        );
        kToken = new MockKdocToken(address(token));
        tropykusHandler = new TropykusDocHandlerMoc(
            address(dcaManager), address(token), address(kToken), FEE_COLLECTOR, address(mocProxy), feeSettings, OWNER
        );

        vm.startPrank(OWNER);
        operationsAdmin.addSwapper(SWAPPER);
        operationsAdmin.registerRoute(TROPYKUS_INDEX, true);
        operationsAdmin.assignHandler(address(token), IDLE_INDEX, address(idleHandler));
        operationsAdmin.assignHandler(address(token), TROPYKUS_INDEX, address(tropykusHandler));
        vm.stopPrank();

        vm.prank(address(idleHandler));
        token.approve(address(mocProxy), type(uint256).max);
        vm.prank(address(tropykusHandler));
        token.approve(address(mocProxy), type(uint256).max);

        token.mint(USER, 10_000 ether);
        token.mint(OTHER, 10_000 ether);
        vm.prank(USER);
        token.approve(address(idleHandler), type(uint256).max);
        vm.prank(USER);
        token.approve(address(tropykusHandler), type(uint256).max);
        vm.prank(OTHER);
        token.approve(address(idleHandler), type(uint256).max);
        vm.prank(OTHER);
        token.approve(address(tropykusHandler), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                  IDLE HANDLER: POOLED CASH IS PROTECTED
    //////////////////////////////////////////////////////////////*/

    function test_idle_withdrawToken_revertsWhenTransferDebitsMoreThanSent() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        _surcharge(address(idleHandler));
        uint256 handlerCashBefore = token.balanceOf(address(idleHandler));
        uint256 userBefore = token.balanceOf(USER);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.withdrawToken(address(token), scheduleId, REQUESTED);

        // Full rollback: the schedule keeps its principal and the pooled cash is whole.
        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
        assertEq(token.balanceOf(address(idleHandler)), handlerCashBefore);
        assertEq(token.balanceOf(USER), userBefore);
        assertEq(scheduleAt(dcaManager, OTHER, address(token), 0).tokenBalance, REQUESTED);
    }

    function test_idle_withdrawTokenWithMaxSentinel_revertsWhenTransferDebitsMoreThanSent() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        _surcharge(address(idleHandler));

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.withdrawToken(address(token), scheduleId, type(uint256).max);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
    }

    function test_idle_deleteDcaSchedule_revertsWhenTransferDebitsMoreThanSent() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        _surcharge(address(idleHandler));
        uint256 handlerCashBefore = token.balanceOf(address(idleHandler));

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.deleteDcaSchedule(address(token), scheduleId, 0);

        // The deletion rolled back with the payout: the schedule still exists with its whole balance.
        assertEq(scheduleCount(dcaManager, USER, address(token)), 1);
        assertEq(scheduleIdAt(dcaManager, USER, address(token), 0), scheduleId);
        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
        assertEq(token.balanceOf(address(idleHandler)), handlerCashBefore);
    }

    function test_idle_withdrawToken_revertsWhenTransferCreditsHandlerBack() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        token.setAffectedSender(address(idleHandler));
        token.setSenderRebate(REQUESTED + SURCHARGE);

        // A balance that rises across the payout is not a mismatch amount: the checked subtraction panics,
        // as it does on the deposit side when a balance falls.
        vm.prank(USER);
        vm.expectRevert(stdError.arithmeticError);
        dcaManager.withdrawToken(address(token), scheduleId, REQUESTED);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
    }

    function test_idle_withdrawToken_revertsWhenTransferDebitsLessThanSent() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        token.setAffectedSender(address(idleHandler));
        token.setSenderRebate(SURCHARGE);

        // The balance still falls, but by less than the amount sent: also a mismatch.
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED - SURCHARGE
            )
        );
        dcaManager.withdrawToken(address(token), scheduleId, REQUESTED);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
    }

    function test_idle_withdrawTokenAndDelete_succeedWhenTokenIsOneToOne() public {
        _createSchedule(OTHER, IDLE_INDEX);
        uint64 scheduleId = _createSchedule(USER, IDLE_INDEX);
        // Aimed at the handler but with no surcharge or rebate set: nothing changes.
        token.setAffectedSender(address(idleHandler));
        uint256 handlerCashBefore = token.balanceOf(address(idleHandler));
        uint256 userBefore = token.balanceOf(USER);

        vm.expectEmit(true, true, true, true, address(idleHandler));
        emit ITokenHandler.TokenHandler__TokenWithdrawn(address(token), USER, 40 ether);
        vm.prank(USER);
        dcaManager.withdrawToken(address(token), scheduleId, 40 ether);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED - 40 ether);
        assertEq(token.balanceOf(USER), userBefore + 40 ether);
        assertEq(token.balanceOf(address(idleHandler)), handlerCashBefore - 40 ether);

        vm.expectEmit(true, true, true, true, address(dcaManager));
        emit IDcaManager.DcaManager__DcaScheduleDeleted(USER, address(token), scheduleId, REQUESTED - 40 ether);
        vm.prank(USER);
        dcaManager.deleteDcaSchedule(address(token), scheduleId, 0);

        assertEq(scheduleCount(dcaManager, USER, address(token)), 0);
        assertEq(token.balanceOf(USER), userBefore + REQUESTED);
        assertEq(token.balanceOf(address(idleHandler)), handlerCashBefore - REQUESTED);
        assertEq(scheduleAt(dcaManager, OTHER, address(token), 0).tokenBalance, REQUESTED);
    }

    /*//////////////////////////////////////////////////////////////
                  LENDING HANDLER: REDEEMED CASH PAYOUT
    //////////////////////////////////////////////////////////////*/

    function test_lending_withdrawToken_revertsWhenTransferDebitsMoreThanSent() public {
        uint64 scheduleId = _createSchedule(USER, TROPYKUS_INDEX);
        // The surcharge can only be paid from cash the handler holds beyond the redemption: stray cash.
        token.mint(address(tropykusHandler), STRAY_CASH);
        _surcharge(address(tropykusHandler));
        uint256 sharesBefore = tropykusHandler.getUserShares(USER);
        uint256 userBefore = token.balanceOf(USER);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.withdrawToken(address(token), scheduleId, REQUESTED);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
        assertEq(tropykusHandler.getUserShares(USER), sharesBefore);
        assertEq(token.balanceOf(address(tropykusHandler)), STRAY_CASH);
        assertEq(token.balanceOf(USER), userBefore);
    }

    function test_lending_withdrawTokenWithMaxSentinel_revertsWhenTransferDebitsMoreThanSent() public {
        uint64 scheduleId = _createSchedule(USER, TROPYKUS_INDEX);
        token.mint(address(tropykusHandler), STRAY_CASH);
        _surcharge(address(tropykusHandler));
        uint256 sharesBefore = tropykusHandler.getUserShares(USER);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.withdrawToken(address(token), scheduleId, type(uint256).max);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
        assertEq(tropykusHandler.getUserShares(USER), sharesBefore);
        assertEq(token.balanceOf(address(tropykusHandler)), STRAY_CASH);
    }

    function test_lending_deleteDcaSchedule_revertsWhenTransferDebitsMoreThanSent() public {
        uint64 scheduleId = _createSchedule(USER, TROPYKUS_INDEX);
        token.mint(address(tropykusHandler), STRAY_CASH);
        _surcharge(address(tropykusHandler));
        uint256 sharesBefore = tropykusHandler.getUserShares(USER);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITokenHandler.TokenHandler__WithdrawAmountMismatch.selector, REQUESTED, REQUESTED + SURCHARGE
            )
        );
        dcaManager.deleteDcaSchedule(address(token), scheduleId, 0);

        assertEq(scheduleCount(dcaManager, USER, address(token)), 1);
        assertEq(tropykusHandler.getUserShares(USER), sharesBefore);
        assertEq(token.balanceOf(address(tropykusHandler)), STRAY_CASH);
    }

    function test_lending_withdrawToken_revertsWhenTransferCreditsHandlerBack() public {
        uint64 scheduleId = _createSchedule(USER, TROPYKUS_INDEX);
        token.setAffectedSender(address(tropykusHandler));
        token.setSenderRebate(REQUESTED + SURCHARGE);

        vm.prank(USER);
        vm.expectRevert(stdError.arithmeticError);
        dcaManager.withdrawToken(address(token), scheduleId, REQUESTED);

        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED);
    }

    function test_lending_withdrawTokenAndDelete_succeedWhenTokenIsOneToOne() public {
        uint64 scheduleId = _createSchedule(USER, TROPYKUS_INDEX);
        token.setAffectedSender(address(tropykusHandler));
        uint256 userBefore = token.balanceOf(USER);

        vm.prank(USER);
        dcaManager.withdrawToken(address(token), scheduleId, 40 ether);
        assertEq(scheduleAt(dcaManager, USER, address(token), 0).tokenBalance, REQUESTED - 40 ether);
        assertApproxEqAbs(token.balanceOf(USER) - userBefore, 40 ether, LENDING_ROUNDING_SLACK);

        vm.prank(USER);
        dcaManager.deleteDcaSchedule(address(token), scheduleId, 0);
        assertEq(scheduleCount(dcaManager, USER, address(token)), 0);
        assertApproxEqAbs(token.balanceOf(USER) - userBefore, REQUESTED, LENDING_ROUNDING_SLACK);
        assertEq(token.balanceOf(address(tropykusHandler)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _surcharge(address handler) private {
        token.setAffectedSender(handler);
        token.setSenderSurcharge(SURCHARGE);
    }

    function _createSchedule(address who, uint256 routeIndex) private returns (uint64 scheduleId) {
        vm.prank(who);
        dcaManager.createDcaSchedule(address(token), REQUESTED, MIN_PURCHASE_AMOUNT, MIN_PURCHASE_PERIOD, routeIndex);
        scheduleId = scheduleIdAt(dcaManager, who, address(token), 0);
    }
}
