// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import "../Base.sol";
import {DcaManagerHandler} from "./DcaManagerHandler.sol";

/// @notice ZEALYNX (test-only): additions to the Fizz suite for shapes it never generates.
///
///  X1  Same handler twice in one `batchBuyRbtcAcrossHandlers` call. DcaManager does not reject it
///      (`DcaManager.sol:372-379` loops `_batchBuyRbtc` per batch), the Fizz across builder always
///      makes one batch per route, and SP-31 skips a route with `batchesOn[k] != 1`.
///  X2  The same schedule in both batches of one call (cadence guard across batches).
///
///  SP-78 (per buyer): on every route a successful batch call touched, each account's rBTC
///  credit equals its net funded weight times the call's measured output per funded unit, within
///  per-row floor error. Expected values come from the measured handler rBTC delta q, the AUDIT_GUIDE
///  row simulation (x, also checked by SP-30) and the spec fee curve; never from the contract's
///  allocation code. It holds for any number of batches per handler on a venue whose output is
///  linear in its input (both mock venues are), so it also cross-checks SP-31 where SP-31 runs.
///  Tolerance per account: 3 wei per row it owns plus 3, and 2 wei per batch for the collector.
abstract contract ZealynxHandler is DcaManagerHandler {
    // Reachability witnesses (one counter per source line; read from engine line coverage).
    uint256 internal wx_calls;
    uint256 internal wx_built;
    uint256 internal wx_reverted;
    uint256 internal wx_ok;
    uint256 internal wx_dupRowBuilt;
    uint256 internal wx_dupRowOk;
    uint256 internal wx_routeChecked;
    uint256 internal wx_sameHandlerChecked;
    uint256 internal wx_sameHandlerRepeated;
    uint256 internal wx_sameHandlerSplitBuyer;
    uint256 internal wx_sameHandlerLending;
    uint256 internal wx_sameHandlerDex;
    uint256 internal wx_sameHandlerClamped;
    uint256 internal wx_sameHandlerVarFee;
    uint256 internal wx_skipForeign;

    /// @param routeSeed route that receives two batches
    /// @param rowMask eligible-row selector (all rows when it selects none)
    /// @param splitSeed bit i sends row i (i >= 1) to the second batch
    /// @param otherRouteSeed when `withOther`, a third batch on this route (if different and eligible)
    /// @param dupRow when true, the first row of batch A is also appended to batch B (X2)
    function zealynx_acrossSameHandlerTwice(
        uint256 routeSeed,
        uint256 rowMask,
        uint256 splitSeed,
        uint256 otherRouteSeed,
        bool withOther,
        bool dupRow
    ) public {
        wx_calls++;
        IDcaManager.Batch[] memory batches = _sameHandlerBatches(routeSeed, rowMask, splitSeed, dupRow);
        if (batches.length == 0) return;
        if (withOther) batches = _withOtherRoute(batches, otherRouteSeed, rowMask >> 16);
        _runSameHandler(batches, dupRow);
    }

    function _sameHandlerBatches(uint256 routeSeed, uint256 rowMask, uint256 splitSeed, bool dupRow)
        internal
        view
        returns (IDcaManager.Batch[] memory batches)
    {
        Route memory r = _route(routeSeed);
        (uint64[] memory ids,) = _eligibleRows(r, rowMask);
        if (ids.length < 2) return batches;
        if (ids.length > MAX_ACROSS_ROWS / 2) ids = _truncate(ids, MAX_ACROSS_ROWS / 2);
        (uint64[] memory a, uint64[] memory b) = _splitRows(ids, splitSeed, dupRow);
        batches = new IDcaManager.Batch[](2);
        batches[0] = _plainBatch(r, a);
        batches[1] = _plainBatch(r, b);
    }

    /// @dev Row i goes to B when bit i of splitSeed is set; row 0 always stays in A and the last row
    ///      goes to B if nothing else did, so both batches are non-empty.
    function _splitRows(uint64[] memory ids, uint256 splitSeed, bool dupRow)
        internal
        pure
        returns (uint64[] memory a, uint64[] memory b)
    {
        uint256 len = ids.length;
        uint256 mask = splitSeed & ((1 << len) - 1) & ~uint256(1);
        if (mask == 0) mask = 1 << (len - 1);
        uint256 nB;
        for (uint256 i; i < len; i++) {
            if ((mask >> i) & 1 == 1) nB++;
        }
        a = new uint64[](len - nB);
        b = new uint64[](nB + (dupRow ? 1 : 0));
        uint256 ia;
        uint256 ib;
        for (uint256 i; i < len; i++) {
            if ((mask >> i) & 1 == 1) b[ib++] = ids[i];
            else a[ia++] = ids[i];
        }
        if (dupRow) b[ib] = a[0];
    }

    function _withOtherRoute(IDcaManager.Batch[] memory two, uint256 otherRouteSeed, uint256 rowMask)
        internal
        view
        returns (IDcaManager.Batch[] memory)
    {
        Route memory o = _route(otherRouteSeed);
        if (o.token == two[0].token && o.routeIndex == two[0].routeIndex) return two;
        (uint64[] memory oIds,) = _eligibleRows(o, rowMask);
        uint256 room = MAX_ACROSS_ROWS - two[0].scheduleIds.length - two[1].scheduleIds.length;
        if (oIds.length > room) oIds = _truncate(oIds, room);
        if (oIds.length == 0) return two;
        IDcaManager.Batch[] memory three = new IDcaManager.Batch[](3);
        three[0] = two[0];
        three[1] = two[1];
        three[2] = _plainBatch(o, oIds);
        return three;
    }

    function _runSameHandler(IDcaManager.Batch[] memory batches, bool dupRow) internal {
        if (batches[0].scheduleIds.length > MAX_CTX_ROWS || batches[1].scheduleIds.length > MAX_CTX_ROWS) return;
        wx_built++;
        if (dupRow) {
            wx_dupRowBuilt++;
        }
        (bool ok,) = _batchOp(OP_ACROSS, swapper, batches);
        if (!ok) {
            wx_reverted++;
            return;
        }
        wx_ok++;
        if (dupRow) {
            // The suite's SP-27 (debit == one purchase amount) and GL-17 (one buy per day) ran inside
            // the call; this records that a duplicated row was accepted.
            wx_dupRowOk++;
        }
        (BRow[] memory rows, BatchSim memory s) = _analyseBatch(_schedPairs(), batches);
        property_zealynx_perBuyerCreditBound(rows, s);
    }

    function _plainBatch(Route memory r, uint64[] memory ids) internal pure returns (IDcaManager.Batch memory) {
        return IDcaManager.Batch({
            scheduleIds: ids, token: r.token, routeIndex: r.routeIndex, minRbtcOut: 0, quotedStablecoinIn: 0
        });
    }

    /// @notice SP-78: credit_a ≈ q · N_a / g on every touched route, any batch count (see contract notice).
    function property_zealynx_perBuyerCreditBound(BRow[] memory rows, BatchSim memory s) internal {
        if (s.foreign) {
            wx_skipForeign++;
            return;
        }
        for (uint256 k; k < 5; k++) {
            if (s.batchesOn[k] == 0 || s.gFund[k] == 0 || s.qFell[k]) continue;
            _checkRouteCredits(rows, s, k);
        }
    }

    function _checkRouteCredits(BRow[] memory rows, BatchSim memory s, uint256 k) internal {
        wx_routeChecked++;
        IPurchaseFees.FeeSettings memory fs = stateBefore.feeSettings[k];
        (uint256[4] memory net, uint256 feeTotal, bool varFee) = _netWeights(rows, k, fs);
        uint256 ci = _accountIndex(stateBefore.feeCollector[k]);
        if (ci < 4) net[ci] += feeTotal;
        for (uint256 a; a < 4; a++) {
            _assertCredit(s, k, a, net[a], a == ci);
        }
        if (s.batchesOn[k] >= 2) _witSameHandler(rows, s, k, varFee && fs.minFeeRate < fs.maxFeeRate);
    }

    function _netWeights(BRow[] memory rows, uint256 k, IPurchaseFees.FeeSettings memory fs)
        internal
        pure
        returns (uint256[4] memory net, uint256 feeTotal, bool varFee)
    {
        uint256 rate0 = type(uint256).max;
        for (uint256 i; i < rows.length; i++) {
            if (rows[i].k != k || rows[i].ai >= 4) continue;
            uint256 x = rows[i].x;
            uint256 f = specFee(x, fs);
            if (f > x) f = x;
            feeTotal += f;
            net[rows[i].ai] += x - f;
            if (x == 0) continue;
            uint256 rt = f * 1e18 / x;
            if (rate0 == type(uint256).max) rate0 = rt;
            else if (rt != rate0) varFee = true;
        }
    }

    function _assertCredit(BatchSim memory s, uint256 k, uint256 a, uint256 netA, bool isCollector) internal {
        uint256 b0 = stateBefore.claim[a][k];
        uint256 c1 = stateAfter.claim[a][k];
        if (c1 < b0) {
            t(false, "SP-78: a claim fell in a batch");
            return;
        }
        uint256 expected = s.q[k] * netA / s.gFund[k];
        uint256 tol = 3 * s.rowsOf[a][k] + 3 + (isCollector ? 2 * s.batchesOn[k] : 0);
        lte(c1 - b0, expected + tol, "SP-78: buyer credited more than its share of the measured output");
        gte(c1 - b0 + tol, expected, "SP-78: buyer credited less than its share of the measured output");
    }

    function _witSameHandler(BRow[] memory rows, BatchSim memory s, uint256 k, bool varFee) internal {
        wx_sameHandlerChecked++;
        bool rep;
        bool split;
        for (uint256 a; a < 4; a++) {
            if (s.rowsOf[a][k] >= 2) rep = true;
            if (_buyerInBothBatches(rows, k, a)) split = true;
        }
        if (rep) {
            wx_sameHandlerRepeated++;
        }
        if (split) {
            wx_sameHandlerSplitBuyer++;
        }
        if (routes[k].lending) {
            wx_sameHandlerLending++;
        }
        if (routes[k].dex) {
            wx_sameHandlerDex++;
        }
        if (s.clamped[k]) {
            wx_sameHandlerClamped++;
        }
        if (varFee) {
            wx_sameHandlerVarFee++;
        }
    }

    function _buyerInBothBatches(BRow[] memory rows, uint256 k, uint256 a) internal pure returns (bool) {
        uint256 firstB = type(uint256).max;
        for (uint256 i; i < rows.length; i++) {
            if (rows[i].k != k || rows[i].ai != a) continue;
            if (firstB == type(uint256).max) firstB = rows[i].b;
            else if (rows[i].b != firstB) return true;
        }
        return false;
    }
}
