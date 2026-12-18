// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {OperationsAdmin} from "src/OperationsAdmin.sol";
import {DcaManager} from "src/DcaManager.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {ILendingHandler} from "src/interfaces/ILendingHandler.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {LayerBankDocHandlerMoc} from "src/layerbank/LayerBankDocHandlerMoc.sol";
import {MockStablecoin} from "test/mocks/MockStablecoin.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "test/mocks/MockLayerBank.sol";
import {MockMocProxy} from "test/mocks/MockMocProxy.sol";

/**
 * @title ZealynxBatchBooksActor
 * @notice Zealynx stateful harness. Drives the real DcaManager + production
 *         LayerBankDocHandlerMoc (LendingHandler + PurchaseRbtc + PurchaseMoc) through user mutations,
 *         interest, share exits, index growth and MULTI-ROW batches with repeated buyers.
 * @dev Oracle independence: every expected value is derived from observed transfers (user stablecoin,
 *      aToken, native balances), the venue's index (mock override) and DcaManager schedule amounts.
 *      The per-user ledger `exact` is a rational share ledger (shares * S); it never reads the
 *      handler's share math. A violated action check reverts with "VIOLATION: ..." so the campaign
 *      (fail_on_revert) stops on it; expected protocol reverts are predicted and asserted, not caught.
 */
contract ZealynxBatchBooksActor is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant S = 1e18;
    uint256 internal constant RAYS = RAY * S;
    uint256 internal constant ROUTE = 1;
    uint256 internal constant MIN_PURCHASE = 25 ether;
    uint256 public constant FEE_BPS = 100;
    uint256 internal constant MAX_SCHEDULES_PER_USER = 4;
    uint256 internal constant MAX_ROWS = 8;
    uint256 internal constant INDEX_CAP = 20 * RAY;

    DcaManager public immutable dca;
    LayerBankDocHandlerMoc public immutable handler;
    MockStablecoin public immutable doc;
    MockLayerBankAToken public immutable aToken;
    address public immutable swapper;
    address public immutable feeCollector;
    /// @notice When true the venue index may fall (realized loss). Live LayerBank never lowers it.
    bool public immutable lossMode;
    address[] internal s_users;

    // Independent per-user ghost state.
    mapping(address => uint256) public exact; // rational share ledger, shares * S
    mapping(address => uint256) public ops; // share-moving operations since the last exit
    mapping(address => uint256) public lifetimeOps; // never reset: cumulative rounding budget
    mapping(address => uint256) public cashIn;
    mapping(address => uint256) public cashOut;
    mapping(address => uint256) public spent; // stablecoin value the user's own shares funded in batches
    mapping(address => uint256) public exitValue;
    uint256 public forfeited; // booked shares forfeited on exits (measured)
    uint256 public index;

    // Reachability witnesses.
    string[] internal s_keys;
    mapping(bytes32 => uint256) internal s_count;

    struct Row {
        address user;
        uint64 id;
        uint256 amount;
    }

    struct Buyer {
        address u;
        uint256 rows;
        uint256 r; // sum of row amounts (from DcaManager)
        uint256 booked0;
        uint256 exact0;
        uint256 claim0;
        uint256 avail; // model: value of the user's own exact shares
        uint256 w; // model: funded value
        uint256 tol; // token-wei tolerance
    }

    constructor(
        DcaManager dca_,
        LayerBankDocHandlerMoc handler_,
        MockStablecoin doc_,
        MockLayerBankAToken aToken_,
        address swapper_,
        address feeCollector_,
        address[] memory users_,
        bool lossMode_
    ) {
        dca = dca_;
        handler = handler_;
        doc = doc_;
        aToken = aToken_;
        swapper = swapper_;
        feeCollector = feeCollector_;
        s_users = users_;
        lossMode = lossMode_;
        index = RAY;
        for (uint256 i; i < users_.length; ++i) {
            vm.prank(users_[i]);
            doc_.approve(address(handler_), type(uint256).max);
        }
    }

    /*//////////////////////////////////////////////////////////////
                         FUZZED ACTIONS (seeded)
    //////////////////////////////////////////////////////////////*/

    function create(uint256 userSeed, uint256 depositSeed, uint256 purchaseSeed, uint256 periodSeed) external {
        address u = _user(userSeed);
        uint256 dep = bound(depositSeed, MIN_PURCHASE, 20_000 ether);
        uint256 purchase = bound(purchaseSeed, MIN_PURCHASE, dep);
        uint256 period = [uint256(7 days), 14 days, 30 days][periodSeed % 3];
        _create(u, dep, purchase, period);
    }

    function deposit(uint256 userSeed, uint256 schedSeed, uint256 amountSeed) external {
        address u = _user(userSeed);
        (bool ok, uint64 id,) = _pick(u, schedSeed);
        if (!ok) {
            _bump("deposit.skipNoSchedule");
            return;
        }
        uint256 amount =
            amountSeed % 3 == 0 ? bound(amountSeed >> 8, 1, 1e6) : bound(amountSeed >> 8, 1 ether, 20_000 ether);
        _deposit(u, id, amount);
    }

    function withdraw(uint256 userSeed, uint256 schedSeed, uint256 amountSeed) external {
        address u = _user(userSeed);
        (bool ok, uint64 id, IDcaManager.DcaSchedule memory s) = _pick(u, schedSeed);
        if (!ok || s.tokenBalance == 0) {
            _bump("withdraw.skipEmpty");
            return;
        }
        uint256 amount = amountSeed % 4 == 0 ? s.tokenBalance : bound(amountSeed >> 8, 1, s.tokenBalance);
        _withdraw(u, id, amount, (amountSeed >> 200) % 2 == 0);
    }

    function withdrawInterest(uint256 userSeed) external {
        _withdrawInterest(_user(userSeed));
    }

    function topUp(uint256 userSeed, uint256 schedSeed, uint256 amountSeed) external {
        address u = _user(userSeed);
        (bool ok, uint64 id, IDcaManager.DcaSchedule memory s) = _pick(u, schedSeed);
        if (!ok) {
            _bump("topUp.skipNoSchedule");
            return;
        }
        _topUp(u, id, s, amountSeed);
    }

    function setPurchaseAmount(uint256 userSeed, uint256 schedSeed, uint256 amountSeed) external {
        address u = _user(userSeed);
        (bool ok, uint64 id, IDcaManager.DcaSchedule memory s) = _pick(u, schedSeed);
        if (!ok) {
            _bump("setAmount.skipNoSchedule");
            return;
        }
        uint256 amount;
        if (amountSeed % 3 == 0 && s.tokenBalance >= MIN_PURCHASE) {
            amount = s.tokenBalance; // next purchase drains the schedule
        } else {
            amount = bound(amountSeed >> 8, MIN_PURCHASE, 5_000 ether);
        }
        _unlock();
        vm.prank(u);
        dca.setPurchaseAmount(address(doc), id, amount);
        _bump("setAmount.ok");
    }

    function togglePause(uint256 userSeed, uint256 schedSeed) external {
        address u = _user(userSeed);
        (bool ok, uint64 id, IDcaManager.DcaSchedule memory s) = _pick(u, schedSeed);
        if (!ok) {
            _bump("pause.skipNoSchedule");
            return;
        }
        _unlock();
        vm.prank(u);
        dca.setSchedulePaused(address(doc), id, !s.paused);
        _bump(s.paused ? "pause.unpaused" : "pause.paused");
    }

    function deleteSchedule(uint256 userSeed, uint256 schedSeed) external {
        address u = _user(userSeed);
        (uint64[] memory ids, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
        if (ids.length == 0) {
            _bump("delete.skipNoSchedule");
            return;
        }
        uint256 k = schedSeed % ids.length;
        _delete(u, ids[k], k, sch[k].tokenBalance);
    }

    function exitShares(uint256 userSeed) external {
        _exit(_user(userSeed));
    }

    function claimRbtc(uint256 userSeed) external {
        address u = _user(userSeed);
        uint256 c = handler.getAccumulatedRbtcBalance(u);
        if (c == 0) {
            _bump("claim.skipNone");
            return;
        }
        uint256 bal0 = u.balance;
        (address[] memory tokens, uint256[] memory routes) = _pair();
        vm.prank(u);
        dca.withdrawAllAccumulatedRbtc(tokens, routes);
        _check(u.balance - bal0 == c, "claim: paid != claimable");
        _check(handler.getAccumulatedRbtcBalance(u) == 0, "claim: claimable left after withdrawal");
        _bump("claim.ok");
    }

    function advanceIndex(uint256 seed) external {
        uint256 mode = seed % 4;
        uint256 inc;
        if (mode == 0) inc = bound(seed >> 8, 1, 1e9); // sub-share edge growth
        else if (mode == 3) inc = index * bound(seed >> 8, 500, 3000) / 10_000;
        else inc = index * bound(seed >> 8, 0, 500) / 10_000;
        if (index + inc > INDEX_CAP) inc = 0;
        if (lossMode && mode == 2) {
            uint256 dec = index * bound(seed >> 8, 500, 3000) / 10_000;
            // An Aave-style liquidity index starts at RAY and never goes below it; below RAY one wei of
            // underlying is worth more than one share and exact burns are not always expressible.
            _setIndex(index - dec > RAY ? index - dec : RAY);
            _bump("index.loss");
        } else {
            _setIndex(index + inc);
        }
        vm.warp(block.timestamp + bound(seed >> 64, 0, 3 days));
        vm.roll(block.number + bound(seed >> 128, 1, 10));
        _bump(mode == 0 ? "index.tiny" : "index.bump");
    }

    function probeLocked(uint256 userSeed, uint256 schedSeed) external {
        uint256 allowedFrom = dca.getUserMutationsAllowedFromBlock();
        if (block.number >= allowedFrom) {
            _bump("probe.skipUnlocked");
            return;
        }
        address u = _user(userSeed);
        (bool ok, uint64 id, IDcaManager.DcaSchedule memory s) = _pick(u, schedSeed);
        if (!ok || s.tokenBalance == 0) {
            _bump("probe.skipEmpty");
            return;
        }
        vm.expectRevert(abi.encodeWithSelector(IDcaManager.DcaManager__UserMutationsLocked.selector, allowedFrom));
        vm.prank(u);
        dca.withdrawToken(address(doc), id, 1);
        _bump("probe.lockedRevert");
    }

    /// @dev A user compounds all accrued interest into one schedule, then sets every schedule to spend
    ///      its whole balance. The next batch with all their rows then asks for exactly the value of
    ///      their shares: the per-row-ceiling / clamp boundary (Nethermind NM6 shape).
    function drainSetup(uint256 userSeed, uint256 schedSeed) external {
        address u = _user(userSeed);
        (uint64[] memory ids, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
        if (ids.length < 2) {
            _bump("drain.skipFewSchedules");
            return;
        }
        uint256 k = schedSeed % ids.length;
        uint256 accrued = dca.getAccruedInterest(u, address(doc), ROUTE);
        uint256 bal = sch[k].tokenBalance;
        if (accrued > 0 && sch[k].purchaseAmount - (bal % sch[k].purchaseAmount) <= accrued) {
            vm.prank(u);
            dca.topUpFromInterest(address(doc), ids[k], accrued);
            _bump("drain.toppedUp");
        }
        _unlock();
        for (uint256 i; i < ids.length; ++i) {
            uint256 tb = dca.getDcaSchedule(address(doc), ids[i]).tokenBalance;
            if (tb < MIN_PURCHASE || tb > type(uint96).max) continue;
            vm.prank(u);
            dca.setPurchaseAmount(address(doc), ids[i], tb);
        }
        _bump("drain.ok");
    }

    function batchBuy(uint256 seed, uint256 warpSeed) external {
        _batchFromSeed(seed, warpSeed);
    }

    /// @dev Second entry point so batches get twice the selector weight of a single action.
    function batchBuyRepeated(uint256 seed, uint256 warpSeed) external {
        _batchFromSeed((seed & ~uint256(3)) | 1, warpSeed); // mode 1: repeated-buyer focus
    }

    /*//////////////////////////////////////////////////////////////
                      DIRECT ACTIONS (deterministic tests)
    //////////////////////////////////////////////////////////////*/

    function directCreate(uint256 userIdx, uint256 deposit_, uint256 purchase, uint256 period)
        external
        returns (uint64)
    {
        _create(s_users[userIdx], deposit_, purchase, period);
        return uint64(dca.getSchedulesCreatedCount());
    }

    function directIndex(uint256 newIndex) external {
        _setIndex(newIndex);
    }

    function directTopUp(uint256 userIdx, uint64 id, uint256 amount) external {
        address u = s_users[userIdx];
        uint256 accrued = dca.getAccruedInterest(u, address(doc), ROUTE);
        require(amount <= accrued, "direct topUp above accrued");
        vm.prank(u);
        dca.topUpFromInterest(address(doc), id, amount);
        _bump("topUp.ok");
    }

    function directSetAmount(uint256 userIdx, uint64 id, uint256 amount) external {
        _unlock();
        vm.prank(s_users[userIdx]);
        dca.setPurchaseAmount(address(doc), id, amount);
    }

    function directWithdrawInterest(uint256 userIdx) external {
        _withdrawInterest(s_users[userIdx]);
    }

    function directExit(uint256 userIdx) external {
        _exit(s_users[userIdx]);
    }

    function directBatch(uint64[] memory ids, bool activate) external {
        Row[] memory rows = new Row[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            IDcaManager.DcaSchedule memory s = dca.getDcaSchedule(address(doc), ids[i]);
            rows[i] = Row({user: s.user, id: ids[i], amount: s.purchaseAmount});
        }
        _runBatch(rows, activate);
    }

    /*//////////////////////////////////////////////////////////////
                                CORE
    //////////////////////////////////////////////////////////////*/

    function _create(address u, uint256 deposit_, uint256 purchase, uint256 period) internal {
        (uint64[] memory ids,) = dca.getDcaSchedules(u, address(doc));
        if (ids.length >= MAX_SCHEDULES_PER_USER) {
            _bump("create.skipFull");
            return;
        }
        doc.mint(u, deposit_);
        uint256 booked0 = handler.getUserShares(u);
        vm.prank(u);
        dca.createDcaSchedule(address(doc), deposit_, purchase, period, ROUTE);
        _creditDeposit(u, deposit_, booked0);
        _bump("create.ok");
    }

    function _deposit(address u, uint64 id, uint256 amount) internal {
        doc.mint(u, amount);
        if ((amount * RAY + index / 2) / index == 0) {
            // Live Aave also refuses a deposit that mints zero scaled units.
            vm.expectRevert(MockLayerBankAToken.MockLayerBankAToken__InvalidScaledAmount.selector);
            vm.prank(u);
            dca.depositToken(address(doc), id, amount);
            {
                _bump("deposit.dustRevert");
                return;
            }
        }
        uint256 booked0 = handler.getUserShares(u);
        vm.prank(u);
        dca.depositToken(address(doc), id, amount);
        _creditDeposit(u, amount, booked0);
        _bump(amount < 1e9 ? "deposit.dust" : "deposit.ok");
    }

    function _creditDeposit(address u, uint256 amount, uint256 booked0) internal {
        uint256 minted = handler.getUserShares(u) - booked0;
        uint256 ex = _toExact(amount);
        _check(_absDiff(minted * S, ex) <= S, "deposit: minted shares differ from deposit value by > 1 share");
        exact[u] += ex;
        ops[u] += 1;
        lifetimeOps[u] += 1;
        cashIn[u] += amount;
    }

    function _withdraw(address u, uint64 id, uint256 amount, bool withInterest) internal {
        _unlock();
        uint256 accrued = dca.getAccruedInterest(u, address(doc), ROUTE);
        uint256 own = Math.mulDiv(exact[u], index, RAYS);
        uint256 bal0 = doc.balanceOf(u);
        vm.prank(u);
        if (withInterest) dca.withdrawTokenAndInterest(address(doc), id, amount);
        else dca.withdrawToken(address(doc), id, amount);
        uint256 paid = doc.balanceOf(u) - bal0;
        uint256 tol = _tolTok(u, 2);
        _check(
            paid + tol >= (amount < own ? amount : own),
            "withdraw: user paid less than min(principal debited, own value)"
        );
        _check(
            paid <= amount + (withInterest ? accrued : 0) + tol,
            "withdraw: user paid more than principal + own interest"
        );
        _debitCash(u, paid);
        _bump(withInterest ? "withdraw.withInterest" : "withdraw.ok");
    }

    function _withdrawInterest(address u) internal {
        _unlock();
        uint256 accrued = dca.getAccruedInterest(u, address(doc), ROUTE);
        uint256 bal0 = doc.balanceOf(u);
        (address[] memory tokens, uint256[] memory routes) = _pair();
        vm.prank(u);
        dca.withdrawAllAccumulatedInterest(tokens, routes);
        uint256 paid = doc.balanceOf(u) - bal0;
        uint256 tol = _tolTok(u, 2);
        _check(paid <= accrued + tol, "interest: paid above accrued interest");
        _check(paid + tol >= accrued, "interest: paid below accrued interest");
        if (paid > 0) {
            _debitCash(u, paid);
            _bump("interest.paid");
        } else {
            _bump("interest.none");
        }
    }

    function _debitCash(address u, uint256 paid) internal {
        uint256 ex = _toExact(paid);
        exact[u] = exact[u] > ex ? exact[u] - ex : 0;
        ops[u] += 1;
        lifetimeOps[u] += 1;
        cashOut[u] += paid;
    }

    function _topUp(address u, uint64 id, IDcaManager.DcaSchedule memory s, uint256 seed) internal {
        uint256 accrued = dca.getAccruedInterest(u, address(doc), ROUTE);
        if (accrued == 0) {
            _bump("topUp.skipNoInterest");
            return;
        }
        uint256 bal = s.tokenBalance;
        uint256 pa = s.purchaseAmount;
        uint256 minUseful = pa - (bal % pa); // smallest amount that funds one more purchase
        if (minUseful > accrued) {
            _bump("topUp.skipTooSmall");
            return;
        }
        uint256 amount = seed % 2 == 0 ? accrued : bound(seed >> 8, minUseful, accrued);
        vm.prank(u);
        dca.topUpFromInterest(address(doc), id, amount);
        _check(dca.getDcaSchedule(address(doc), id).tokenBalance == bal + amount, "topUp: balance not credited");
        _bump(amount == accrued ? "topUp.all" : "topUp.ok");
    }

    function _delete(address u, uint64 id, uint256 k, uint256 tokenBalance) internal {
        _unlock();
        uint256 own = Math.mulDiv(exact[u], index, RAYS);
        uint256 bal0 = doc.balanceOf(u);
        vm.prank(u);
        dca.deleteDcaSchedule(address(doc), id, k);
        uint256 paid = doc.balanceOf(u) - bal0;
        uint256 tol = _tolTok(u, 2);
        _check(
            paid + tol >= (tokenBalance < own ? tokenBalance : own),
            "delete: refund below min(schedule balance, own value)"
        );
        _check(paid <= tokenBalance + tol, "delete: refund above schedule balance");
        if (paid > 0) _debitCash(u, paid);
        _bump("delete.ok");
    }

    function _exit(address u) internal {
        uint256 booked0 = handler.getUserShares(u);
        if (booked0 == 0) {
            _bump("exit.skipNoShares");
            return;
        }
        _unlock();
        uint256 moveUnderlying = booked0 * index / RAY;
        uint256 handlerScaled0 = aToken.scaledBalanceOf(address(handler));
        (address[] memory tokens, uint256[] memory routes) = _pair();
        if ((moveUnderlying * RAY + index / 2) / index == 0) {
            // A dust position whose transfer moves zero scaled units cannot exit (the handler refuses a
            // transfer that consumed nothing). Predicted and asserted, not caught.
            vm.expectRevert(
                abi.encodeWithSelector(
                    ILendingHandler.LendingHandler__ShareConsumptionMismatch.selector,
                    booked0,
                    handlerScaled0,
                    handlerScaled0
                )
            );
            vm.prank(u);
            dca.withdrawLendingShares(tokens[0], routes[0]);
            {
                _bump("exit.dustRevert");
                return;
            }
        }
        uint256 userScaled0 = aToken.scaledBalanceOf(u);
        vm.prank(u);
        dca.withdrawLendingShares(address(doc), ROUTE);
        uint256 moved = aToken.scaledBalanceOf(u) - userScaled0;
        _check(moved <= booked0, "exit: moved more receipt shares than the user's booked shares");
        _check(handlerScaled0 - aToken.scaledBalanceOf(address(handler)) == moved, "exit: handler lost != user gained");
        _check(handler.getUserShares(u) == 0, "exit: booked shares remain after exit");
        _check(booked0 - moved <= 1, "exit: forfeited more than one share");
        _check(_absDiff(moved * S, exact[u]) <= (2 * ops[u] + 2) * S, "exit: moved shares differ from own ledger");
        (, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
        for (uint256 i; i < sch.length; ++i) {
            _check(sch[i].tokenBalance == 0, "exit: a lending schedule kept principal");
        }
        forfeited += booked0 - moved;
        exitValue[u] += moved * index / RAY;
        exact[u] = 0;
        ops[u] = 0;
        lifetimeOps[u] += 2;
        _bump(booked0 > moved ? "exit.forfeitOne" : "exit.ok");
    }

    function _batchFromSeed(uint256 seed, uint256 warpSeed) internal {
        if (warpSeed % 4 != 0) vm.warp(block.timestamp + bound(warpSeed >> 8, 1 days, 35 days));
        (Row[] memory cand, uint256 n) = _eligible();
        if (n == 0) {
            _bump("batch.skipNoRows");
            return;
        }
        _runBatch(_select(cand, n, seed), (seed >> 200) % 2 == 0);
    }

    function _runBatch(Row[] memory rows, bool activate) internal {
        Buyer[] memory b = _buyers(rows);
        uint64[] memory ids = new uint64[](rows.length);
        uint256[] memory tb0 = new uint256[](rows.length);
        for (uint256 i; i < rows.length; ++i) {
            ids[i] = rows[i].id;
            tb0[i] = dca.getDcaSchedule(address(doc), rows[i].id).tokenBalance;
        }
        uint256 native0 = address(handler).balance;
        uint256 fee0 = handler.getAccumulatedRbtcBalance(feeCollector);
        if (activate && dca.canActivateProtectedPurchaseWindow()) {
            vm.prank(swapper);
            dca.activateProtectedPurchaseWindow();
            _bump("batch.windowActivated");
        }
        IDcaManager.Batch memory batch = IDcaManager.Batch({
            scheduleIds: ids, token: address(doc), routeIndex: ROUTE, minRbtcOut: 0, quotedStablecoinIn: 0
        });
        if (lossMode) {
            // After a realized loss a repeated buyer can run out of shares mid-batch; the next row is
            // then worth zero and the documented ZeroShareValue revert rejects the whole batch. Only
            // that revert, and only when the model has a materially short buyer, is accepted.
            vm.prank(swapper);
            try dca.batchBuyRbtc(batch) {}
            catch (bytes memory err) {
                bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
                if (sel == ILendingHandler.LendingHandler__ZeroShareValue.selector) {
                    _check(_someBuyerShort(b), "batch: ZeroShareValue without a short buyer");
                    _bump("batch.zeroShareValueRevert");
                } else {
                    // Rows clamped to dust can fund less than one MoC price unit (50,000 base units per
                    // wei here), so the venue pays zero and PurchaseRbtc refuses the batch.
                    _check(
                        sel == IPurchaseRbtc.PurchaseRbtc__RbtcBatchPurchaseFailed.selector
                            && _fundedValue(b) < BTC_PRICE_MOCK + _tolSum(b),
                        "batch: unexpected revert"
                    );
                    _bump("batch.dustZeroOutputRevert");
                }
                return;
            }
        } else {
            vm.prank(swapper);
            dca.batchBuyRbtc(batch);
        }
        uint256 q = address(handler).balance - native0;
        for (uint256 i; i < rows.length; ++i) {
            _check(
                dca.getDcaSchedule(address(doc), rows[i].id).tokenBalance == tb0[i] - rows[i].amount,
                "batch: schedule not debited exactly its purchase amount"
            );
        }
        uint256 credited = _checkBuyers(b, q);
        uint256 fee = handler.getAccumulatedRbtcBalance(feeCollector) - fee0;
        _check(credited + fee <= q, "batch: credited more rBTC than measured");
        _check(credited + fee + rows.length + 1 >= q, "batch: rBTC left uncredited beyond floor dust");
        _bump("batch.ok");
        if (rows.length > 1) _bump("batch.multiRow");
    }

    function _checkBuyers(Buyer[] memory b, uint256 q) internal returns (uint256 credited) {
        uint256 g;
        uint256 tolSum;
        for (uint256 j; j < b.length; ++j) {
            g += b[j].w;
            tolSum += b[j].tol;
        }
        _check(g > 0, "model: batch funded value is zero");
        for (uint256 j; j < b.length; ++j) {
            Buyer memory x = b[j];
            uint256 booked1 = handler.getUserShares(x.u);
            _check(booked1 <= x.booked0, "batch: buyer's booked shares grew");
            uint256 debit = x.booked0 - booked1;
            // The user's own shares fund the user's own rows: no more, no less (within rounding).
            _check(
                debit * S + _toExact(x.tol) >= _toExact(x.w),
                "batch: buyer debited less than own funded rows (paid by others)"
            );
            _check(debit * S <= _toExact(x.w + x.tol) + x.rows * S, "batch: buyer debited more than own funded rows");
            // rBTC credit is proportional to the buyer's own funded spend (flat fee).
            uint256 dc = handler.getAccumulatedRbtcBalance(x.u) - x.claim0;
            credited += dc;
            uint256 expected = Math.mulDiv(q * (10_000 - FEE_BPS), x.w, g * 10_000);
            uint256 slack = x.rows + 2 + Math.mulDiv(q, x.tol + x.rows, g) + Math.mulDiv(q, tolSum, g) + 1;
            _check(dc + slack >= expected, "batch: buyer credited less rBTC than own share of output");
            _check(dc <= expected + slack, "batch: buyer credited more rBTC than own share of output");
            // Ledger update from the model, not from the handler.
            uint256 dEx = _toExact(x.w);
            exact[x.u] = x.exact0 > dEx ? x.exact0 - dEx : 0;
            spent[x.u] += x.w;
            ops[x.u] += x.rows;
            lifetimeOps[x.u] += x.rows + 1;
            if (x.rows > 1) _bump("batch.repeatedBuyer");
            // Witness only (not an oracle): the handler's clamp branch ran when the debit fell short of
            // the per-row ceilings the rows would need.
            if (booked1 == 0 && debit * index < x.r * RAY) _bump("batch.implClampObserved");
            if (x.r > x.avail + 1 ether) _bump("batch.materiallyShortBuyer");
            if (x.r > x.avail) _bump("batch.clampedBuyer");
            else if (x.r + x.tol > x.avail) _bump("batch.nearClampBuyer");
        }
    }

    uint256 internal constant BTC_PRICE_MOCK = 50_000; // MockMocProxy: rBTC wei = DOC base units / 50,000

    function _fundedValue(Buyer[] memory b) internal pure returns (uint256 g) {
        for (uint256 j; j < b.length; ++j) {
            g += b[j].w;
        }
    }

    function _tolSum(Buyer[] memory b) internal pure returns (uint256 t) {
        for (uint256 j; j < b.length; ++j) {
            t += b[j].tol;
        }
    }

    function _someBuyerShort(Buyer[] memory b) internal pure returns (bool) {
        for (uint256 j; j < b.length; ++j) {
            if (b[j].r > b[j].avail) return true;
        }
        return false;
    }

    function _buyers(Row[] memory rows) internal view returns (Buyer[] memory out) {
        Buyer[] memory tmp = new Buyer[](rows.length);
        uint256 n;
        for (uint256 i; i < rows.length; ++i) {
            uint256 j;
            while (j < n && tmp[j].u != rows[i].user) ++j;
            if (j == n) {
                address u = rows[i].user;
                tmp[n] = Buyer({
                    u: u,
                    rows: 0,
                    r: 0,
                    booked0: handler.getUserShares(u),
                    exact0: exact[u],
                    claim0: handler.getAccumulatedRbtcBalance(u),
                    avail: Math.mulDiv(exact[u], index, RAYS),
                    w: 0,
                    tol: 0
                });
                ++n;
            }
            tmp[j].rows += 1;
            tmp[j].r += rows[i].amount;
        }
        out = new Buyer[](n);
        for (uint256 j; j < n; ++j) {
            out[j] = tmp[j];
            out[j].w = out[j].r < out[j].avail ? out[j].r : out[j].avail;
            out[j].tol = _tolTok(out[j].u, out[j].rows + 2);
        }
    }

    function _eligible() internal view returns (Row[] memory rows, uint256 n) {
        rows = new Row[](s_users.length * MAX_SCHEDULES_PER_USER);
        uint256 dayStart = block.timestamp - (block.timestamp % 1 days);
        for (uint256 i; i < s_users.length; ++i) {
            address u = s_users[i];
            if (handler.getUserShares(u) == 0) continue;
            (uint64[] memory ids, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
            for (uint256 k; k < ids.length; ++k) {
                IDcaManager.DcaSchedule memory s = sch[k];
                if (s.paused || s.tokenBalance < s.purchaseAmount || s.routeIndex != ROUTE) continue;
                if (s.cadenceAnchor != 0 && dayStart < uint256(s.cadenceAnchor) + s.purchasePeriod) continue;
                rows[n++] = Row({user: u, id: ids[k], amount: s.purchaseAmount});
            }
        }
    }

    function _select(Row[] memory cand, uint256 n, uint256 seed) internal returns (Row[] memory out) {
        uint256 mode = seed % 4;
        bool[] memory take = new bool[](n);
        uint256 m;
        if (mode == 1) {
            address rep = _repeatedUser(cand, n);
            if (rep != address(0)) {
                bool other;
                for (uint256 i; i < n; ++i) {
                    if (cand[i].user == rep) take[i] = true;
                    else if (!other) (take[i], other) = (true, true);
                }
                _bump("select.repeatedFocus");
            } else {
                mode = 0;
            }
        }
        if (mode == 0) {
            for (uint256 i; i < n; ++i) {
                take[i] = true;
            }
        } else if (mode == 2) {
            for (uint256 i; i < n; ++i) {
                take[i] = (seed >> (8 + i)) & 1 == 1;
            }
        } else if (mode == 3) {
            take[(seed >> 8) % n] = true;
        }
        for (uint256 i; i < n; ++i) {
            if (take[i]) ++m;
        }
        if (m == 0) {
            take[(seed >> 8) % n] = true;
            m = 1;
        }
        if (m > MAX_ROWS) m = MAX_ROWS;
        out = new Row[](m);
        uint256 k;
        for (uint256 i; i < n && k < m; ++i) {
            if (take[i]) out[k++] = cand[i];
        }
        // Shuffle so a repeated buyer's rows are interleaved with other buyers' rows.
        for (uint256 i = m; i > 1; --i) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % i;
            (out[i - 1], out[j]) = (out[j], out[i - 1]);
        }
    }

    function _repeatedUser(Row[] memory cand, uint256 n) internal pure returns (address) {
        for (uint256 i; i < n; ++i) {
            for (uint256 j = i + 1; j < n; ++j) {
                if (cand[i].user == cand[j].user) return cand[i].user;
            }
        }
        return address(0);
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _pick(address u, uint256 seed)
        internal
        view
        returns (bool ok, uint64 id, IDcaManager.DcaSchedule memory s)
    {
        (uint64[] memory ids, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
        if (ids.length == 0) return (false, 0, s);
        uint256 k = seed % ids.length;
        return (true, ids[k], sch[k]);
    }

    function _unlock() internal {
        uint256 allowedFrom = dca.getUserMutationsAllowedFromBlock();
        if (block.number < allowedFrom) {
            vm.roll(allowedFrom);
            _bump("lock.rolledForward");
        }
    }

    function _setIndex(uint256 newIndex) internal {
        require(newIndex >= index || lossMode, "harness: index only grows (live LayerBank)");
        index = newIndex;
        aToken.setNormalizedIncome(newIndex, true);
    }

    function _pair() internal view returns (address[] memory tokens, uint256[] memory routes) {
        tokens = new address[](1);
        routes = new uint256[](1);
        tokens[0] = address(doc);
        routes[0] = ROUTE;
    }

    function _user(uint256 seed) internal view returns (address) {
        return s_users[seed % s_users.length];
    }

    function _toExact(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, RAYS, index);
    }

    /// @dev Token-wei tolerance: two shares per past share-moving op plus `extra`, valued at the index.
    function _tolTok(address u, uint256 extra) internal view returns (uint256) {
        return (2 * ops[u] + extra + 2) * (index / RAY + 1);
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }

    function _check(bool ok, string memory what) internal pure {
        if (!ok) revert(string.concat("VIOLATION: ", what));
    }

    function _bump(string memory key) internal {
        bytes32 h = keccak256(bytes(key));
        if (s_count[h] == 0) s_keys.push(key);
        ++s_count[h];
    }

    /*//////////////////////////////////////////////////////////////
                         VIEWS FOR INVARIANTS
    //////////////////////////////////////////////////////////////*/

    function users() external view returns (address[] memory) {
        return s_users;
    }

    function witness(string memory key) external view returns (uint256) {
        return s_count[keccak256(bytes(key))];
    }

    function report() external view returns (string memory out) {
        for (uint256 i; i < s_keys.length; ++i) {
            out = string.concat(out, s_keys[i], "=", vm.toString(s_count[keccak256(bytes(s_keys[i]))]), " ");
        }
    }

    function ledgerTolerance(address u) external view returns (uint256) {
        return (2 * ops[u] + 2) * S;
    }

    function tokenTolerance(address u) external view returns (uint256) {
        return _tolTok(u, 2);
    }

    /// @dev Cumulative budget for the no-loss check: every op since deployment, two shares each.
    function lossTolerance(address u) external view returns (uint256) {
        return (2 * lifetimeOps[u] + 4) * (index / RAY + 1);
    }
}

/// @notice Shared deployment: real OperationsAdmin, DcaManager and LayerBankDocHandlerMoc on mocks.
abstract contract ZealynxBatchBooksBase is Test {
    uint256 internal constant ROUTE_INDEX = 1;
    address internal OWNER = makeAddr("bb-owner");
    address internal SWAPPER = makeAddr("bb-swapper");
    address internal FEE_COLLECTOR = makeAddr("bb-feeCollector");

    ZealynxBatchBooksActor internal actor;
    DcaManager internal dca;
    LayerBankDocHandlerMoc internal handler;
    MockStablecoin internal doc;
    MockLayerBankAToken internal aToken;

    function _deploy() internal {
        _deploy(false);
    }

    function _deploy(bool lossMode) internal {
        doc = new MockStablecoin(address(this));
        MockMocProxy moc = new MockMocProxy(address(doc));
        vm.deal(address(moc), 1e30);
        OperationsAdmin ops = new OperationsAdmin(OWNER);
        dca = new DcaManager(address(ops), 7 days, 10, OWNER);
        aToken = new MockLayerBankAToken(address(doc));
        MockLayerBankPool pool = new MockLayerBankPool(aToken);
        aToken.setPool(address(pool));
        aToken.setNormalizedIncome(1e27, true);
        handler = new LayerBankDocHandlerMoc(
            address(dca),
            address(doc),
            address(aToken),
            FEE_COLLECTOR,
            address(moc),
            IPurchaseFees.FeeSettings({minFeeRate: 100, maxFeeRate: 100, feePurchaseLowerBound: 250 ether}),
            OWNER
        );
        vm.prank(address(handler));
        doc.approve(address(moc), type(uint256).max);
        vm.startPrank(OWNER);
        ops.registerRoute(ROUTE_INDEX, true);
        ops.addSwapper(SWAPPER);
        ops.assignHandler(address(doc), ROUTE_INDEX, address(handler));
        dca.setTokenMinPurchaseAmount(address(doc), 25 ether);
        vm.stopPrank();

        address[] memory us = new address[](4);
        for (uint256 i; i < 4; ++i) {
            us[i] = makeAddr(string.concat("bb-user", vm.toString(i)));
        }
        actor = new ZealynxBatchBooksActor(dca, handler, doc, aToken, SWAPPER, FEE_COLLECTOR, us, lossMode);
        vm.warp(1_767_225_600); // 2026-01-01T00:00:00Z, day-aligned
    }

    /// @dev Every receipt share the handler holds is booked to a user or was measurably forfeited.
    function _assertBooks() internal view {
        address[] memory us = actor.users();
        uint256 booked;
        for (uint256 i; i < us.length; ++i) {
            booked += handler.getUserShares(us[i]);
        }
        require(
            booked + actor.forfeited() == aToken.scaledBalanceOf(address(handler)),
            "INVARIANT: booked + forfeited != receipt shares"
        );
    }

    function _assertLedgers() internal view {
        address[] memory us = actor.users();
        uint256 idx = actor.index();
        for (uint256 i; i < us.length; ++i) {
            address u = us[i];
            uint256 bookedS = handler.getUserShares(u) * 1e18;
            uint256 ex = actor.exact(u);
            uint256 d = bookedS > ex ? bookedS - ex : ex - bookedS;
            require(d <= actor.ledgerTolerance(u), "INVARIANT: booked shares drifted from the user's own ledger");
            uint256 value = handler.getUserShares(u) * idx / 1e27;
            uint256 tol = actor.tokenTolerance(u);
            // Principal booked in DcaManager is backed by the user's own shares (index never falls).
            (, IDcaManager.DcaSchedule[] memory sch) = dca.getDcaSchedules(u, address(doc));
            uint256 principal;
            for (uint256 k; k < sch.length; ++k) {
                principal += sch[k].tokenBalance;
            }
            if (actor.lossMode()) continue; // the next two promises assume the index never falls
            require(principal <= value + tol, "INVARIANT: user principal not backed by own shares");
            // No user loss: everything out plus what is left is at least what went in.
            require(
                actor.cashOut(u) + actor.spent(u) + actor.exitValue(u) + value + actor.lossTolerance(u)
                    >= actor.cashIn(u),
                "INVARIANT: user value below deposits"
            );
        }
    }

    function _assertRbtcAndIdle() internal view {
        address[] memory us = actor.users();
        uint256 claims = handler.getAccumulatedRbtcBalance(FEE_COLLECTOR);
        for (uint256 i; i < us.length; ++i) {
            claims += handler.getAccumulatedRbtcBalance(us[i]);
        }
        require(claims <= address(handler).balance, "INVARIANT: rBTC claims exceed handler balance");
        require(doc.balanceOf(address(handler)) == 0, "INVARIANT: idle stablecoin on the handler");
    }
}

/// forge-config: default.invariant.fail-on-revert = true
/// forge-config: default.invariant.show-metrics = true
contract ZealynxLendingBatchBooksInvariantTest is StdInvariant, ZealynxBatchBooksBase {
    function _lossMode() internal pure virtual returns (bool) {
        return false;
    }

    function setUp() public {
        _deploy(_lossMode());
        bytes4[] memory sel = new bytes4[](15);
        sel[0] = ZealynxBatchBooksActor.create.selector;
        sel[1] = ZealynxBatchBooksActor.deposit.selector;
        sel[2] = ZealynxBatchBooksActor.withdraw.selector;
        sel[3] = ZealynxBatchBooksActor.withdrawInterest.selector;
        sel[4] = ZealynxBatchBooksActor.topUp.selector;
        sel[5] = ZealynxBatchBooksActor.setPurchaseAmount.selector;
        sel[6] = ZealynxBatchBooksActor.togglePause.selector;
        sel[7] = ZealynxBatchBooksActor.deleteSchedule.selector;
        sel[8] = ZealynxBatchBooksActor.exitShares.selector;
        sel[9] = ZealynxBatchBooksActor.claimRbtc.selector;
        sel[10] = ZealynxBatchBooksActor.advanceIndex.selector;
        sel[11] = ZealynxBatchBooksActor.probeLocked.selector;
        sel[12] = ZealynxBatchBooksActor.batchBuy.selector;
        sel[13] = ZealynxBatchBooksActor.batchBuyRepeated.selector;
        sel[14] = ZealynxBatchBooksActor.drainSetup.selector;
        targetContract(address(actor));
        targetSelector(FuzzSelector({addr: address(actor), selectors: sel}));
    }

    function invariant_receiptBooksBalance() public view {
        _assertBooks();
    }

    function invariant_perUserLedgerBackingAndNoLoss() public view {
        _assertLedgers();
    }

    function invariant_rbtcSolventAndNoIdleStablecoin() public view {
        _assertRbtcAndIdle();
    }

    /// @dev Per-run witnesses are appended to `ZEALYNX_WITNESS_FILE` (when set) so reachability is judged
    ///      over the whole campaign, not per run. Needs fs write permission for that path.
    function afterInvariant() public {
        string memory line = string.concat(actor.lossMode() ? "variant.loss=1 " : "variant.live=1 ", actor.report());
        console.log("WITNESS", line);
        string memory path = vm.envOr("ZEALYNX_WITNESS_FILE", string(""));
        if (bytes(path).length != 0) vm.writeLine(path, line);
    }
}

/// @notice Same campaign, but the venue index may also fall (a realized loss): drives the clamp branch and the
///         documented ZeroShareValue revert with buyers short of shares. Live LayerBank never lowers its index,
///         so the two checks that assume it (principal backed, no user loss) are skipped here.
/// forge-config: default.invariant.fail-on-revert = true
/// forge-config: default.invariant.show-metrics = true
contract ZealynxLendingBatchBooksLossInvariantTest is ZealynxLendingBatchBooksInvariantTest {
    function _lossMode() internal pure override returns (bool) {
        return true;
    }
}

/// @notice Deterministic reachability of the fragile phase, and a paired-order trace.
contract ZealynxLendingBatchBooksDirect is ZealynxBatchBooksBase {
    function setUp() public {
        _deploy();
    }

    function _checkAll() internal view {
        _assertBooks();
        _assertLedgers();
        _assertRbtcAndIdle();
    }

    /// @dev NM6 shape through the full stack: interleaved rows [A1, B, A2, A3], A's interest topped
    ///      into one schedule so per-row ceilings exceed A's aggregate shares.
    function test_direct_repeatedBuyerInterleavedWithTopUpClamp() public {
        uint64 a1 = actor.directCreate(0, 100 ether, 100 ether, 7 days);
        uint64 b1 = actor.directCreate(1, 300 ether, 60 ether, 7 days);
        uint64 a2 = actor.directCreate(0, 50 ether, 25 ether, 7 days);
        uint64 a3 = actor.directCreate(0, 50 ether, 25 ether, 7 days);
        actor.directIndex(15e26);
        uint256 accrued = dca.getAccruedInterest(makeAddr("bb-user0"), address(doc), ROUTE_INDEX);
        actor.directTopUp(0, a2, 50 ether - 2);
        actor.directTopUp(0, a3, accrued - (50 ether - 2));
        actor.directSetAmount(0, a2, 100 ether - 2);
        actor.directSetAmount(0, a3, accrued + 2);
        actor.directIndex(15e26 + 5_000_000);
        uint64[] memory ids = new uint64[](4);
        (ids[0], ids[1], ids[2], ids[3]) = (a1, b1, a2, a3);
        actor.directBatch(ids, true);
        _checkAll();
        assertGt(actor.witness("batch.repeatedBuyer"), 0, "repeated-buyer batch not reached");
        console.log("WITNESS", actor.report());
    }

    /// @dev Paired order: A's interest withdrawal before vs after a batch both A and B are in must
    ///      leave B's shares identical and B's rBTC equal within floor dust.
    function testFuzz_pairedOrder_interestVsBatch(uint256 depA, uint256 depB, uint256 growth) public {
        depA = bound(depA, 50 ether, 20_000 ether);
        depB = bound(depB, 50 ether, 20_000 ether);
        growth = bound(growth, 1, 5e26);
        address userB = makeAddr("bb-user1");
        uint64 a = actor.directCreate(0, depA, depA / 2, 7 days);
        uint64 b = actor.directCreate(1, depB, depB / 2, 7 days);
        actor.directIndex(1e27 + growth);
        uint64[] memory ids = new uint64[](2);
        (ids[0], ids[1]) = (a, b);

        uint256 snap = vm.snapshot();
        actor.directWithdrawInterest(0);
        actor.directBatch(ids, false);
        _checkAll();
        uint256 sharesB1 = handler.getUserShares(userB);
        uint256 rbtcB1 = handler.getAccumulatedRbtcBalance(userB);
        vm.revertTo(snap);

        actor.directBatch(ids, false);
        actor.directWithdrawInterest(0);
        _checkAll();
        assertEq(handler.getUserShares(userB), sharesB1, "B's shares depend on A's order");
        uint256 rbtcB2 = handler.getAccumulatedRbtcBalance(userB);
        assertApproxEqAbs(rbtcB2, rbtcB1, 2, "B's rBTC depends on A's order");
    }

    /// @dev Paired order: A exits its shares before vs after a batch that contains only B.
    function testFuzz_pairedOrder_exitVsBatch(uint256 depA, uint256 depB, uint256 growth) public {
        depA = bound(depA, 50 ether, 20_000 ether);
        depB = bound(depB, 50 ether, 20_000 ether);
        growth = bound(growth, 1, 5e26);
        address userA = makeAddr("bb-user0");
        address userB = makeAddr("bb-user1");
        actor.directCreate(0, depA, depA / 2, 7 days);
        uint64 b = actor.directCreate(1, depB, depB / 2, 7 days);
        actor.directIndex(1e27 + growth);
        uint64[] memory ids = new uint64[](1);
        ids[0] = b;

        uint256 snap = vm.snapshot();
        actor.directExit(0);
        actor.directBatch(ids, false);
        _checkAll();
        uint256 sharesB1 = handler.getUserShares(userB);
        uint256 rbtcB1 = handler.getAccumulatedRbtcBalance(userB);
        uint256 aScaled1 = aToken.scaledBalanceOf(userA);
        vm.revertTo(snap);

        actor.directBatch(ids, false);
        actor.directExit(0);
        _checkAll();
        assertEq(handler.getUserShares(userB), sharesB1, "B's shares depend on A's exit order");
        assertEq(handler.getAccumulatedRbtcBalance(userB), rbtcB1, "B's rBTC depends on A's exit order");
        assertEq(aToken.scaledBalanceOf(userA), aScaled1, "A's exit depends on B's batch");
    }
}
