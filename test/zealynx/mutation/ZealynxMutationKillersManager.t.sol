// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DcaManager} from "src/DcaManager.sol";
import {OperationsAdmin} from "src/OperationsAdmin.sol";
import {IdleDocHandlerMoc} from "src/idle/IdleDocHandlerMoc.sol";
import {LayerBankDocHandlerMoc} from "src/layerbank/LayerBankDocHandlerMoc.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {IOperationsAdmin} from "src/interfaces/IOperationsAdmin.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {MockStablecoin} from "../../mocks/MockStablecoin.sol";
import {MockMocProxy} from "../../mocks/MockMocProxy.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "../../mocks/MockLayerBank.sol";
import {MockReentrantStablecoin, ITransferHook} from "../../mocks/MockReentrantStablecoin.sol";
import {reentrantCall} from "../../utils/OzRevert.sol";
import "../../Constants.sol";

/// @dev Shared deployment: one OperationsAdmin, one DcaManager, one DOC-like token on three routes.
abstract contract ZealynxKillerSystem is Test {
    address internal constant OWNER = address(0x1111);
    address internal constant SWAPPER = address(0x5A99);
    address internal constant FEE_COLLECTOR = address(0xFEE);
    /// A second idle route registered above the LayerBank route, so route-index ordering matters.
    uint256 internal constant IDLE_HIGH_INDEX = 3;

    OperationsAdmin internal operationsAdmin;
    DcaManager internal dcaManager;
    address internal token;
    MockMocProxy internal moc;
    MockLayerBankAToken internal aToken;
    IdleDocHandlerMoc internal idleHandler; // IDLE_INDEX (0)
    LayerBankDocHandlerMoc internal lendingHandler; // LAYERBANK_INDEX (1)
    IdleDocHandlerMoc internal idleHighHandler; // IDLE_HIGH_INDEX (3)

    function _deploySystem(address token_) internal {
        token = token_;
        vm.startPrank(OWNER);
        operationsAdmin = new OperationsAdmin(OWNER);
        dcaManager = new DcaManager(address(operationsAdmin), MIN_PURCHASE_PERIOD, MAX_SCHEDULES_PER_TOKEN, OWNER);
        vm.stopPrank();

        moc = new MockMocProxy(token);
        vm.deal(address(moc), 100 ether);
        aToken = new MockLayerBankAToken(token);
        aToken.setPool(address(new MockLayerBankPool(aToken)));
        idleHandler =
            new IdleDocHandlerMoc(address(dcaManager), token, FEE_COLLECTOR, address(moc), _feeSettings(), OWNER);
        lendingHandler = new LayerBankDocHandlerMoc(
            address(dcaManager), token, address(aToken), FEE_COLLECTOR, address(moc), _feeSettings(), OWNER
        );
        idleHighHandler =
            new IdleDocHandlerMoc(address(dcaManager), token, FEE_COLLECTOR, address(moc), _feeSettings(), OWNER);

        vm.startPrank(OWNER);
        operationsAdmin.registerRoute(LAYERBANK_INDEX, true);
        operationsAdmin.registerRoute(IDLE_HIGH_INDEX, false);
        operationsAdmin.assignHandler(token, IDLE_INDEX, address(idleHandler));
        operationsAdmin.assignHandler(token, LAYERBANK_INDEX, address(lendingHandler));
        operationsAdmin.assignHandler(token, IDLE_HIGH_INDEX, address(idleHighHandler));
        operationsAdmin.addSwapper(SWAPPER);
        dcaManager.setTokenMinPurchaseAmount(token, MIN_PURCHASE_AMOUNT);
        vm.stopPrank();

        // Mirrors live MoC's power to take a handler's DOC (PurchaseMocBehaviorTest uses the same allowance).
        vm.prank(address(idleHandler));
        MockStablecoin(token).approve(address(moc), type(uint256).max);
        vm.prank(address(idleHighHandler));
        MockStablecoin(token).approve(address(moc), type(uint256).max);
    }

    function _feeSettings() internal pure returns (IPurchaseFees.FeeSettings memory) {
        return IPurchaseFees.FeeSettings({
            minFeeRate: MIN_FEE_RATE, maxFeeRate: MAX_FEE_RATE_TEST, feePurchaseLowerBound: FEE_PURCHASE_LOWER_BOUND
        });
    }

    function _approveHandlers(address user) internal {
        vm.startPrank(user);
        MockStablecoin(token).approve(address(idleHandler), type(uint256).max);
        MockStablecoin(token).approve(address(lendingHandler), type(uint256).max);
        MockStablecoin(token).approve(address(idleHighHandler), type(uint256).max);
        vm.stopPrank();
    }

    function _create(address user, uint256 deposit, uint256 routeIndex) internal returns (uint64 scheduleId) {
        vm.prank(user);
        dcaManager.createDcaSchedule(token, deposit, MIN_PURCHASE_AMOUNT, MIN_PURCHASE_PERIOD, routeIndex);
        (uint64[] memory ids,) = dcaManager.getDcaSchedules(user, token);
        scheduleId = ids[ids.length - 1];
    }

    function _balance(uint64 scheduleId) internal view returns (uint256) {
        return dcaManager.getDcaSchedule(token, scheduleId).tokenBalance;
    }

    function _ids(address user) internal view returns (uint64[] memory ids) {
        (ids,) = dcaManager.getDcaSchedules(user, token);
    }
}

/**
 * @notice DcaManager and OperationsAdmin tests that kill surviving mutants found by the Zealynx mutation
 *         campaign (mewt 4.0.0, 2026-12-14). Each test names the mutant it kills and what the guarded line protects.
 */
contract ZealynxMutationKillersManager is ZealynxKillerSystem {
    address internal user = address(0xA11CE);
    address internal other = address(0x0B0B);

    function setUp() public {
        _deploySystem(address(new MockStablecoin(address(this))));
        MockStablecoin(token).mint(user, 10_000 ether);
        MockStablecoin(token).mint(other, 10_000 ether);
        _approveHandlers(user);
        _approveHandlers(other);
    }

    /// Kills DcaManager.sol:328 `continue` -> `break`, `!=` -> `<` on the route and
    /// `== 0` -> `< 0` on the balance. withdrawLendingShares hands the user every receipt share they own
    /// on the route, so it must zero every schedule on that route and no other: a lending schedule left with a
    /// balance would later be bought with other users' shares, and an idle schedule zeroed by mistake loses its
    /// recorded principal. The existing tests never place a non-matching schedule before a matching one, never
    /// hold a schedule on a higher route, and never check that only nonzero balances are logged.
    function test_withdrawLendingSharesClearsExactlyThatRoutesSchedules() public {
        uint64 idleHigh = _create(user, 100 ether, IDLE_HIGH_INDEX); // listed first, on a higher route
        uint64 lending = _create(user, 100 ether, LAYERBANK_INDEX);
        uint64 emptied = _create(user, 50 ether, LAYERBANK_INDEX);
        vm.prank(user);
        dcaManager.withdrawToken(token, emptied, type(uint256).max);
        assertEq(_balance(emptied), 0);

        vm.recordLogs();
        vm.prank(user);
        dcaManager.withdrawLendingShares(token, LAYERBANK_INDEX);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_balance(lending), 0, "the lending schedule after a non-matching one is cleared");
        assertEq(_balance(idleHigh), 100 ether, "the schedule on the other (higher) route keeps its balance");
        assertEq(_balance(emptied), 0);
        uint256 balanceLogs;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(dcaManager)
                    && logs[i].topics[0] == IDcaManager.DcaManager__TokenBalanceUpdated.selector
            ) {
                ++balanceLogs;
            }
        }
        assertEq(balanceLogs, 1, "only the nonzero balance is cleared and logged");
        assertGt(aToken.balanceOf(user), 0, "the user received the route's receipt shares");
    }

    /// Kills DcaManager.sol:525 `!=` -> `<`. The existing mismatch test names a schedule on a lower
    /// route than the batch. A schedule on a HIGHER route must be refused as well: otherwise the batch handler
    /// spends that schedule's amount out of its own pool, which belongs to other users.
    function test_batchRefusesAScheduleFromAHigherRoute() public {
        uint64 id = _create(user, 100 ether, IDLE_HIGH_INDEX);
        _create(other, 1_000 ether, IDLE_INDEX); // pooled principal in the batch handler
        uint64[] memory ids = new uint64[](1);
        ids[0] = id;
        uint256 poolBefore = MockStablecoin(token).balanceOf(address(idleHandler));

        vm.prank(SWAPPER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IDcaManager.DcaManager__RouteIndexMismatch.selector, token, id, IDLE_HIGH_INDEX, IDLE_INDEX
            )
        );
        dcaManager.batchBuyRbtc(
            IDcaManager.Batch({
                scheduleIds: ids, token: token, routeIndex: IDLE_INDEX, minRbtcOut: 0, quotedStablecoinIn: 0
            })
        );
        assertEq(
            MockStablecoin(token).balanceOf(address(idleHandler)), poolBefore, "the other user's pool is untouched"
        );

        // Positive control: the same schedule buys on its own route.
        vm.prank(SWAPPER);
        dcaManager.batchBuyRbtc(
            IDcaManager.Batch({
                scheduleIds: ids, token: token, routeIndex: IDLE_HIGH_INDEX, minRbtcOut: 0, quotedStablecoinIn: 0
            })
        );
        assertEq(_balance(id), 100 ether - MIN_PURCHASE_AMOUNT);
    }

    /// Kills DcaManager.sol:623 `!=` -> `<`. deleteDcaSchedule trusts a caller-supplied index into
    /// the user's id list. When that index holds a LARGER id than the one being deleted, the mutant swap-pops the
    /// wrong id: the deleted schedule stays listed and a live schedule drops out of the list, so list-driven
    /// paths (withdrawLendingShares, getDcaSchedules) stop seeing it.
    function test_deleteWithTheIndexOfALargerIdReverts() public {
        uint64 a = _create(user, 100 ether, IDLE_INDEX);
        uint64 b = _create(user, 100 ether, IDLE_INDEX);
        assertGt(b, a);

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(IDcaManager.DcaManager__ScheduleIdIndexMismatch.selector, token, a, 1));
        dcaManager.deleteDcaSchedule(token, a, 1);

        uint64[] memory ids = _ids(user);
        assertEq(ids.length, 2);
        assertEq(ids[0], a);
        assertEq(ids[1], b);

        // Positive control: the right index deletes `a` and keeps `b`.
        vm.prank(user);
        dcaManager.deleteDcaSchedule(token, a, 0);
        ids = _ids(user);
        assertEq(ids.length, 1);
        assertEq(ids[0], b);
    }

    /// Kills DcaManager.sol:693 `!=` -> `>`. The paired-array check must refuse a LONGER route array
    /// too; the mutant silently ignores the extra route indexes, so a caller's request is partly dropped.
    function test_withdrawAllRefusesExtraRouteIndexes() public {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory routes = new uint256[](2);
        routes[0] = IDLE_INDEX;
        routes[1] = LAYERBANK_INDEX;

        vm.prank(user);
        vm.expectRevert(IDcaManager.DcaManager__ArraysLengthMismatch.selector);
        dcaManager.withdrawAllAccumulatedRbtc(tokens, routes);

        vm.prank(user);
        vm.expectRevert(IDcaManager.DcaManager__ArraysLengthMismatch.selector);
        dcaManager.withdrawAllAccumulatedInterest(tokens, routes);
    }

    /// Kills OperationsAdmin.sol:92 `!=` -> `>`. assignHandler must refuse a handler for another
    /// token whatever the address order; the existing test only uses a handler token that sorts above.
    function test_assignHandlerRefusesAHandlerForALowerAddressToken() public {
        MockStablecoin x = new MockStablecoin(address(this));
        MockStablecoin y = new MockStablecoin(address(this));
        (address low, address high) = address(x) < address(y) ? (address(x), address(y)) : (address(y), address(x));
        IdleDocHandlerMoc wrongToken =
            new IdleDocHandlerMoc(address(dcaManager), low, FEE_COLLECTOR, address(moc), _feeSettings(), OWNER);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOperationsAdmin.OperationsAdmin__HandlerTokenMismatch.selector, high, address(wrongToken)
            )
        );
        operationsAdmin.assignHandler(high, IDLE_INDEX, address(wrongToken));
        assertEq(operationsAdmin.getHandler(high, IDLE_INDEX), address(0));
    }

    /// Kills OperationsAdmin.sol:96 `!=` -> `<`. assignHandler must refuse a handler whose DcaManager
    /// answers to another OperationsAdmin whatever the address order; a handler bound to a foreign DcaManager
    /// would accept no calls from this deployment's DcaManager and strand deposits routed to it.
    function test_assignHandlerRefusesAHandlerOfAHigherAddressAdmin() public {
        vm.startPrank(OWNER);
        OperationsAdmin p = new OperationsAdmin(OWNER);
        OperationsAdmin q = new OperationsAdmin(OWNER);
        vm.stopPrank();
        (OperationsAdmin low, OperationsAdmin high) = address(p) < address(q) ? (p, q) : (q, p);
        vm.prank(OWNER);
        DcaManager foreignManager = new DcaManager(address(high), MIN_PURCHASE_PERIOD, MAX_SCHEDULES_PER_TOKEN, OWNER);
        IdleDocHandlerMoc foreign =
            new IdleDocHandlerMoc(address(foreignManager), token, FEE_COLLECTOR, address(moc), _feeSettings(), OWNER);

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOperationsAdmin.OperationsAdmin__HandlerDcaManagerMismatch.selector,
                address(foreign),
                address(foreignManager)
            )
        );
        low.assignHandler(token, IDLE_INDEX, address(foreign));
        assertEq(low.getHandler(token, IDLE_INDEX), address(0));
    }
}

/// @dev Schedule owner whose token transfers call back into it; it then makes one armed DcaManager call and
///      records the outcome instead of bubbling it, so the outer guarded call still completes.
contract ZealynxReentrantUser is ITransferHook {
    DcaManager public immutable dca;
    address public immutable token;
    bytes private s_armed;
    bool public fired;
    bool public lastOk;
    bytes public lastReturn;

    constructor(DcaManager dca_, address token_) {
        dca = dca_;
        token = token_;
    }

    function arm(bytes calldata data) external {
        s_armed = data;
        fired = false;
    }

    function exec(bytes calldata data) external returns (bool ok, bytes memory ret) {
        (ok, ret) = address(dca).call(data);
    }

    function approve(address spender) external {
        MockReentrantStablecoin(token).approve(spender, type(uint256).max);
    }

    function onTransferFrom(address, address, uint256) external {
        _fire();
    }

    function onTransferReceived(address, uint256) external {
        _fire();
    }

    function _fire() private {
        if (s_armed.length == 0) return;
        bytes memory data = s_armed;
        delete s_armed;
        fired = true;
        (lastOk, lastReturn) = address(dca).call(data);
    }
}

/**
 * @notice Kills the six surviving removals of `nonReentrant` on DcaManager.
 * @dev The existing reentrancy tests re-enter deleteDcaSchedule and batchBuyRbtc only, so removing the guard from
 *      any other user entry point survives. Each test re-enters one entry point from the payout of a guarded
 *      withdrawToken (the hook fires while the outer call holds the lock), requires the exact OpenZeppelin
 *      reentrancy error, and then makes the same call outside the hook to show it is otherwise valid. Deployed
 *      DOC, USDRIF and USDT0 have no transfer hooks, so these guards are defence in depth; the tests pin them so a
 *      refactor cannot drop one silently.
 */
contract ZealynxMutationKillersReentrancy is ZealynxKillerSystem {
    MockReentrantStablecoin internal rtoken;
    ZealynxReentrantUser internal user;
    uint64 internal idA; // the schedule the re-entered calls act on
    uint64 internal idB; // the schedule the outer withdrawal debits

    function setUp() public {
        rtoken = new MockReentrantStablecoin();
        _deploySystem(address(rtoken));
        user = new ZealynxReentrantUser(dcaManager, address(rtoken));
        rtoken.mint(address(user), 10_000 ether);
        user.approve(address(idleHandler));
        user.approve(address(lendingHandler));
        user.approve(address(idleHighHandler));
        // 100 ether - 1: one wei of interest is then enough to fund a fourth purchase (topUpFromInterest's rule).
        idA = _createFor(100 ether - 1);
        idB = _createFor(100 ether);
        vm.warp(block.timestamp + 30 days); // accrue LayerBank interest for topUpFromInterest and the interest exits
    }

    function test_createDcaScheduleIsGuarded() public {
        _assertGuarded(
            abi.encodeCall(
                IDcaManager.createDcaSchedule,
                (address(rtoken), 100 ether, MIN_PURCHASE_AMOUNT, MIN_PURCHASE_PERIOD, LAYERBANK_INDEX)
            )
        );
    }

    function test_setPurchasePeriodIsGuarded() public {
        _assertGuarded(abi.encodeCall(IDcaManager.setPurchasePeriod, (address(rtoken), idA, 2 * MIN_PURCHASE_PERIOD)));
    }

    function test_setSchedulePausedIsGuarded() public {
        _assertGuarded(abi.encodeCall(IDcaManager.setSchedulePaused, (address(rtoken), idA, true)));
    }

    function test_withdrawTokenAndInterestIsGuarded() public {
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (address(rtoken), idA, 1 ether)));
    }

    function test_topUpFromInterestIsGuarded() public {
        _assertGuarded(abi.encodeCall(IDcaManager.topUpFromInterest, (address(rtoken), idA, 1)));
    }

    function test_withdrawAllAccumulatedInterestIsGuarded() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(rtoken);
        uint256[] memory routes = new uint256[](1);
        routes[0] = LAYERBANK_INDEX;
        _assertGuarded(abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (tokens, routes)));
    }

    function _assertGuarded(bytes memory innerCall) internal {
        user.arm(innerCall);
        rtoken.setHook(address(user), true);
        uint256 before = _balance(idB);
        user.exec(abi.encodeCall(IDcaManager.withdrawToken, (address(rtoken), idB, 1 ether)));
        assertEq(_balance(idB), before - 1 ether, "the outer guarded withdrawal completed");
        assertTrue(user.fired(), "the payout hook re-entered");
        assertFalse(user.lastOk(), "the re-entered call was refused");
        assertEq(user.lastReturn(), reentrantCall(), "refused by the reentrancy guard itself");

        // Control: outside the hook the same call succeeds, so only the guard stopped it above.
        (bool ok, bytes memory ret) = user.exec(innerCall);
        assertTrue(ok, string(ret));
    }

    function _createFor(uint256 deposit) internal returns (uint64 scheduleId) {
        (bool ok,) = user.exec(
            abi.encodeCall(
                IDcaManager.createDcaSchedule,
                (address(rtoken), deposit, MIN_PURCHASE_AMOUNT, MIN_PURCHASE_PERIOD, LAYERBANK_INDEX)
            )
        );
        require(ok, "create failed");
        uint64[] memory ids = _idsOf(address(user));
        scheduleId = ids[ids.length - 1];
    }

    function _idsOf(address owner_) internal view returns (uint64[] memory ids) {
        (ids,) = dcaManager.getDcaSchedules(owner_, token);
    }
}
