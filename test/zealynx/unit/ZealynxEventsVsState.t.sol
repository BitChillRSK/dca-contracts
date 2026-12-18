// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Vm} from "forge-std/Test.sol";
import {ZealynxFourLeafBase} from "./ZealynxFourLeafBase.sol";
import {MockStablecoin} from "test/mocks/MockStablecoin.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {toBatch} from "test/utils/BatchBuyOne.sol";
import {ITokenHandler} from "src/interfaces/ITokenHandler.sol";
import {ILendingHandler} from "src/interfaces/ILendingHandler.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";

/**
 * @notice Checklist item "events whose parameters disagree with the state change". Every event the
 *         off-chain monitoring reads on the user and purchase paths is decoded and compared with
 *         the measured state change it reports, on all four production leaf types.
 */
contract ZealynxEventsVsStateTest is ZealynxFourLeafBase {
    /*//////////////////////////////////////////////////////////////
                              PER-LEAF LIFECYCLE TESTS
    //////////////////////////////////////////////////////////////*/

    function test_events_idleMoc_lifecycle() external {
        _lifecycle(doc, 0, address(idleDoc), false);
    }

    function test_events_layerBankMoc_lifecycle() external {
        _lifecycle(doc, 1, address(lbDoc), false);
    }

    function test_events_idleDex_lifecycle() external {
        _lifecycle(usdx, 0, address(idleDex), true);
    }

    function test_events_layerBankDex_lifecycle() external {
        _lifecycle(usdx, 1, address(lbDex), true);
    }

    /// @dev Lending-only events: interest, top-up and in-kind share exit.
    function test_events_layerBankMoc_interestAndShares() external {
        _lendingExits(doc, address(lbDoc), aDocAddr());
    }

    function test_events_layerBankDex_interestAndShares() external {
        _lendingExits(usdx, address(lbDex), address(aUsdx));
    }

    function aDocAddr() private view returns (address) {
        return address(aDoc);
    }

    /*//////////////////////////////////////////////////////////////
                               LIFECYCLE
    //////////////////////////////////////////////////////////////*/

    function _lifecycle(MockStablecoin token, uint256 route, address handler, bool dex) private {
        uint64 a = _createChecked(USER, token, 300 ether, 100 ether, route);
        uint64 b = _createChecked(USER, token, 260 ether, 30 ether, route); // repeated buyer, below the fee bound
        uint64 c = _createChecked(USER2, token, 1_000 ether, 400 ether, route); // above the fee bound
        _depositChecked(USER, token, a, 7 ether);

        _purchaseChecked(address(token), route, handler, dex, _ids3(a, b, c));

        _withdrawChecked(USER, token, a, 50 ether);
        _deleteChecked(USER, token, b, 1); // b is at index 1 in USER's list
        _claimChecked(USER, address(token), route, handler);
        _claimChecked(FEE_COLLECTOR, address(token), route, handler);
    }

    function _createChecked(address user, MockStablecoin token, uint256 deposit, uint256 purchase, uint256 route)
        private
        returns (uint64 id)
    {
        _fund(user, token, deposit, route);
        uint256 userBefore = token.balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        dca.createDcaSchedule(address(token), deposit, purchase, PERIOD, route);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        id = _checkCreatedLog(logs, user, address(token));
        Vm.Log memory dEv =
            _one(logs, ops.getHandler(address(token), route), ITokenHandler.TokenHandler__TokenDeposited.selector);
        assertEq(abi.decode(dEv.data, (uint256)), userBefore - token.balanceOf(user), "TokenDeposited vs user delta");
    }

    function _checkCreatedLog(Vm.Log[] memory logs, address user, address token) private returns (uint64 id) {
        Vm.Log memory created = _one(logs, address(dca), IDcaManager.DcaManager__DcaScheduleCreated.selector);
        id = uint64(uint256(created.topics[3]));
        assertEq(_topicAddr(created, 1), user, "created.user");
        assertEq(_topicAddr(created, 2), token, "created.token");
        (uint256 dep, uint256 pur, uint256 per, uint256 rt) =
            abi.decode(created.data, (uint256, uint256, uint256, uint256));
        IDcaManager.DcaSchedule memory s = dca.getDcaSchedule(token, id);
        assertEq(dep, s.tokenBalance, "created.depositAmount vs storage");
        assertEq(pur, s.purchaseAmount, "created.purchaseAmount vs storage");
        assertEq(per, s.purchasePeriod, "created.purchasePeriod vs storage");
        assertEq(rt, s.routeIndex, "created.routeIndex vs storage");
        assertEq(s.user, user);
    }

    function _depositChecked(address user, MockStablecoin token, uint64 id, uint256 amount) private {
        IDcaManager.DcaSchedule memory s = dca.getDcaSchedule(address(token), id);
        _fund(user, token, amount, s.routeIndex);
        vm.recordLogs();
        vm.prank(user);
        dca.depositToken(address(token), id, amount);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory u = _one(logs, address(dca), IDcaManager.DcaManager__TokenBalanceUpdated.selector);
        assertEq(uint64(uint256(u.topics[2])), id);
        assertEq(abi.decode(u.data, (uint256)), dca.getDcaSchedule(address(token), id).tokenBalance, "deposit TBU");
        assertEq(abi.decode(u.data, (uint256)), s.tokenBalance + amount);
    }

    struct PurchaseSnap {
        uint256 outBefore;
        uint256 feeClaimBefore;
        uint256 userClaimBefore;
        uint256 user2ClaimBefore;
        uint256 receiptBefore;
    }

    function _purchaseChecked(address token, uint256 route, address handler, bool dex, uint64[] memory ids) private {
        PurchaseSnap memory snap = PurchaseSnap({
            outBefore: dex ? wrbtc.balanceOf(handler) : handler.balance,
            feeClaimBefore: IPurchaseRbtc(handler).getAccumulatedRbtcBalance(FEE_COLLECTOR),
            userClaimBefore: IPurchaseRbtc(handler).getAccumulatedRbtcBalance(USER),
            user2ClaimBefore: IPurchaseRbtc(handler).getAccumulatedRbtcBalance(USER2),
            receiptBefore: route == 1 ? _scaled(token, handler) : 0
        });

        vm.recordLogs();
        vm.prank(SWAPPER);
        dca.batchBuyRbtc(toBatch(ids, token, route));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Batch total: measured output and gross input.
        Vm.Log memory okLog = _one(logs, handler, IPurchaseRbtc.PurchaseRbtc__SuccessfulRbtcBatchPurchase.selector);
        (uint256 q, uint256 spent) = abi.decode(okLog.data, (uint256, uint256));
        uint256 outAfter = dex ? wrbtc.balanceOf(handler) : handler.balance;
        assertEq(q, outAfter - snap.outBefore, "Successful.totalPurchasedRbtc vs measured output");

        _checkRows(logs, token, handler, ids, snap, q, spent);
        _checkFee(logs, handler, snap, q);
        if (route == 1) _checkLendingPurchase(logs, token, handler, snap, spent, ids);
        else assertEq(spent, _sumPurchase(token, ids), "idle gross == sum of nominal amounts");
    }

    function _checkRows(
        Vm.Log[] memory logs,
        address token,
        address handler,
        uint64[] memory ids,
        PurchaseSnap memory snap,
        uint256 q,
        uint256 spent
    ) private {
        Vm.Log[] memory bought = _only(logs, handler, IPurchaseRbtc.PurchaseRbtc__RbtcBought.selector);
        Vm.Log[] memory tbu = _only(logs, address(dca), IDcaManager.DcaManager__TokenBalanceUpdated.selector);
        assertEq(bought.length, ids.length, "one RbtcBought per row");
        assertEq(tbu.length, ids.length, "one TokenBalanceUpdated per row");
        uint256 userSum;
        uint256 user2Sum;
        uint256 spentSum;
        for (uint256 i; i < ids.length; ++i) {
            IDcaManager.DcaSchedule memory s = dca.getDcaSchedule(token, ids[i]);
            assertEq(uint64(uint256(bought[i].topics[3])), ids[i], "RbtcBought.scheduleId order");
            assertEq(_topicAddr(bought[i], 1), s.user, "RbtcBought.user is schedule owner");
            assertEq(_topicAddr(bought[i], 2), token, "RbtcBought.tokenSpent");
            assertEq(uint64(uint256(tbu[i].topics[2])), ids[i], "TBU id order");
            assertEq(abi.decode(tbu[i].data, (uint256)), s.tokenBalance, "TBU vs stored balance");
            (uint256 r, uint256 sp) = abi.decode(bought[i].data, (uint256, uint256));
            if (s.user == USER) userSum += r;
            else user2Sum += r;
            spentSum += sp;
        }
        assertEq(userSum, IPurchaseRbtc(handler).getAccumulatedRbtcBalance(USER) - snap.userClaimBefore, "USER credit");
        assertEq(
            user2Sum, IPurchaseRbtc(handler).getAccumulatedRbtcBalance(USER2) - snap.user2ClaimBefore, "USER2 credit"
        );
        assertLe(spentSum, spent, "sum amountSpent <= gross");
        assertLe(spent - spentSum, ids.length, "amountSpent floor dust <= one wei per row");
        assertLe(userSum + user2Sum, q);
    }

    function _checkFee(Vm.Log[] memory logs, address handler, PurchaseSnap memory snap, uint256 q) private {
        Vm.Log memory f = _one(logs, handler, IPurchaseFees.PurchaseFees__FeeCredited.selector);
        assertEq(_topicAddr(f, 1), FEE_COLLECTOR, "FeeCredited.collector");
        (uint256 feeRbtc,) = abi.decode(f.data, (uint256, uint256));
        assertEq(
            feeRbtc,
            IPurchaseRbtc(handler).getAccumulatedRbtcBalance(FEE_COLLECTOR) - snap.feeClaimBefore,
            "FeeCredited.rbtcAmount vs collector credit"
        );
        assertLe(feeRbtc, q);
    }

    function _checkLendingPurchase(
        Vm.Log[] memory logs,
        address token,
        address handler,
        PurchaseSnap memory snap,
        uint256 spent,
        uint64[] memory ids
    ) private {
        Vm.Log memory rb = _one(logs, handler, ILendingHandler.LendingHandler__SharesRedeemedBatch.selector);
        (uint256 cash, uint256 shares) = abi.decode(rb.data, (uint256, uint256));
        assertEq(cash, spent, "SharesRedeemedBatch.underlying == Successful.totalStablecoinAmountSpent");
        assertEq(shares, snap.receiptBefore - _scaled(token, handler), "SharesRedeemedBatch.shares vs receipt delta");
        Vm.Log[] memory us = _only(logs, handler, ILendingHandler.LendingHandler__UserSharesUpdated.selector);
        assertEq(us.length, ids.length, "one UserSharesUpdated per row");
        // The last update per user equals the stored book.
        for (uint256 i; i < us.length; ++i) {
            address u = _topicAddr(us[i], 1);
            bool last = true;
            for (uint256 j = i + 1; j < us.length; ++j) {
                if (_topicAddr(us[j], 1) == u) last = false;
            }
            (, uint256 newShares) = abi.decode(us[i].data, (uint256, uint256));
            if (last) assertEq(newShares, ILendingHandler(handler).getUserShares(u), "UserSharesUpdated.new vs book");
        }
    }

    function _withdrawChecked(address user, MockStablecoin token, uint64 id, uint256 amount) private {
        address handler = ops.getHandler(address(token), dca.getDcaSchedule(address(token), id).routeIndex);
        uint256 before = token.balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        dca.withdrawToken(address(token), id, amount);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory w = _one(logs, handler, ITokenHandler.TokenHandler__TokenWithdrawn.selector);
        assertEq(abi.decode(w.data, (uint256)), token.balanceOf(user) - before, "TokenWithdrawn vs user delta");
        Vm.Log memory u = _one(logs, address(dca), IDcaManager.DcaManager__TokenBalanceUpdated.selector);
        assertEq(abi.decode(u.data, (uint256)), dca.getDcaSchedule(address(token), id).tokenBalance, "withdraw TBU");
    }

    function _deleteChecked(address user, MockStablecoin token, uint64 id, uint256 index) private {
        uint256 before = token.balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        dca.deleteDcaSchedule(address(token), id, index);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory d = _one(logs, address(dca), IDcaManager.DcaManager__DcaScheduleDeleted.selector);
        assertEq(uint64(uint256(d.topics[3])), id);
        assertEq(abi.decode(d.data, (uint256)), token.balanceOf(user) - before, "Deleted.refundedAmount vs user delta");
    }

    function _claimChecked(address user, address token, uint256 route, address handler) private {
        uint256 credit = IPurchaseRbtc(handler).getAccumulatedRbtcBalance(user);
        assertGt(credit, 0, "nothing to claim");
        uint256 before = user.balance;
        (address[] memory t, uint256[] memory r) = _pair(token, route);
        vm.recordLogs();
        vm.prank(user);
        dca.withdrawAllAccumulatedRbtc(t, r);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory w = _one(logs, handler, IPurchaseRbtc.PurchaseRbtc__rBtcWithdrawn.selector);
        assertEq(_topicAddr(w, 1), user);
        assertEq(abi.decode(w.data, (uint256)), user.balance - before, "rBtcWithdrawn vs native delta");
        assertEq(user.balance - before, credit, "claim pays the whole credit");
        assertEq(IPurchaseRbtc(handler).getAccumulatedRbtcBalance(user), 0);
    }

    /*//////////////////////////////////////////////////////////////
                         LENDING EXITS AND TOP-UP
    //////////////////////////////////////////////////////////////*/

    function _lendingExits(MockStablecoin token, address handler, address aToken) private {
        uint64 a = _createQuiet(USER, token, 5_000 ether, 25 ether, 1);
        _createQuiet(USER, token, 2_000 ether, 100 ether, 1);
        vm.warp(block.timestamp + 365 days); // ~5% index growth in the mock
        _topUpChecked(token, a);
        _interestChecked(token, handler);
        _sharesChecked(token, handler, aToken);
    }

    /// @dev Top-up: no tokens move; balance event and top-up event agree with storage.
    function _topUpChecked(MockStablecoin token, uint64 a) private {
        uint256 tb = dca.getDcaSchedule(address(token), a).tokenBalance;
        vm.recordLogs();
        vm.prank(USER);
        dca.topUpFromInterest(address(token), a, 50 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory top = _one(logs, address(dca), IDcaManager.DcaManager__ScheduleToppedUpFromInterest.selector);
        assertEq(abi.decode(top.data, (uint256)), 50 ether);
        Vm.Log memory u = _one(logs, address(dca), IDcaManager.DcaManager__TokenBalanceUpdated.selector);
        assertEq(abi.decode(u.data, (uint256)), tb + 50 ether);
        assertEq(dca.getDcaSchedule(address(token), a).tokenBalance, tb + 50 ether);
    }

    /// @dev Interest withdrawal: event amounts equal the user's measured receipt.
    function _interestChecked(MockStablecoin token, address handler) private {
        uint256 before = token.balanceOf(USER);
        (address[] memory t, uint256[] memory r) = _pair(address(token), 1);
        vm.recordLogs();
        vm.prank(USER);
        dca.withdrawAllAccumulatedInterest(t, r);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 received = token.balanceOf(USER) - before;
        assertGt(received, 0);
        Vm.Log memory iw = _one(logs, handler, ILendingHandler.LendingHandler__InterestWithdrawn.selector);
        assertEq(abi.decode(iw.data, (uint256)), received, "InterestWithdrawn vs user delta");
        Vm.Log memory sr = _one(logs, handler, ILendingHandler.LendingHandler__SharesRedeemed.selector);
        (uint256 cash,) = abi.decode(sr.data, (uint256, uint256));
        assertEq(cash, received, "SharesRedeemed.underlying vs user delta");
    }

    /// @dev In-kind share exit: SharesWithdrawn equals the handler's receipt-share fall and the user's gain.
    function _sharesChecked(MockStablecoin token, address handler, address aToken) private {
        uint256 hBefore = MockAT(aToken).scaledBalanceOf(handler);
        uint256 uBefore = MockAT(aToken).scaledBalanceOf(USER);
        vm.recordLogs();
        vm.prank(USER);
        dca.withdrawLendingShares(address(token), 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory sw = _one(logs, handler, ILendingHandler.LendingHandler__SharesWithdrawn.selector);
        uint256 moved = abi.decode(sw.data, (uint256));
        assertEq(moved, hBefore - MockAT(aToken).scaledBalanceOf(handler), "SharesWithdrawn vs handler fall");
        assertEq(moved, MockAT(aToken).scaledBalanceOf(USER) - uBefore, "SharesWithdrawn vs user gain");
        assertEq(_only(logs, address(dca), IDcaManager.DcaManager__TokenBalanceUpdated.selector).length, 2);
        assertEq(ILendingHandler(handler).getUserShares(USER), 0, "remainder <= 1 forfeited");
    }

    /*//////////////////////////////////////////////////////////////
                                 UTILS
    //////////////////////////////////////////////////////////////*/

    function _scaled(address token, address handler) private view returns (uint256) {
        address aToken = token == address(doc) ? address(aDoc) : address(aUsdx);
        return MockAT(aToken).scaledBalanceOf(handler);
    }

    function _sumPurchase(address token, uint64[] memory ids) private view returns (uint256 sum) {
        for (uint256 i; i < ids.length; ++i) {
            sum += dca.getDcaSchedule(token, ids[i]).purchaseAmount;
        }
    }
}

interface MockAT {
    function scaledBalanceOf(address account) external view returns (uint256);
}
