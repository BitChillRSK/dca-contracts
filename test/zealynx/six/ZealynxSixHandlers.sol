// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {vm} from "test/fizz/utils/Hevm.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {toBatch} from "test/utils/BatchBuyOne.sol";
import {ZealynxSixBase} from "./ZealynxSixBase.sol";

/// @notice ZEALYNX (test-only): actions and post-conditions of the 6-decimal harness (see ZealynxSixBase).
abstract contract ZealynxSixHandlers is ZealynxSixBase {
    struct Ctx {
        uint256[2] nb; // batches per route
        uint256[2] g; // Σ purchase amounts per route
        uint256[2] rows;
        uint256[4][2] net; // [route][account] net weight (amount − spec fee); collector gets Σ fees
        uint256[4][2] rowsOf;
        uint256[4][2] claim0;
        uint256[2] wr0; // handler WRBTC before
        uint256[3] sh0; // LayerBank shares before
        uint256[3] need; // Σ ceil(amount·RAY/index) per actor on LayerBank
        uint256 router0;
        uint256 idleCash0;
        uint256 idx;
        uint256 oraclePrice;
        uint256 dexPrice;
        bool clamped;
        bool varFee;
        bool repeated;
        bool belowFloor; // some batch's predicted venue output is under its floor
        bool clearOfFloor; // every batch's predicted output beats its floor by 0.1%
        uint256 rate0; // first row's fee rate (variable-fee witness)
        uint256[] gBatch; // nominal Σ amounts per batch
        uint256[2] minOutSum; // Σ keeper minRbtcOut per route (before the contract's retrieval scaling)
        uint256 quoteBps; // keeper quote as bps of the venue output for the nominal input; 0 = none
        bool quoteClear; // no quote, or a quote with >= 0.1% slack
        uint256 nRows;
        uint256[] rowT; // tracked index per row
        uint256[] rowBal; // schedule balance before
    }

    // ―――――――――――――――――――――――――――― user actions ――――――――――――――――――――――――――――

    function six_create(uint256 actorSeed, uint256 routeSeed, uint256 deposit, uint256 purchase, uint256 periodDays)
        public
    {
        if (tracked.length >= MAX_TRACKED) return;
        address owner = actors[actorSeed % 3];
        uint256 route = routeSeed % 2;
        deposit = _clamp(deposit, MIN_PURCHASE, MAX_DEPOSIT);
        purchase = _clamp(purchase, MIN_PURCHASE, deposit);
        uint256 period = _clamp(periodDays, 1, 7) * 1 days;
        uint256 bal0 = usdt0.balanceOf(owner);
        uint256 sh0 = lb.getUserShares(owner);
        uint256 rs0 = aToken.scaledBalanceOf(address(lb));
        vm.prank(owner);
        try dcaManager.createDcaSchedule(address(usdt0), deposit, purchase, period, route) {}
        catch {
            return;
        }
        uint64 id = uint64(dcaManager.getSchedulesCreatedCount());
        tracked.push(Tracked({id: id, owner: owner, route: route}));
        _check(bal0 - usdt0.balanceOf(owner) == deposit, "SIX-U1: create pulled != deposit", bal0, deposit);
        _check(_sched(tracked.length - 1).tokenBalance == deposit, "SIX-U1: schedule balance != deposit", deposit, 0);
        if (route == 1) {
            lbOps[owner]++;
            uint256 dsh = lb.getUserShares(owner) - sh0;
            _check(
                dsh > 0 && dsh == aToken.scaledBalanceOf(address(lb)) - rs0,
                "SIX-U1: credited shares != receipt gain",
                dsh,
                0
            );
        }
        _globals();
    }

    function six_deposit(uint256 schedSeed, uint256 amount) public {
        if (tracked.length == 0) return;
        uint256 i = schedSeed % tracked.length;
        Tracked memory t = tracked[i];
        amount = _clamp(amount, 1e6, MAX_DEPOSIT);
        uint256 bal0 = usdt0.balanceOf(t.owner);
        uint256 tb0 = _sched(i).tokenBalance;
        vm.prank(t.owner);
        try dcaManager.depositToken(address(usdt0), t.id, amount) {}
        catch {
            return;
        }
        if (t.route == 1) lbOps[t.owner]++;
        _check(bal0 - usdt0.balanceOf(t.owner) == amount, "SIX-U2: deposit pulled != amount", bal0, amount);
        _check(_sched(i).tokenBalance == tb0 + amount, "SIX-U2: schedule balance did not rise by amount", tb0, amount);
        _globals();
    }

    function six_withdraw(uint256 schedSeed, uint256 amount) public {
        if (tracked.length == 0) return;
        uint256 i = schedSeed % tracked.length;
        Tracked memory t = tracked[i];
        uint256 tb0 = _sched(i).tokenBalance;
        if (tb0 == 0) return;
        amount = _clamp(amount, 1, tb0);
        uint256 bal0 = usdt0.balanceOf(t.owner);
        vm.prank(t.owner);
        try dcaManager.withdrawToken(address(usdt0), t.id, amount) {}
        catch {
            return;
        }
        if (t.route == 1) lbOps[t.owner]++;
        _checkPaid(
            usdt0.balanceOf(t.owner) - bal0, amount, t, "SIX-U3: withdrawal paid outside amount +/- share rounding"
        );
        _check(_sched(i).tokenBalance == tb0 - amount, "SIX-U3: schedule balance did not fall by amount", tb0, amount);
        _globals();
    }

    function six_delete(uint256 schedSeed) public {
        if (tracked.length == 0) return;
        uint256 i = schedSeed % tracked.length;
        Tracked memory t = tracked[i];
        uint256 tb0 = _sched(i).tokenBalance;
        uint256 bal0 = usdt0.balanceOf(t.owner);
        uint256 pos = _scheduleIndex(t.owner, t.id);
        vm.prank(t.owner);
        try dcaManager.deleteDcaSchedule(address(usdt0), t.id, pos) {}
        catch {
            return;
        }
        if (t.route == 1) lbOps[t.owner]++;
        tracked[i] = tracked[tracked.length - 1];
        tracked.pop();
        _checkPaid(usdt0.balanceOf(t.owner) - bal0, tb0, t, "SIX-U4: delete refund outside balance +/- share rounding");
        _globals();
    }

    function six_withdrawInterest(uint256 actorSeed) public {
        address who = actors[actorSeed % 3];
        uint256 accrued = dcaManager.getAccruedInterest(who, address(usdt0), 1);
        uint256 bal0 = usdt0.balanceOf(who);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdt0);
        uint256[] memory routes = new uint256[](1);
        routes[0] = 1;
        vm.prank(who);
        try dcaManager.withdrawAllAccumulatedInterest(tokens, routes) {}
        catch {
            return;
        }
        lbOps[who]++;
        uint256 paid = usdt0.balanceOf(who) - bal0;
        if (paid > 0) {
            w6_interestPaid++;
        }
        _check(paid <= accrued + _index() / RAY + 1, "SIX-U5: interest paid above the accrued quote", paid, accrued);
        _globals();
    }

    function six_claim(uint256 actorSeed) public {
        uint256 a = actorSeed % 3;
        address who = actors[a];
        uint256 owed = _claimable(a, 0) + _claimable(a, 1);
        uint256 nat0 = who.balance;
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdt0);
        tokens[1] = address(usdt0);
        uint256[] memory routes = new uint256[](2);
        routes[1] = 1;
        vm.prank(who);
        try dcaManager.withdrawAllAccumulatedRbtc(tokens, routes) {}
        catch {
            return;
        }
        if (owed > 0) {
            w6_claimPaid++;
        }
        _check(who.balance - nat0 == owed, "SIX-U6: rBTC claim paid != claimable", who.balance - nat0, owed);
        _check(_claimable(a, 0) + _claimable(a, 1) == 0, "SIX-U6: claimable left after claim", 0, 0);
        _globals();
    }

    /// @dev Idle pays exactly; LayerBank pays the measured exact-burn output: at least the request
    ///      (ceil shares) and at most one share's value plus one unit above it, unless the owner's
    ///      shares no longer cover the request (then at most the request).
    function _checkPaid(uint256 paid, uint256 amount, Tracked memory t, string memory reason) internal {
        if (t.route == 0) {
            _check(paid == amount, reason, paid, amount);
            return;
        }
        uint256 unit = _index() / RAY + 1;
        _check(paid <= amount + unit, reason, paid, amount);
        _check(paid + (2 * lbOps[t.owner] + 2) * unit >= amount, reason, paid, amount);
    }

    function six_topUpFromInterest(uint256 schedSeed, uint256 amount) public {
        if (tracked.length == 0) return;
        uint256 i = schedSeed % tracked.length;
        Tracked memory t = tracked[i];
        if (t.route != 1) return;
        uint256 accrued = dcaManager.getAccruedInterest(t.owner, address(usdt0), 1);
        if (accrued == 0) return;
        amount = _clamp(amount, 1, accrued);
        uint256 tb0 = _sched(i).tokenBalance;
        uint256 sh0 = lb.getUserShares(t.owner);
        vm.prank(t.owner);
        try dcaManager.topUpFromInterest(address(usdt0), t.id, amount) {}
        catch {
            return;
        }
        w6_topUp++;
        _check(_sched(i).tokenBalance == tb0 + amount, "SIX-U8: top-up did not add amount to the schedule", tb0, amount);
        _check(lb.getUserShares(t.owner) == sh0, "SIX-U8: top-up moved shares", sh0, lb.getUserShares(t.owner));
        _globals();
    }

    /// @dev withdrawLendingShares: every LayerBank schedule of the caller drops to zero and the caller
    ///      receives its receipt shares, less at most the documented one-share remainder.
    function six_exitShares(uint256 actorSeed) public {
        address who = actors[actorSeed % 3];
        uint256 sh0 = lb.getUserShares(who);
        uint256 r0 = aToken.scaledBalanceOf(who);
        vm.prank(who);
        try dcaManager.withdrawLendingShares(address(usdt0), 1) {}
        catch {
            return;
        }
        shareExits++;
        uint256 got = aToken.scaledBalanceOf(who) - r0;
        _check(got <= sh0 && got + 1 >= sh0, "SIX-U7: share exit moved != booked shares (-1)", got, sh0);
        _check(lb.getUserShares(who) == 0, "SIX-U7: shares left after exit", lb.getUserShares(who), 0);
        for (uint256 i; i < tracked.length; i++) {
            if (tracked[i].owner == who && tracked[i].route == 1) {
                _check(
                    _sched(i).tokenBalance == 0,
                    "SIX-U7: LayerBank schedule balance left after exit",
                    _sched(i).tokenBalance,
                    0
                );
            }
        }
        _globals();
    }

    // ―――――――――――――――――――――――――――― environment ―――――――――――――――――――――――――――――

    function six_bumpIndex(uint256 bps) public {
        uint256 idx = _index();
        aToken.setNormalizedIncome(idx + idx * _clamp(bps, 0, 300) / 10_000, true);
        _globals();
    }

    function six_setDexPrice(uint256 price) public {
        router.setPrice(_clamp(price, 48_000, 53_000));
    }

    function six_setOraclePrice(uint256 price) public {
        oracle.setPrice(_clamp(price, 48_000, 52_000) * 1e18);
    }

    function six_skipDays(uint256 d) public {
        d = _clamp(d, 0, 8);
        vm.warp(block.timestamp + d * 1 days + 1);
        vm.roll(block.number + d * 2880 + 1);
    }

    // ――――――――――――――――――――――――――――――― batches ――――――――――――――――――――――――――――――

    /// @param mode 0: one batch; 1: the same route split into two batches; 2: one batch on each route
    /// @param quoteSeed % 3 == 0: no keeper quote; otherwise minRbtcOut = venue(nominal) x (9,900..10,100) bps
    function six_batch(uint256 routeSeed, uint256 rowMask, uint8 mode, uint256 splitSeed, uint256 quoteSeed) public {
        w6_batchCalls++;
        IDcaManager.Batch[] memory batches = _buildBatches(routeSeed % 2, rowMask, mode % 3, splitSeed);
        if (batches.length == 0) return;
        Ctx memory c = _context(batches);
        _applyQuote(batches, c, quoteSeed);
        bool ok;
        bytes memory err;
        vm.prank(swapper);
        if (batches.length == 1) {
            try dcaManager.batchBuyRbtc(batches[0]) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        } else {
            try dcaManager.batchBuyRbtcAcrossHandlers(batches) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        }
        if (!ok) {
            w6_batchReverted++;
            if (c.belowFloor) {
                w6_floorRevert++;
            }
            if (c.quoteBps > 10_000) {
                w6_quoteRevert++;
            }
            _check(
                c.clamped || !c.clearOfFloor || !c.quoteClear,
                "SIX-LIVE: due, funded batch reverted although the venue beats the floor and the quote",
                uint256(uint32(bytes4(err))),
                0
            );
            return;
        }
        if (c.quoteBps != 0) {
            w6_quoted++;
        }
        w6_batchOk++;
        for (uint256 a; a < 3; a++) {
            lbOps[actors[a]] += c.rowsOf[1][a];
        }
        _witnessOk(batches, c, mode % 3);
        _checkBatch(c);
        _globals();
    }

    function _buildBatches(uint256 route, uint256 rowMask, uint256 mode, uint256 splitSeed)
        internal
        view
        returns (IDcaManager.Batch[] memory batches)
    {
        if (mode == 2) {
            uint64[] memory r0 = _rows(0, rowMask);
            uint64[] memory r1 = _rows(1, rowMask >> 16);
            if (r0.length == 0 || r1.length == 0) return batches;
            batches = new IDcaManager.Batch[](2);
            batches[0] = toBatch(r0, address(usdt0), 0);
            batches[1] = toBatch(r1, address(usdt0), 1);
            return batches;
        }
        uint64[] memory ids = _rows(route, rowMask);
        if (ids.length == 0) return batches;
        if (mode == 0 || ids.length < 2) {
            batches = new IDcaManager.Batch[](1);
            batches[0] = toBatch(ids, address(usdt0), route);
            return batches;
        }
        uint256 mask = splitSeed & ((1 << ids.length) - 1) & ~uint256(1);
        if (mask == 0) mask = 1 << (ids.length - 1);
        uint256 nB;
        for (uint256 i; i < ids.length; i++) {
            if ((mask >> i) & 1 == 1) nB++;
        }
        uint64[] memory a = new uint64[](ids.length - nB);
        uint64[] memory b = new uint64[](nB);
        uint256 ia;
        uint256 ib;
        for (uint256 i; i < ids.length; i++) {
            if ((mask >> i) & 1 == 1) b[ib++] = ids[i];
            else a[ia++] = ids[i];
        }
        batches = new IDcaManager.Batch[](2);
        batches[0] = toBatch(a, address(usdt0), route);
        batches[1] = toBatch(b, address(usdt0), route);
    }

    /// @dev Due tracked rows on `route` whose position bit is set in `mask` (all if none), at most MAX_ROWS.
    function _rows(uint256 route, uint256 mask) internal view returns (uint64[] memory ids) {
        uint64[] memory all = new uint64[](MAX_ROWS);
        uint64[] memory picked = new uint64[](MAX_ROWS);
        uint256 n;
        uint256 p;
        for (uint256 i; i < tracked.length && n < MAX_ROWS; i++) {
            if (tracked[i].route != route || !_due(_sched(i))) continue;
            all[n] = tracked[i].id;
            if ((mask >> n) & 1 == 1) picked[p++] = tracked[i].id;
            n++;
        }
        if (p == 0) (picked, p) = (all, n);
        ids = new uint64[](p);
        for (uint256 i; i < p; i++) {
            ids[i] = picked[i];
        }
    }

    function _trackedIndex(uint64 id) internal view returns (uint256) {
        for (uint256 i; i < tracked.length; i++) {
            if (tracked[i].id == id) return i;
        }
        return type(uint256).max;
    }

    function _context(IDcaManager.Batch[] memory batches) internal view returns (Ctx memory c) {
        c.idx = _index();
        (c.oraclePrice,,) = oracle.getPriceInfo();
        c.dexPrice = router.s_price();
        c.router0 = usdt0.balanceOf(address(router));
        c.idleCash0 = usdt0.balanceOf(address(idle));
        for (uint256 r; r < 2; r++) {
            c.wr0[r] = wrbtc.balanceOf(_handler(r));
            for (uint256 a; a < 4; a++) {
                c.claim0[r][a] = _claimable(a, r);
            }
        }
        uint256[3] memory rem;
        for (uint256 a; a < 3; a++) {
            c.sh0[a] = lb.getUserShares(actors[a]);
            rem[a] = c.sh0[a];
        }
        uint256 total;
        for (uint256 b; b < batches.length; b++) {
            total += batches[b].scheduleIds.length;
        }
        c.rowT = new uint256[](total);
        c.rowBal = new uint256[](total);
        c.clearOfFloor = true;
        c.quoteClear = true;
        c.gBatch = new uint256[](batches.length);
        c.rate0 = type(uint256).max;
        for (uint256 b; b < batches.length; b++) {
            uint256 r = batches[b].routeIndex;
            c.nb[r]++;
            uint256 gB;
            for (uint256 j; j < batches[b].scheduleIds.length; j++) {
                gB += _addRow(c, rem, r, batches[b].scheduleIds[j]);
            }
            c.gBatch[b] = gB;
            // Venue vs floor for this batch at its predicted input (LayerBank adds < 1 share per row).
            uint256 out = gB * 1e12 * 997 / (1000 * c.dexPrice);
            uint256 floor_ = gB * 1e12 * PCT / c.oraclePrice;
            if (out < floor_) c.belowFloor = true;
            if (out * 1000 < floor_ * 1001) c.clearOfFloor = false;
        }
    }

    function _applyQuote(IDcaManager.Batch[] memory batches, Ctx memory c, uint256 quoteSeed) internal pure {
        if (quoteSeed % 3 == 0) return;
        c.quoteBps = 9_900 + (quoteSeed / 3) % 201;
        if (c.quoteBps > 9_990) c.quoteClear = false;
        for (uint256 b; b < batches.length; b++) {
            uint256 gB = c.gBatch[b];
            uint256 minOut = gB * 1e12 * 997 / (1000 * c.dexPrice) * c.quoteBps / 10_000;
            if (minOut == 0) minOut = 1;
            batches[b].minRbtcOut = minOut;
            batches[b].quotedStablecoinIn = gB;
            c.minOutSum[batches[b].routeIndex] += minOut;
        }
    }

    function _addRow(Ctx memory c, uint256[3] memory rem, uint256 r, uint64 id) internal view returns (uint256 x) {
        uint256 ti = _trackedIndex(id);
        IDcaManager.DcaSchedule memory s = _sched(ti);
        uint256 a = _actorIdx(s.user);
        x = s.purchaseAmount;
        c.rowT[c.nRows] = ti;
        c.rowBal[c.nRows++] = s.tokenBalance;
        c.rows[r]++;
        c.rowsOf[r][a]++;
        if (c.rowsOf[r][a] >= 2) c.repeated = true;
        c.g[r] += x;
        uint256 f = _specFee(x);
        c.net[r][a] += x - f;
        c.net[r][3] += f;
        uint256 rt = f * 1e18 / x;
        if (c.rate0 == type(uint256).max) c.rate0 = rt;
        else if (rt != c.rate0) c.varFee = true;
        if (r == 1) {
            uint256 need = _ceilDiv(x * RAY, c.idx);
            if (need > rem[a]) {
                c.clamped = true;
                rem[a] = 0;
            } else {
                rem[a] -= need;
            }
            c.need[a] += need;
        }
    }

    function _checkBatch(Ctx memory c) internal {
        // SIX-CASH: idle spends exactly its nominal sum; LayerBank's retrieval is the rest of the router intake.
        uint256 idleSpent = c.idleCash0 - usdt0.balanceOf(address(idle));
        _check(idleSpent == c.g[0], "SIX-CASH: idle spend != nominal sum", idleSpent, c.g[0]);
        uint256 intake = usdt0.balanceOf(address(router)) - c.router0;
        uint256[2] memory cash = [c.g[0], intake - c.g[0]];
        if (!c.clamped) {
            _check(cash[1] >= c.g[1], "SIX-CASH: LayerBank retrieval below the nominal sum", cash[1], c.g[1]);
            _check(
                cash[1] <= c.g[1] + c.rows[1] * (c.idx / RAY + 1),
                "SIX-CASH: LayerBank retrieval above sum + 1 share per row",
                cash[1],
                c.g[1]
            );
        }
        for (uint256 r; r < 2; r++) {
            if (c.nb[r] == 0) continue;
            uint256 q = wrbtc.balanceOf(_handler(r)) - c.wr0[r];
            uint256 venue = cash[r] * 1e12 * 997 / (1000 * c.dexPrice);
            _check(
                q <= venue && q + c.nb[r] >= venue, "SIX-VENUE: output != router price for the measured input", q, venue
            );
            uint256 floor_ = cash[r] * 1e12 * PCT / c.oraclePrice;
            _check(q + c.nb[r] >= floor_, "SIX-FLOOR: output below input x 1e12 x 97% / oracle", q, floor_);
            if (venue * 100 < floor_ * 101) {
                w6_floorNearBinding++;
            }
            // Each batch must deliver its scaled minimum, which is at least the keeper's own figure
            // whenever retrieval >= nominal (unclamped); a quote above the venue must have reverted.
            if (!c.clamped) {
                _check(q >= c.minOutSum[r], "SIX-MINOUT: output below the keeper's minRbtcOut", q, c.minOutSum[r]);
            }
            if (!c.clamped) _checkCredits(c, r, q, cash[r] - c.g[r]);
        }
        if (c.clamped) {
            w6_clampPredicted++;
            return;
        }
        for (uint256 i; i < c.rowT.length; i++) {
            IDcaManager.DcaSchedule memory s = _sched(c.rowT[i]);
            _check(
                c.rowBal[i] - s.tokenBalance == s.purchaseAmount,
                "SIX-DEBIT: row debit != purchase amount",
                c.rowBal[i],
                s.tokenBalance
            );
        }
        for (uint256 a; a < 3; a++) {
            uint256 sh = lb.getUserShares(actors[a]);
            _check(
                c.sh0[a] - sh == c.need[a],
                "SIX-SHARES: share drop != sum of ceil(amount*RAY/index)",
                c.sh0[a] - sh,
                c.need[a]
            );
        }
    }

    /// @dev Pooled per-route expectation. When one route runs in two batches, each batch spreads its
    ///      own LayerBank ceil-share surplus `e_b` over its own buyers, so an account's credit can
    ///      differ from the pooled share by at most the venue value of the route's whole surplus
    ///      `e = Σ e_b` (one USDT0 unit is ~2e7 wei of rBTC here). Idle routes have e = 0.
    function _checkCredits(Ctx memory c, uint256 r, uint256 q, uint256 surplus) internal {
        w6_creditChecked++;
        uint256 surplusValue = c.nb[r] > 1 ? surplus * 1e12 * 997 / (1000 * c.dexPrice) + 1 : 0;
        for (uint256 a; a < 4; a++) {
            uint256 credit = _claimable(a, r) - c.claim0[r][a];
            uint256 expected = q * c.net[r][a] / c.g[r];
            uint256 tol = 3 * c.rowsOf[r][a] + 3 + (a == 3 ? 2 * c.nb[r] : 0) + surplusValue;
            _check(credit <= expected + tol, "SIX-CREDIT: account credited more than its share", credit, expected);
            _check(credit + tol >= expected, "SIX-CREDIT: account credited less than its share", credit, expected);
        }
    }

    function _witnessOk(IDcaManager.Batch[] memory batches, Ctx memory c, uint256 mode) internal {
        if (batches.length == 1) {
            w6_okSingle++;
        }
        if (mode == 1 && batches.length == 2) {
            w6_okSameHandlerTwice++;
        }
        if (mode == 2) {
            w6_okBothRoutes++;
        }
        if (c.nb[1] > 0) {
            w6_okLending++;
        }
        if (c.repeated) {
            w6_okRepeatedBuyer++;
        }
        if (c.varFee) {
            w6_okVarFee++;
        }
    }
}
