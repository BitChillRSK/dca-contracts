// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {KontrolBase} from "./KontrolBase.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";

/**
 * @dev K1b, K1c and K2 with ENUMERATED storage keys.
 *
 *      Why: Kontrol's default keccak assumptions treat a mapping key built from a symbolic address or id
 *      as distinct from every concrete key written in setUp, so a symbolic (token, scheduleId) never
 *      reaches a real schedule, and a planted bug on a real schedule would go undetected. Here
 *      every value that becomes a mapping key is chosen from the concrete keys setUp wrote, plus one
 *      symbolic "other" value constrained to differ from all of them, whose lookups are then correctly
 *      empty. Amounts, periods and the window offset stay symbolic.
 *
 *      Callers: the 14 accounts that hold state after setUp, plus any other address.
 *      Tokens: DOC, or any other address. Ids: 1-4, or any other id. Routes: 0, 1, or any other route.
 */
contract CaseProofs is KontrolBase {
    /*//////////////////////////////////////////////////////////////
                              ENUMERATION
    //////////////////////////////////////////////////////////////*/

    function _assumeUnknown(address a) internal view {
        vm.assume(a != ALICE);
        vm.assume(a != BOB);
        vm.assume(a != address(idle));
        vm.assume(a != address(lb));
        vm.assume(a != address(aToken));
        vm.assume(a != address(pool));
        vm.assume(a != address(moc));
        vm.assume(a != address(dca));
        vm.assume(a != address(ops));
        vm.assume(a != address(doc));
        vm.assume(a != SWAPPER);
        vm.assume(a != OWNER);
        vm.assume(a != FEE_COLLECTOR);
        vm.assume(a != address(this));
        vm.assume(a != address(vm));
    }

    function _who(uint8 w, address other) internal view returns (address) {
        vm.assume(w < 15);
        if (w == 0) return ALICE;
        if (w == 1) return BOB;
        if (w == 2) return address(idle);
        if (w == 3) return address(lb);
        if (w == 4) return address(aToken);
        if (w == 5) return address(pool);
        if (w == 6) return address(moc);
        if (w == 7) return address(dca);
        if (w == 8) return address(ops);
        if (w == 9) return address(doc);
        if (w == 10) return SWAPPER;
        if (w == 11) return OWNER;
        if (w == 12) return FEE_COLLECTOR;
        if (w == 13) return address(this);
        _assumeUnknown(other);
        return other;
    }

    function _tok(bool isDoc, address otherTok) internal view returns (address) {
        if (isDoc) return address(doc);
        vm.assume(otherTok != address(doc));
        return otherTok;
    }

    function _id(uint8 s, uint64 otherId) internal pure returns (uint64) {
        vm.assume(s < 5);
        if (s == 0) return 1;
        if (s == 1) return 2;
        if (s == 2) return 3;
        if (s == 3) return 4;
        vm.assume(otherId == 0 || otherId > 4);
        return otherId;
    }

    function _route(uint8 s, uint256 otherRoute) internal pure returns (uint256) {
        vm.assume(s < 3);
        if (s == 0) return 0;
        if (s == 1) return 1;
        vm.assume(otherRoute > 1);
        return otherRoute;
    }

    function _index(uint8 s, uint256 otherIndex) internal pure returns (uint256) {
        vm.assume(s < 4);
        if (s == 0) return 0;
        if (s == 1) return 1;
        if (s == 2) return 2;
        vm.assume(otherIndex > 2);
        return otherIndex;
    }

    /*//////////////////////////////////////////////////////////////
                         K1b: not invalidated
    //////////////////////////////////////////////////////////////*/

    struct Snap {
        IDcaManager.DcaSchedule[4] s;
        uint64[] aliceIds;
        uint64[] bobIds;
        uint256 aliceShares;
        uint256 bobShares;
        uint256 fromBlock;
    }

    function _snap() internal view returns (Snap memory snap) {
        for (uint64 i; i < 4; ++i) {
            snap.s[i] = dca.getDcaSchedule(address(doc), i + 1);
        }
        snap.aliceIds = _ids(ALICE);
        snap.bobIds = _ids(BOB);
        snap.aliceShares = lb.getUserShares(ALICE);
        snap.bobShares = lb.getUserShares(BOB);
        snap.fromBlock = dca.getUserMutationsAllowedFromBlock();
    }

    function _assertPrefix(uint64[] memory before, uint64[] memory afterIds) internal {
        assertGe(afterIds.length, before.length, "id list shrank");
        for (uint256 j; j < before.length; ++j) {
            assertEq(afterIds[j], before[j], "id moved");
        }
    }

    function _assertNotInvalidated(Snap memory b) internal {
        for (uint64 i; i < 4; ++i) {
            IDcaManager.DcaSchedule memory a = dca.getDcaSchedule(address(doc), i + 1);
            assertEq(a.user, b.s[i].user, "owner");
            assertEq(a.purchaseAmount, b.s[i].purchaseAmount, "purchaseAmount");
            assertEq(a.purchasePeriod, b.s[i].purchasePeriod, "purchasePeriod");
            assertEq(a.paused, b.s[i].paused, "paused");
            assertEq(a.cadenceAnchor, b.s[i].cadenceAnchor, "cadenceAnchor");
            assertEq(a.routeIndex, b.s[i].routeIndex, "routeIndex");
            assertGe(a.tokenBalance, b.s[i].tokenBalance, "tokenBalance fell");
        }
        _assertPrefix(b.aliceIds, _ids(ALICE));
        _assertPrefix(b.bobIds, _ids(BOB));
        assertGe(lb.getUserShares(ALICE), b.aliceShares, "alice shares fell");
        assertGe(lb.getUserShares(BOB), b.bobShares, "bob shares fell");
        assertEq(dca.getUserMutationsAllowedFromBlock(), b.fromBlock, "window moved");
    }

    function test_K1b_createDcaSchedule(
        uint8 w,
        address other,
        uint8 rs,
        uint256 ro,
        uint256 dep,
        uint256 amt,
        uint256 per
    ) public {
        address c = _who(w, other);
        uint256 r = _route(rs, ro);
        Snap memory b = _snap();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), dep, amt, per, r)));
        if (ok) _assertNotInvalidated(b);
    }

    function test_K1b_depositToken(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, uint256 amt)
        public
    {
        address c = _who(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Snap memory b = _snap();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.depositToken, (t, id, amt)));
        if (ok) _assertNotInvalidated(b);
    }

    function test_K1b_topUpFromInterest(
        uint8 w,
        address other,
        bool isDoc,
        address ot,
        uint8 s,
        uint64 oid,
        uint256 amt
    ) public {
        address c = _who(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Snap memory b = _snap();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.topUpFromInterest, (t, id, amt)));
        if (ok) _assertNotInvalidated(b);
    }

    /// @dev Pairs (DOC, r0) and (DOC, r1); non-DOC tokens resolve to no handler and are skipped by the loop.
    function test_K1b_withdrawAllAccumulatedRbtc(uint8 w, address other, uint8 s0, uint256 o0, uint8 s1, uint256 o1)
        public
    {
        address c = _who(w, other);
        (address[] memory tokens, uint256[] memory routes) =
            _pair(address(doc), _route(s0, o0), address(doc), _route(s1, o1));
        Snap memory b = _snap();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (tokens, routes)));
        if (ok) _assertNotInvalidated(b);
    }

    /*//////////////////////////////////////////////////////////////
                    K1c: batches survive one call
    //////////////////////////////////////////////////////////////*/

    function _open(uint256 k) internal {
        vm.assume(k < 5);
        _activateAt(N);
        vm.roll(N + k);
    }

    function _batches() internal {
        uint64[] memory idleIds = new uint64[](2);
        idleIds[0] = 1;
        idleIds[1] = 3;
        uint64[] memory lendIds = new uint64[](2);
        lendIds[0] = 2;
        lendIds[1] = 4;
        vm.startPrank(SWAPPER);
        dca.batchBuyRbtc(IDcaManager.Batch(idleIds, address(doc), 0, 0, 0));
        dca.batchBuyRbtc(IDcaManager.Batch(lendIds, address(doc), 1, 0, 0));
        vm.stopPrank();
    }

    /// forge-config: default.fuzz.max-test-rejects = 1000000
    /// forge-config: deploy.fuzz.max-test-rejects = 1000000
    function test_K1c_createDcaSchedule(
        uint8 w,
        address other,
        uint8 rs,
        uint256 ro,
        uint256 dep,
        uint256 amt,
        uint256 k
    ) public {
        address c = _who(w, other);
        uint256 r = _route(rs, ro);
        _open(k);
        vm.prank(c);
        address(dca).call(abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), dep, amt, 1 days, r)));
        _batches();
    }

    /// forge-config: default.fuzz.max-test-rejects = 1000000
    /// forge-config: deploy.fuzz.max-test-rejects = 1000000
    function test_K1c_depositToken(uint8 w, address other, uint8 s, uint256 amt, uint256 k) public {
        address c = _who(w, other);
        uint64 id = _id(s, 0);
        _open(k);
        vm.prank(c);
        address(dca).call(abi.encodeCall(IDcaManager.depositToken, (address(doc), id, amt)));
        _batches();
    }

    /// forge-config: default.fuzz.max-test-rejects = 1000000
    /// forge-config: deploy.fuzz.max-test-rejects = 1000000
    function test_K1c_topUpFromInterest(uint8 w, address other, uint8 s, uint256 amt, uint256 k) public {
        address c = _who(w, other);
        uint64 id = _id(s, 0);
        _open(k);
        vm.prank(c);
        address(dca).call(abi.encodeCall(IDcaManager.topUpFromInterest, (address(doc), id, amt)));
        _batches();
    }

    function test_K1c_withdrawAllAccumulatedRbtc(uint8 w, address other, uint256 k) public {
        address c = _who(w, other);
        (address[] memory tokens, uint256[] memory routes) = _pair(address(doc), 0, address(doc), 1);
        _open(k);
        vm.prank(c);
        address(dca).call(abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (tokens, routes)));
        _batches();
    }

    /*//////////////////////////////////////////////////////////////
                           K2: isolation
    //////////////////////////////////////////////////////////////*/

    struct Bob {
        IDcaManager.DcaSchedule s3;
        IDcaManager.DcaSchedule s4;
        uint64[] ids;
        uint256 shares;
        uint256 idleRbtc;
        uint256 lendRbtc;
        uint256 doc;
        uint256 aShares;
        uint256 rbtc;
    }

    function _bob() internal view returns (Bob memory b) {
        b.s3 = dca.getDcaSchedule(address(doc), 3);
        b.s4 = dca.getDcaSchedule(address(doc), 4);
        b.ids = _ids(BOB);
        b.shares = lb.getUserShares(BOB);
        b.idleRbtc = idle.getAccumulatedRbtcBalance(BOB);
        b.lendRbtc = lb.getAccumulatedRbtcBalance(BOB);
        b.doc = doc.balanceOf(BOB);
        b.aShares = aToken.scaledBalanceOf(BOB);
        b.rbtc = BOB.balance;
    }

    function _eqSchedule(IDcaManager.DcaSchedule memory a, IDcaManager.DcaSchedule memory b) internal {
        assertEq(a.tokenBalance, b.tokenBalance, "bob tokenBalance");
        assertEq(a.cadenceAnchor, b.cadenceAnchor, "bob anchor");
        assertEq(a.paused, b.paused, "bob paused");
        assertEq(a.purchasePeriod, b.purchasePeriod, "bob period");
        assertEq(a.routeIndex, b.routeIndex, "bob route");
        assertEq(a.user, b.user, "bob owner");
        assertEq(a.purchaseAmount, b.purchaseAmount, "bob purchaseAmount");
    }

    function _idleBooked() internal view returns (uint256 sum) {
        uint256 n = dca.getSchedulesCreatedCount();
        for (uint64 id = 1; id <= n; ++id) {
            (bool ok, bytes memory ret) =
                address(dca).staticcall(abi.encodeCall(IDcaManager.getDcaSchedule, (address(doc), id)));
            if (!ok) continue;
            IDcaManager.DcaSchedule memory s = abi.decode(ret, (IDcaManager.DcaSchedule));
            if (s.routeIndex == 0) sum += s.tokenBalance;
        }
    }

    function _check(address caller, bool ok, Bob memory b) internal {
        if (!ok) return;
        Bob memory a = _bob();
        _eqSchedule(a.s3, b.s3);
        _eqSchedule(a.s4, b.s4);
        assertEq(a.ids.length, b.ids.length, "bob id count");
        for (uint256 j; j < b.ids.length; ++j) {
            assertEq(a.ids[j], b.ids[j], "bob id");
        }
        assertEq(a.shares, b.shares, "bob booked shares");
        assertEq(a.idleRbtc, b.idleRbtc, "bob idle rbtc");
        assertEq(a.lendRbtc, b.lendRbtc, "bob lending rbtc");
        assertEq(a.doc, b.doc, "bob wallet doc");
        assertEq(a.aShares, b.aShares, "bob wallet aToken");
        assertEq(a.rbtc, b.rbtc, "bob rbtc");

        assertGe(doc.balanceOf(address(idle)), _idleBooked(), "idle handler short");
        uint256 booked = lb.getUserShares(ALICE) + lb.getUserShares(BOB);
        if (caller != ALICE) booked += lb.getUserShares(caller);
        assertGe(aToken.scaledBalanceOf(address(lb)), booked, "lending books exceed receipt shares");
    }

    /// @dev A is any caller except BOB.
    function _a(uint8 w, address other) internal view returns (address c) {
        c = _who(w, other);
        vm.assume(w != 1);
    }

    function test_K2_createDcaSchedule(
        uint8 w,
        address other,
        uint8 rs,
        uint256 ro,
        uint256 dep,
        uint256 amt,
        uint256 per
    ) public {
        address c = _a(w, other);
        uint256 r = _route(rs, ro);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.createDcaSchedule, (address(doc), dep, amt, per, r)));
        _check(c, ok, b);
    }

    function test_K2_depositToken(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, uint256 amt)
        public
    {
        address c = _a(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.depositToken, (t, id, amt)));
        _check(c, ok, b);
    }

    function test_K2_setPurchaseAmount(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, uint256 v)
        public
    {
        address c = _a(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.setPurchaseAmount, (t, id, v)));
        _check(c, ok, b);
    }

    function test_K2_setPurchasePeriod(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, uint256 v)
        public
    {
        address c = _a(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.setPurchasePeriod, (t, id, v)));
        _check(c, ok, b);
    }

    function test_K2_setSchedulePaused(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, bool p)
        public
    {
        address c = _a(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.setSchedulePaused, (t, id, p)));
        _check(c, ok, b);
    }

    function test_K2_deleteDcaSchedule(uint8 w, address other, uint8 s, uint64 oid, uint8 xs, uint256 ox) public {
        address c = _a(w, other);
        uint64 id = _id(s, oid);
        uint256 index = _index(xs, ox);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.deleteDcaSchedule, (address(doc), id, index)));
        _check(c, ok, b);
    }

    function test_K2_withdrawToken(uint8 w, address other, bool isDoc, address ot, uint8 s, uint64 oid, uint256 amt)
        public
    {
        address c = _a(w, other);
        address t = _tok(isDoc, ot);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawToken, (t, id, amt)));
        _check(c, ok, b);
    }

    function test_K2_withdrawTokenAndInterest(uint8 w, address other, uint8 s, uint64 oid, uint256 amt) public {
        address c = _a(w, other);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (address(doc), id, amt)));
        _check(c, ok, b);
    }

    function test_K2_topUpFromInterest(uint8 w, address other, uint8 s, uint64 oid, uint256 amt) public {
        address c = _a(w, other);
        uint64 id = _id(s, oid);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.topUpFromInterest, (address(doc), id, amt)));
        _check(c, ok, b);
    }

    function test_K2_withdrawAllAccumulatedInterest(uint8 w, address other, uint8 s0, uint256 o0, uint8 s1, uint256 o1)
        public
    {
        address c = _a(w, other);
        (address[] memory tokens, uint256[] memory routes) =
            _pair(address(doc), _route(s0, o0), address(doc), _route(s1, o1));
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (tokens, routes)));
        _check(c, ok, b);
    }

    function test_K2_withdrawLendingShares(uint8 w, address other, uint8 rs, uint256 ro) public {
        address c = _a(w, other);
        uint256 r = _route(rs, ro);
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawLendingShares, (address(doc), r)));
        _check(c, ok, b);
    }

    function test_K2_withdrawAllAccumulatedRbtc(uint8 w, address other, uint8 s0, uint256 o0, uint8 s1, uint256 o1)
        public
    {
        address c = _a(w, other);
        (address[] memory tokens, uint256[] memory routes) =
            _pair(address(doc), _route(s0, o0), address(doc), _route(s1, o1));
        Bob memory b = _bob();
        vm.prank(c);
        (bool ok,) = address(dca).call(abi.encodeCall(IDcaManager.withdrawAllAccumulatedRbtc, (tokens, routes)));
        _check(c, ok, b);
    }
}
