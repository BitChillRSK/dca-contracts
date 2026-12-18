// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Vm} from "forge-std/Test.sol";
import {ZealynxFourLeafBase} from "./ZealynxFourLeafBase.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {toBatch} from "test/utils/BatchBuyOne.sol";
import {IOperationsAdmin} from "src/interfaces/IOperationsAdmin.sol";
import {ITokenHandler} from "src/interfaces/ITokenHandler.sol";
import {ILendingHandler} from "src/interfaces/ILendingHandler.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {IPurchaseUniswap} from "src/interfaces/IPurchaseUniswap.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @notice Checklist items: duplicates in input arrays, swap-and-pop deletion and id/index aliasing,
 *         unsafe downcasts, ERC-165 answers.
 */
contract ZealynxInputsAndCastsTest is ZealynxFourLeafBase {
    /*//////////////////////////////////////////////////////////////
                          DUPLICATES IN INPUTS
    //////////////////////////////////////////////////////////////*/

    /// @dev The same (token, route) twice in the rBTC bulk claim pays the credit once and skips the rest.
    function test_dup_withdrawAllAccumulatedRbtc_paysOnce() external {
        uint64 id = _createQuiet(USER, doc, 100 ether, 25 ether, 0);
        vm.prank(SWAPPER);
        dca.batchBuyRbtc(toBatch(_ids1(id), address(doc), 0));
        uint256 credit = idleDoc.getAccumulatedRbtcBalance(USER);
        assertGt(credit, 0);
        uint256 before = USER.balance;
        (address[] memory t, uint256[] memory r) = _dupPair(address(doc), 0);
        vm.recordLogs();
        vm.prank(USER);
        dca.withdrawAllAccumulatedRbtc(t, r);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(USER.balance - before, credit, "paid exactly the credit");
        assertEq(_only(logs, address(idleDoc), IPurchaseRbtc.PurchaseRbtc__rBtcWithdrawn.selector).length, 1);
        // After the claim the handler holds the collector's credit plus at most two floor remainders.
        assertLe(
            address(idleDoc).balance - idleDoc.getAccumulatedRbtcBalance(FEE_COLLECTOR), 2, "only floor dust remains"
        );
    }

    /// @dev The same lending pair twice in the bulk interest claim pays the interest once.
    function test_dup_withdrawAllAccumulatedInterest_paysOnce() external {
        _createQuiet(USER, doc, 10_000 ether, 25 ether, 1);
        vm.warp(block.timestamp + 365 days);
        uint256 quoted = dca.getAccruedInterest(USER, address(doc), 1);
        assertGt(quoted, 0);
        uint256 before = doc.balanceOf(USER);
        (address[] memory t, uint256[] memory r) = _dupPair(address(doc), 1);
        vm.recordLogs();
        vm.prank(USER);
        dca.withdrawAllAccumulatedInterest(t, r);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 paid = doc.balanceOf(USER) - before;
        assertGe(paid, quoted);
        assertLe(paid, quoted + 2, "at most rounding above the quote");
        assertEq(_only(logs, address(lbDoc), ILendingHandler.LendingHandler__InterestWithdrawn.selector).length, 1);
        assertEq(dca.getAccruedInterest(USER, address(doc), 1), 0);
    }

    /// @dev One schedule named in two handler batches of the same bundle: the second debit reverts the bundle.
    function test_dup_sameScheduleInTwoBatches_reverts() external {
        uint64 id = _createQuiet(USER, doc, 100 ether, 25 ether, 0);
        IDcaManager.Batch[] memory bs = new IDcaManager.Batch[](2);
        bs[0] = toBatch(_ids1(id), address(doc), 0);
        bs[1] = toBatch(_ids1(id), address(doc), 0);
        (bool ok, bytes4 sel) =
            _callAs(SWAPPER, address(dca), abi.encodeCall(IDcaManager.batchBuyRbtcAcrossHandlers, (bs)));
        assertFalse(ok);
        assertEq(sel, IDcaManager.DcaManager__CannotBuyIfPurchasePeriodHasNotElapsed.selector);
        assertEq(dca.getDcaSchedule(address(doc), id).tokenBalance, 100 ether, "no debit survives");
    }

    /// @dev A repeated buyer (two schedules, one user) in one lending batch: each row debits the
    ///      buyer's own book once; the sum of debits equals the receipt-share burn.
    function test_dup_repeatedBuyerLendingBatch_booksMatchBurn() external {
        uint64 a = _createQuiet(USER, doc, 100 ether, 25 ether, 1);
        uint64 b = _createQuiet(USER, doc, 100 ether, 30 ether, 1);
        uint64 c = _createQuiet(USER2, doc, 100 ether, 40 ether, 1);
        vm.warp(block.timestamp + 30 days);
        uint256 sharesU = lbDoc.getUserShares(USER);
        uint256 sharesU2 = lbDoc.getUserShares(USER2);
        uint256 handlerScaled = aDoc.scaledBalanceOf(address(lbDoc));
        vm.prank(SWAPPER);
        dca.batchBuyRbtc(toBatch(_ids3(a, b, c), address(doc), 1));
        uint256 debited = (sharesU - lbDoc.getUserShares(USER)) + (sharesU2 - lbDoc.getUserShares(USER2));
        assertEq(debited, handlerScaled - aDoc.scaledBalanceOf(address(lbDoc)), "book debits == burn");
        assertLe(lbDoc.getUserShares(USER) + lbDoc.getUserShares(USER2), aDoc.scaledBalanceOf(address(lbDoc)));
    }

    /*//////////////////////////////////////////////////////////////
                      SWAP-AND-POP AND ID ALIASING
    //////////////////////////////////////////////////////////////*/

    mapping(uint64 => uint256) private s_expectedBalance;
    mapping(uint64 => bool) private s_live;
    uint256 private s_liveCount;

    /// @dev Random deletion order over up to 10 schedules: the caller's list always equals the model
    ///      set, survivors keep their own storage, a stale index reverts, another user's id is refused,
    ///      and the other user's schedule is untouched. The model lives in storage (via-IR stack).
    function testFuzz_swapPop_matchesModel(uint8 nRaw, uint256 seed) external {
        uint256 n = bound(nRaw, 1, 10);
        for (uint256 i; i < n; ++i) {
            _createModel(25 ether + i * 1 ether);
        }
        uint64 other = _createQuiet(USER2, doc, 77 ether, 25 ether, 0);
        for (uint256 step; step < n; ++step) {
            _deleteStep(uint256(keccak256(abi.encode(seed, step))), other);
        }
        (uint64[] memory left,) = dca.getDcaSchedules(USER, address(doc));
        assertEq(left.length, 0);
        assertEq(dca.getDcaSchedule(address(doc), other).tokenBalance, 77 ether);
        assertEq(doc.balanceOf(address(idleDoc)), 77 ether, "idle cash == remaining balances");
    }

    function _createModel(uint256 deposit) private {
        uint64 id = _createQuiet(USER, doc, deposit, 25 ether, 0);
        s_expectedBalance[id] = deposit;
        s_live[id] = true;
        ++s_liveCount;
    }

    /// @dev One random deletion: list check, stale-index and foreign-id refusals, delete, model update.
    function _deleteStep(uint256 rand, uint64 other) private {
        uint64[] memory ids = _checkedList();
        uint256 m = ids.length;
        uint256 k = rand % m;
        uint64 victim = ids[k];
        if (m > 1) {
            _expectDeleteRevert(victim, (k + 1) % m, IDcaManager.DcaManager__ScheduleIdIndexMismatch.selector);
        }
        // Another user's id with a valid index into the caller's own list is refused on ownership.
        _expectDeleteRevert(other, k, IDcaManager.DcaManager__NotScheduleOwner.selector);
        vm.prank(USER);
        dca.deleteDcaSchedule(address(doc), victim, k);
        s_live[victim] = false;
        --s_liveCount;
        (bool ok, bytes4 sel) =
            _callAs(USER, address(dca), abi.encodeCall(IDcaManager.getDcaSchedule, (address(doc), victim)));
        assertFalse(ok);
        assertEq(sel, IDcaManager.DcaManager__InexistentSchedule.selector);
    }

    function _expectDeleteRevert(uint64 id, uint256 index, bytes4 want) private {
        (bool ok, bytes4 sel) =
            _callAs(USER, address(dca), abi.encodeCall(IDcaManager.deleteDcaSchedule, (address(doc), id, index)));
        assertFalse(ok, "delete accepted");
        assertEq(sel, want);
    }

    function _checkedList() private returns (uint64[] memory ids) {
        (ids,) = dca.getDcaSchedules(USER, address(doc));
        assertEq(ids.length, s_liveCount, "list length");
        for (uint256 i; i < ids.length; ++i) {
            _checkListed(ids, i);
        }
    }

    function _checkListed(uint64[] memory ids, uint256 i) private {
        uint64 id = ids[i];
        assertTrue(s_live[id], "id not in model");
        for (uint256 j = i + 1; j < ids.length; ++j) {
            assertTrue(ids[j] != id, "duplicate id in list");
        }
        IDcaManager.DcaSchedule memory sch = dca.getDcaSchedule(address(doc), id);
        assertEq(sch.user, USER);
        assertEq(sch.tokenBalance, s_expectedBalance[id], "survivor storage moved");
    }

    /*//////////////////////////////////////////////////////////////
                               DOWNCASTS
    //////////////////////////////////////////////////////////////*/

    function test_casts_revertInsteadOfTruncating() external {
        uint64 id = _createQuiet(USER, doc, 100 ether, 25 ether, 0);
        _fund(USER, doc, 1, 0);
        bytes4 cast = SafeCast.SafeCastOverflowedUintDowncast.selector;

        // Route index 2^32 would truncate to route 0 (the idle DOC handler) without SafeCast.
        _expectSel(
            USER,
            address(dca),
            abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), 100 ether, 25 ether, PERIOD, 2 ** 32)),
            cast
        );
        _expectSel(USER, address(ops), abi.encodeCall(IOperationsAdmin.getHandler, (address(doc), 2 ** 32)), cast);
        _expectSel(USER, address(ops), abi.encodeCall(IOperationsAdmin.getRouteClass, (2 ** 32)), cast);
        // Purchase amount 2^96 + 25e18 would truncate to 25e18.
        _expectSel(
            USER,
            address(dca),
            abi.encodeCall(IDcaManager.setPurchaseAmount, (address(doc), id, 2 ** 96 + 25 ether)),
            cast
        );
        // A whole-day period above uint32 would truncate. (Runtime division: a literal `2 ** 32 / 1 days`
        // is an exact rational in Solidity and would not be a whole number of days.)
        uint256 bigDays = uint256(2 ** 32) / 1 days + 1;
        _expectSel(
            USER,
            address(dca),
            abi.encodeCall(IDcaManager.setPurchasePeriod, (address(doc), id, bigDays * 1 days)),
            cast
        );
        // Deposit that pushes the balance past uint128.
        _expectSel(
            USER, address(dca), abi.encodeCall(IDcaManager.depositToken, (address(doc), id, type(uint128).max)), cast
        );
        // Bulk claims with an oversized route revert rather than reading route 0.
        address[] memory t = new address[](1);
        t[0] = address(doc);
        uint256[] memory r = new uint256[](1);
        r[0] = 2 ** 32;
        _expectSel(USER, address(dca), abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (t, r)), cast);
        // Owner setters.
        _expectSel(OWNER, address(dca), abi.encodeCall(IDcaManager.setMaxSchedulesPerToken, (2 ** 16)), cast);
        _expectSel(OWNER, address(ops), abi.encodeCall(IOperationsAdmin.registerRoute, (2 ** 32 + 1, true)), cast);
        assertEq(dca.getDcaSchedule(address(doc), id).tokenBalance, 100 ether);
    }

    function _expectSel(address as_, address target, bytes memory data, bytes4 want) private {
        (bool ok, bytes4 sel) = _callAs(as_, target, data);
        assertFalse(ok, "call succeeded");
        assertEq(sel, want, "wrong revert");
    }

    /*//////////////////////////////////////////////////////////////
                                ERC-165
    //////////////////////////////////////////////////////////////*/

    function test_erc165_answers() external {
        _erc165(address(idleDoc), false);
        _erc165(address(lbDoc), true);
        _erc165(address(idleDex), false);
        _erc165(address(lbDex), true);
        // `type(I).interfaceId` excludes inherited functions: ITokenHandler's id omits `i_stablecoin()`.
        assertEq(
            type(ITokenHandler).interfaceId,
            ITokenHandler.depositToken.selector ^ ITokenHandler.withdrawToken.selector,
            "ITokenHandler id = deposit ^ withdraw"
        );
    }

    function _erc165(address h, bool lends) private {
        assertTrue(IERC165(h).supportsInterface(type(IERC165).interfaceId), "IERC165");
        assertTrue(IERC165(h).supportsInterface(type(ITokenHandler).interfaceId), "ITokenHandler");
        assertEq(IERC165(h).supportsInterface(type(ILendingHandler).interfaceId), lends, "ILendingHandler");
        assertFalse(IERC165(h).supportsInterface(0xffffffff), "0xffffffff must be false");
        // Not advertised (Kann I-23 accepted): admission cannot see purchase capability.
        assertFalse(IERC165(h).supportsInterface(type(IPurchaseRbtc).interfaceId), "IPurchaseRbtc");
        assertFalse(IERC165(h).supportsInterface(type(IPurchaseUniswap).interfaceId), "IPurchaseUniswap");
    }
}
