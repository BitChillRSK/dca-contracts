// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, Vm, stdError, stdStorage, StdStorage} from "forge-std/Test.sol";
import {LendingHandler} from "src/LendingHandler.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {ILendingHandler} from "src/interfaces/ILendingHandler.sol";
import {MockStablecoin} from "../mocks/MockStablecoin.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import "../Constants.sol";

/**
 * @title LendingHandlerRedeemTest
 * @notice Base-level regressions for single-user and batch lending redeems: the outer withdraw
 *         clamp, interest bounds, and the positive-share zero-payout revert.
 */
contract LendingHandlerRedeemTest is Test {
    using stdStorage for StdStorage;

    event LendingHandler__SharesRedeemed(address indexed user, uint256 underlyingAmount, uint256 sharesAmountRedeemed);
    event LendingHandler__UserSharesUpdated(address indexed user, uint256 previousShares, uint256 newShares);
    event LendingHandler__InterestWithdrawn(
        address indexed user, address indexed token, uint256 underlyingAmountWithdrawn
    );

    uint256 internal constant RATE_SCALE = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant USER_A_DEPOSIT = 100 ether;
    uint256 internal constant USER_B_DEPOSIT = 50 ether;
    uint256 internal constant OVERSTATED_REQUEST = 1000 ether;

    LendingHandlerHarness internal harness;
    MockStablecoin internal stablecoin;
    address internal userA = address(0xA11CE);
    address internal userB = address(0xB0B);

    function setUp() public {
        stablecoin = new MockStablecoin(address(this));
        // dcaManager = this, so tests can call onlyDcaManager entry points directly
        harness = new LendingHandlerHarness(address(this), address(stablecoin), RATE_SCALE);

        stablecoin.mint(userA, USER_A_DEPOSIT);
        stablecoin.mint(userB, USER_B_DEPOSIT);
        vm.prank(userA);
        stablecoin.approve(address(harness), type(uint256).max);
        vm.prank(userB);
        stablecoin.approve(address(harness), type(uint256).max);
    }

    function test_withdrawToken_overstatedRequest_clampsViaOuterClamp() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.depositToken(userB, USER_B_DEPOSIT);

        uint256 userBShares = harness.getUserShares(userB);
        uint256 userStableBefore = stablecoin.balanceOf(userA);

        vm.recordLogs();
        uint256 received = harness.withdrawToken(userA, OVERSTATED_REQUEST);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool measuredPayoutSeen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(harness)) continue;
            assertNotEq(
                logs[i].topics[0],
                keccak256("LendingHandler__WithdrawalAmountAdjusted(address,uint256,uint256)"),
                "removed clamp event was emitted"
            );
            if (logs[i].topics[0] == keccak256("TokenHandler__TokenWithdrawn(address,address,uint256)")) {
                assertEq(abi.decode(logs[i].data, (uint256)), USER_A_DEPOSIT);
                measuredPayoutSeen = true;
            }
        }
        assertTrue(measuredPayoutSeen, "measured payout event missing");

        assertEq(received, USER_A_DEPOSIT);
        assertEq(stablecoin.balanceOf(userA), userStableBefore + USER_A_DEPOSIT);
        assertEq(harness.getUserShares(userA), 0);
        assertEq(harness.getUserShares(userB), userBShares);
    }

    function test_withdrawInterest_amountNeverExceedsShareBackedMinusLocked() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setExchangeRate(2e18);

        uint256 userStableBefore = stablecoin.balanceOf(userA);
        uint256 sharesBefore = harness.getUserShares(userA);

        vm.expectEmit(true, true, true, true, address(harness));
        emit LendingHandler__InterestWithdrawn(userA, address(stablecoin), USER_A_DEPOSIT);

        harness.withdrawInterest(userA, USER_A_DEPOSIT);

        assertEq(stablecoin.balanceOf(userA), userStableBefore + USER_A_DEPOSIT);
        // Remaining shares still back exactly the locked principal at the new rate.
        assertEq(harness.getUserShares(userA) * 2e18 / RATE_SCALE, USER_A_DEPOSIT);
        assertLt(harness.getUserShares(userA), sharesBefore);
    }

    /**
     * @dev Production withdraw callers bound the amount so `ceil(amount × scale / rate) ≤ book`.
     *      Fuzzes non-round rates and overstated requests through the outer clamp; the book must
     *      never grow and the debit must equal the ceil of the capped amount.
     */
    function testFuzz_withdrawToken_debitNeverExceedsBook(uint256 shares, uint256 rate, uint256 request) public {
        rate = bound(rate, 1, type(uint128).max);
        shares = bound(shares, 0, type(uint256).max / rate);
        harness.setExchangeRate(rate);
        if (shares > 0) {
            _creditShares(userA, shares);
        }

        uint256 shareBacked = shares * rate / RATE_SCALE;
        uint256 bookBefore = harness.getUserShares(userA);
        assertEq(bookBefore, shares);

        uint256 received = harness.withdrawToken(userA, request);
        uint256 bookAfter = harness.getUserShares(userA);
        assertLe(bookAfter, bookBefore);

        uint256 capped = request > shareBacked ? shareBacked : request;
        uint256 expectedDebit = capped == 0 ? 0 : harness.stablecoinToShares(capped, rate);
        assertLe(expectedDebit, bookBefore);
        assertEq(bookBefore - bookAfter, expectedDebit);
        assertEq(received, expectedDebit == 0 ? 0 : expectedDebit * rate / RATE_SCALE);
    }

    /**
     * @dev Interest redeems at most share-backed minus locked. Same ceil bound as principal;
     *      locked spans [0, shareBacked] so the no-interest early return is covered too.
     */
    function testFuzz_withdrawInterest_debitNeverExceedsBook(uint256 shares, uint256 rate, uint256 locked) public {
        rate = bound(rate, 1, type(uint128).max);
        shares = bound(shares, 1, type(uint256).max / rate);
        harness.setExchangeRate(rate);
        _creditShares(userA, shares);

        uint256 shareBacked = shares * rate / RATE_SCALE;
        locked = bound(locked, 0, shareBacked);

        uint256 bookBefore = harness.getUserShares(userA);
        uint256 userStableBefore = stablecoin.balanceOf(userA);
        harness.withdrawInterest(userA, locked);
        uint256 bookAfter = harness.getUserShares(userA);
        assertLe(bookAfter, bookBefore);

        if (shareBacked <= locked) {
            assertEq(bookAfter, bookBefore);
            assertEq(stablecoin.balanceOf(userA), userStableBefore);
            return;
        }

        uint256 interest = shareBacked - locked;
        uint256 expectedDebit = harness.stablecoinToShares(interest, rate);
        assertLe(expectedDebit, bookBefore);
        assertEq(bookBefore - bookAfter, expectedDebit);
        assertEq(stablecoin.balanceOf(userA), userStableBefore + expectedDebit * rate / RATE_SCALE);
    }

    function test_withdrawToken_zeroAmountIsANoOp() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        uint256 sharesBefore = harness.getUserShares(userA);
        uint256 protocolSharesBefore = harness.protocolShares();
        uint256 userStableBefore = stablecoin.balanceOf(userA);

        vm.recordLogs();
        uint256 received = harness.withdrawToken(userA, 0);

        assertEq(received, 0);
        assertEq(harness.protocolRedeemCalls(), 0);
        assertEq(harness.getUserShares(userA), sharesBefore);
        assertEq(harness.protocolShares(), protocolSharesBefore);
        assertEq(stablecoin.balanceOf(userA), userStableBefore);
        _assertNoShareMutationEvents();
    }

    function test_deposit_emitsUserSharesUpdatedWithMeasuredMint() public {
        uint256 previousShares = harness.getUserShares(userA);
        uint256 protocolSharesBefore = harness.protocolShares();
        uint256 expectedShares = _stablecoinToSharesUp(USER_A_DEPOSIT, RATE_SCALE);

        vm.recordLogs();
        harness.depositToken(userA, USER_A_DEPOSIT);

        uint256 credited = harness.getUserShares(userA) - previousShares;
        uint256 measuredExternal = harness.protocolShares() - protocolSharesBefore;
        assertEq(credited, measuredExternal, "credited shares must equal measured external delta");
        assertEq(credited, expectedShares);
        _assertLastUserSharesUpdated(userA, previousShares, expectedShares);
    }

    function test_withdrawToken_emitsUserSharesUpdated() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        uint256 previousShares = harness.getUserShares(userA);
        uint256 redeemAmount = 40 ether;
        uint256 sharesToRedeem = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);

        vm.recordLogs();
        uint256 received = harness.withdrawToken(userA, redeemAmount);

        assertEq(received, redeemAmount);
        assertEq(harness.getUserShares(userA), previousShares - sharesToRedeem);
        _assertLastUserSharesUpdated(userA, previousShares, previousShares - sharesToRedeem);
    }

    function test_batchRetrieve_repeatedUserEmitsSequentialTransitions() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        uint256 start = harness.getUserShares(userA);
        uint256 firstDebit = 10 ether;
        uint256 secondDebit = 20 ether;
        uint256 firstShares = _stablecoinToSharesUp(firstDebit, RATE_SCALE);
        uint256 secondShares = _stablecoinToSharesUp(secondDebit, RATE_SCALE);

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userA;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = firstDebit;
        amounts[1] = secondDebit;

        vm.recordLogs();
        harness.batchRetrieveStablecoin(users, amounts);

        _assertSequentialShareDebits(start, firstShares, secondShares);
        assertEq(harness.getUserShares(userA), start - firstShares - secondShares);
    }

    function test_batchRetrieve_doesNotEmitSharesRedeemed() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.depositToken(userB, USER_B_DEPOSIT);

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10 ether;
        amounts[1] = 20 ether;

        vm.recordLogs();
        uint256 received = harness.batchRetrieveStablecoin(users, amounts);
        assertGt(received, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sharesRedeemedTopic = LendingHandler__SharesRedeemed.selector;
        bytes32 batchTopic = ILendingHandler.LendingHandler__SharesRedeemedBatch.selector;
        bool sawBatch;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sharesRedeemedTopic, "SharesRedeemed must not fire on batch");
            if (logs[i].topics[0] == batchTopic) {
                sawBatch = true;
                (uint256 underlyingAmount, uint256 sharesAmountRedeemed) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(underlyingAmount, received);
                assertEq(
                    sharesAmountRedeemed,
                    _stablecoinToSharesUp(amounts[0], RATE_SCALE) + _stablecoinToSharesUp(amounts[1], RATE_SCALE)
                );
            }
        }
        assertTrue(sawBatch, "SharesRedeemedBatch required");
    }

    function test_batchRetrieve_debitsEqualProtocolBurn() public {
        // Non-round rate so aggregate-then-pro-rata ceilings would have left orphan shares.
        uint256 rate = 1_000_123_456_789_012_345;
        harness.setExchangeRate(rate);
        _fundAndDeposit(userA, 100 ether);
        _fundAndDeposit(userB, 80 ether);

        uint256 sharesABefore = harness.getUserShares(userA);
        uint256 sharesBBefore = harness.getUserShares(userB);
        uint256 protocolBefore = harness.protocolShares();

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 25 ether + 1;
        amounts[1] = 40 ether + 7;

        uint256 expectedBurn = _stablecoinToSharesUp(amounts[0], rate) + _stablecoinToSharesUp(amounts[1], rate);
        uint256 received = harness.batchRetrieveStablecoin(users, amounts);

        assertEq(sharesABefore - harness.getUserShares(userA), _stablecoinToSharesUp(amounts[0], rate));
        assertEq(sharesBBefore - harness.getUserShares(userB), _stablecoinToSharesUp(amounts[1], rate));
        assertEq(protocolBefore - harness.protocolShares(), expectedBurn);
        assertEq(received, expectedBurn * rate / RATE_SCALE);
        assertGt(received, 0);
    }

    function test_batchRetrieve_repeatedBuyerDebitsExactRowSum() public {
        uint256 rate = 1_000_123_456_789_012_345;
        harness.setExchangeRate(rate);
        _fundAndDeposit(userA, 200 ether);

        uint256 start = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();
        uint256 rowAmount = 33 ether + 1;
        uint256 rowShares = _stablecoinToSharesUp(rowAmount, rate);

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userA;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = rowAmount;
        amounts[1] = rowAmount;

        harness.batchRetrieveStablecoin(users, amounts);

        assertEq(harness.getUserShares(userA), start - rowShares * 2);
        assertEq(protocolBefore - harness.protocolShares(), rowShares * 2);
    }

    function test_batchRetrieve_shortRowUsesItsRemainingShares() public {
        harness.depositToken(userA, 10 ether);
        harness.depositToken(userB, USER_B_DEPOSIT);
        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 25 ether;
        amounts[1] = 10 ether;
        (uint256 received, uint256[] memory weights) = harness.batchRetrieveStablecoinWithWeights(users, amounts);
        assertEq(received, 20 ether);
        assertEq(weights[0], 10 ether);
        assertEq(weights[1], 10 ether);
        assertEq(harness.getUserShares(userA), 0);
        assertEq(harness.getUserShares(userB), USER_B_DEPOSIT - 10 ether);
        assertEq(harness.protocolShares(), harness.getUserShares(userB));
        assertEq(harness.protocolRedeemCalls(), 1);
    }

    function test_batchRetrieve_zeroShareBuyerRollsBackEarlierRow() public {
        _assertEmptyRowRollback(false);
    }

    function test_batchRetrieve_repeatedBuyerEmptySecondRowRollsBack() public {
        _assertEmptyRowRollback(true);
    }

    function _assertEmptyRowRollback(bool repeated) private {
        harness.depositToken(userA, 10 ether);
        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = repeated ? userA : userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10 ether;
        amounts[1] = 25 ether;
        uint256 cashBefore = stablecoin.balanceOf(address(harness));
        vm.expectRevert(
            abi.encodeWithSelector(ILendingHandler.LendingHandler__ZeroShareValue.selector, users[1], 25 ether, 0)
        );
        harness.batchRetrieveStablecoin(users, amounts);
        assertEq(harness.getUserShares(userA), 10 ether);
        assertEq(harness.getUserShares(userB), 0);
        assertEq(harness.protocolShares(), 10 ether);
        assertEq(harness.protocolRedeemCalls(), 0);
        assertEq(stablecoin.balanceOf(address(harness)), cashBefore);
    }

    /// @dev A row its buyer's shares cover exactly keeps its nominal weight, even when those shares are worth more.
    function testFuzz_batchRetrieve_exactlyCoveredRowKeepsNominalWeight(uint256 rate, uint256 amount) public {
        rate = bound(rate, RATE_SCALE, 3 * RATE_SCALE);
        amount = bound(amount, 1 ether, 100 ether);
        harness.setExchangeRate(rate);
        _fundAndDeposit(userA, amount);
        assertEq(harness.getUserShares(userA), _stablecoinToSharesUp(amount, rate), "deposit mints the row's ceiling");
        address[] memory users = new address[](1);
        users[0] = userA;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        (, uint256[] memory weights) = harness.batchRetrieveStablecoinWithWeights(users, amounts);
        assertEq(weights[0], amount);
        assertEq(harness.getUserShares(userA), 0);
    }

    function testFuzz_batchRetrieve_reducedWeightEqualsDebitedShareValue(uint256 rate, uint256 deposit, uint256 extra)
        public
    {
        rate = bound(rate, RATE_SCALE, 3 * RATE_SCALE);
        deposit = bound(deposit, 1 ether, 100 ether);
        extra = bound(extra, 1, 100 ether);
        harness.setExchangeRate(rate);
        _fundAndDeposit(userA, deposit);
        uint256 shares = harness.getUserShares(userA);
        uint256 value = shares * rate / RATE_SCALE;
        address[] memory users = new address[](1);
        users[0] = userA;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = value + extra;
        (uint256 received, uint256[] memory weights) = harness.batchRetrieveStablecoinWithWeights(users, amounts);
        assertEq(weights[0], value);
        assertLt(weights[0], amounts[0]);
        assertEq(received, value);
        assertEq(harness.getUserShares(userA), 0);
        assertEq(harness.protocolShares(), 0);
    }

    function test_batchRetrieve_positiveSharesWithZeroValueReverts() public {
        harness.depositToken(userA, 1);
        harness.setExchangeRate(1);
        address[] memory users = new address[](1);
        users[0] = userA;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1;
        vm.expectRevert(
            abi.encodeWithSelector(ILendingHandler.LendingHandler__ZeroShareValue.selector, userA, RATE_SCALE, 1)
        );
        harness.batchRetrieveStablecoin(users, amounts);
        assertEq(harness.getUserShares(userA), 1);
        assertEq(harness.protocolShares(), 1);
        assertEq(harness.protocolRedeemCalls(), 0);
    }

    function _fundAndDeposit(address user, uint256 amount) private {
        stablecoin.mint(user, amount);
        vm.prank(user);
        stablecoin.approve(address(harness), amount);
        harness.depositToken(user, amount);
    }

    function test_replayUserSharesUpdatedReconstructsBalances() public {
        vm.recordLogs();
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.depositToken(userB, USER_B_DEPOSIT);
        harness.withdrawToken(userA, 25 ether);

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10 ether;
        amounts[1] = 15 ether;
        harness.batchRetrieveStablecoin(users, amounts);

        (uint256 replayedA, uint256 replayedB) = _replayUserShares(userA, userB);
        assertEq(replayedA, harness.getUserShares(userA));
        assertEq(replayedB, harness.getUserShares(userB));
        assertGt(replayedA, 0);
        assertGt(replayedB, 0);
    }

    function _stablecoinToSharesUp(uint256 amount, uint256 rate) private pure returns (uint256) {
        return (amount * RATE_SCALE + rate - 1) / rate;
    }

    function _assertNoShareMutationEvents() private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sharesRedeemedTopic = LendingHandler__SharesRedeemed.selector;
        bytes32 sharesUpdatedTopic = LendingHandler__UserSharesUpdated.selector;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sharesRedeemedTopic, "SharesRedeemed emitted on a zero-share no-op");
            assertTrue(logs[i].topics[0] != sharesUpdatedTopic, "UserSharesUpdated emitted on a zero-share no-op");
        }
    }

    function _replayUserShares(address a, address b) private returns (uint256 sharesA, uint256 sharesB) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = LendingHandler__UserSharesUpdated.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != sig) continue;
            address user = address(uint160(uint256(logs[i].topics[1])));
            (, uint256 newShares) = abi.decode(logs[i].data, (uint256, uint256));
            if (user == a) sharesA = newShares;
            else if (user == b) sharesB = newShares;
        }
    }

    function _assertSequentialShareDebits(uint256 start, uint256 firstDebit, uint256 secondDebit) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = LendingHandler__UserSharesUpdated.selector;
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != sig) continue;
            address user = address(uint160(uint256(logs[i].topics[1])));
            (uint256 prev, uint256 next) = abi.decode(logs[i].data, (uint256, uint256));
            assertEq(user, userA);
            if (seen == 0) {
                assertEq(prev, start);
                assertEq(next, start - firstDebit);
            } else {
                assertEq(prev, start - firstDebit);
                assertEq(next, start - firstDebit - secondDebit);
            }
            seen++;
        }
        assertEq(seen, 2, "repeated buyer must emit one UserSharesUpdated per debit");
    }

    function _assertLastUserSharesUpdated(address expectedUser, uint256 previousShares, uint256 newShares) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = LendingHandler__UserSharesUpdated.selector;
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != sig) continue;
            address user = address(uint160(uint256(logs[i].topics[1])));
            (uint256 prev, uint256 next) = abi.decode(logs[i].data, (uint256, uint256));
            assertEq(user, expectedUser);
            assertEq(prev, previousShares);
            assertEq(next, newShares);
            found = true;
        }
        assertTrue(found, "LendingHandler__UserSharesUpdated not emitted");
    }

    function test_withdrawToken_dustReportsRedeemedSharesAndRollsBack() public {
        // Positive share burn that pays nothing: deposit at 1:1, then refuse payout.
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setPayOut(false);

        uint256 bookBefore = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();
        uint256 redeemAmount = 40 ether;
        uint256 expectedShares = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);

        vm.expectRevert(
            abi.encodeWithSelector(ILendingHandler.LendingHandler__ZeroStablecoinReceived.selector, expectedShares)
        );
        harness.withdrawToken(userA, redeemAmount);

        assertEq(harness.getUserShares(userA), bookBefore);
        assertEq(harness.protocolShares(), protocolBefore);
    }

    function test_batchRetrieve_zeroPayoutReportsExactShareSumAndRollsBack() public {
        uint256 rate = 2e18;
        harness.setExchangeRate(rate);
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.depositToken(userB, USER_B_DEPOSIT);
        harness.setPayOut(false);

        uint256 sharesABefore = harness.getUserShares(userA);
        uint256 sharesBBefore = harness.getUserShares(userB);
        uint256 protocolBefore = harness.protocolShares();

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 11 ether + 1;
        amounts[1] = 17 ether + 3;

        uint256 expectedShares = _stablecoinToSharesUp(amounts[0], rate) + _stablecoinToSharesUp(amounts[1], rate);
        assertTrue(expectedShares != amounts[0] + amounts[1], "test must separate share and stablecoin units");

        vm.expectRevert(
            abi.encodeWithSelector(ILendingHandler.LendingHandler__ZeroStablecoinReceived.selector, expectedShares)
        );
        harness.batchRetrieveStablecoin(users, amounts);

        assertEq(harness.getUserShares(userA), sharesABefore);
        assertEq(harness.getUserShares(userB), sharesBBefore);
        assertEq(harness.protocolShares(), protocolBefore);
    }

    function test_exchangeRate_defaultsToViewExchangeRate() public {
        uint256 viewRate = 2e18;
        harness.setExchangeRate(viewRate);
        harness.depositToken(userA, USER_A_DEPOSIT);

        uint256 expectedShares = _stablecoinToSharesUp(USER_A_DEPOSIT, viewRate);
        assertEq(harness.getUserShares(userA), expectedShares);
        assertEq(harness.getAccruedInterest(userA, USER_A_DEPOSIT), 0);
    }

    function test_withdrawToken_exactShareConsumptionMatchesExternalDelta() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        uint256 bookBefore = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();
        uint256 redeemAmount = 40 ether;
        uint256 expectedDebit = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);

        uint256 received = harness.withdrawToken(userA, redeemAmount);

        assertEq(received, redeemAmount);
        assertEq(bookBefore - harness.getUserShares(userA), expectedDebit);
        assertEq(protocolBefore - harness.protocolShares(), expectedDebit);
    }

    function test_withdrawToken_partialShareBurnWithPositiveCashRevertsAndRollsBack() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setBurnBps(5_000);

        uint256 bookBefore = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();
        uint256 stableBefore = stablecoin.balanceOf(address(harness));
        uint256 userStableBefore = stablecoin.balanceOf(userA);
        uint256 redeemAmount = 40 ether;
        uint256 intended = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);
        uint256 afterPartial = protocolBefore - intended / 2;

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingHandler.LendingHandler__ShareConsumptionMismatch.selector,
                intended,
                protocolBefore,
                afterPartial
            )
        );
        harness.withdrawToken(userA, redeemAmount);

        assertEq(harness.getUserShares(userA), bookBefore);
        assertEq(harness.protocolShares(), protocolBefore);
        assertEq(stablecoin.balanceOf(address(harness)), stableBefore);
        assertEq(stablecoin.balanceOf(userA), userStableBefore);
    }

    function test_batchRetrieve_partialShareBurnRevertsAndRollsBack() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.depositToken(userB, USER_B_DEPOSIT);
        harness.setBurnBps(5_000);

        uint256 sharesA = harness.getUserShares(userA);
        uint256 sharesB = harness.getUserShares(userB);
        uint256 protocolBefore = harness.protocolShares();

        address[] memory users = new address[](2);
        users[0] = userA;
        users[1] = userB;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 10 ether;
        amounts[1] = 15 ether;

        uint256 intended = _stablecoinToSharesUp(amounts[0], RATE_SCALE) + _stablecoinToSharesUp(amounts[1], RATE_SCALE);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingHandler.LendingHandler__ShareConsumptionMismatch.selector,
                intended,
                protocolBefore,
                protocolBefore - intended / 2
            )
        );
        harness.batchRetrieveStablecoin(users, amounts);

        assertEq(harness.getUserShares(userA), sharesA);
        assertEq(harness.getUserShares(userB), sharesB);
        assertEq(harness.protocolShares(), protocolBefore);
    }

    function test_withdrawToken_liquidityShortageRevertsUnchanged() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setRevertOnRedeem(true);

        uint256 bookBefore = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();

        vm.expectRevert(bytes("Harness: insufficient liquidity"));
        harness.withdrawToken(userA, 40 ether);

        assertEq(harness.getUserShares(userA), bookBefore);
        assertEq(harness.protocolShares(), protocolBefore);
        assertEq(harness.protocolRedeemCalls(), 0);
    }

    function test_withdrawToken_overBurnHitsNamedMismatch() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setOverBurn(true);

        uint256 protocolBefore = harness.protocolShares();
        uint256 redeemAmount = 40 ether;
        uint256 intended = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingHandler.LendingHandler__ShareConsumptionMismatch.selector,
                intended,
                protocolBefore,
                protocolBefore - (intended + 1)
            )
        );
        harness.withdrawToken(userA, redeemAmount);

        assertEq(harness.protocolShares(), protocolBefore);
    }

    function test_withdrawToken_increasingReceiptBalanceHitsNamedMismatch() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        harness.setIncreaseBalanceOnRedeem(true);

        uint256 protocolBefore = harness.protocolShares();
        uint256 redeemAmount = 40 ether;
        uint256 intended = _stablecoinToSharesUp(redeemAmount, RATE_SCALE);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingHandler.LendingHandler__ShareConsumptionMismatch.selector,
                intended,
                protocolBefore,
                protocolBefore + 1
            )
        );
        harness.withdrawToken(userA, redeemAmount);

        assertEq(harness.protocolShares(), protocolBefore);
    }

    function test_withdrawInterest_partialShareBurnRevertsAndRollsBack() public {
        harness.depositToken(userA, USER_A_DEPOSIT);
        // Accrue interest by raising the rate so share-backed value exceeds locked principal.
        harness.setExchangeRate(2e18);
        harness.setBurnBps(5_000);

        uint256 bookBefore = harness.getUserShares(userA);
        uint256 protocolBefore = harness.protocolShares();
        uint256 userStableBefore = stablecoin.balanceOf(userA);

        vm.expectRevert();
        harness.withdrawInterest(userA, USER_A_DEPOSIT);

        assertEq(harness.getUserShares(userA), bookBefore);
        assertEq(harness.protocolShares(), protocolBefore);
        assertEq(stablecoin.balanceOf(userA), userStableBefore);
    }

    /// @dev Gas snapshot for the PR body: 1 / 10 / 200 row batchRetrieve under the harness.
    ///      Warm one call first so cold-storage startup does not dominate the short measurements
    ///      (after dropping per-row `SharesRedeemed`, a cold 1-row call can exceed a warm 10-row).
    /**
     * @dev R96: the share conversion is a checked `ceilDiv`. Wherever `amount * scale` fits in 256 bits
     *      it equals OpenZeppelin's rounded `mulDiv`, at the 1e18 scale (Sovryn, Tropykus) and at RAY
     *      (LayerBank). Every caller stays inside that domain: a `uint96` purchase row, or an amount
     *      already bounded by `_sharesToStablecoin(shares, rate) = shares * rate / scale`.
     */
    function testFuzz_stablecoinToShares_equalsRoundedMulDivWhereverTheProductFits(
        uint256 amount,
        uint256 rate,
        bool ray
    ) public {
        uint256 scale = ray ? RAY : RATE_SCALE;
        amount = bound(amount, 0, type(uint256).max / scale);
        rate = bound(rate, 1, type(uint256).max);
        LendingHandlerHarness h = ray ? new LendingHandlerHarness(address(this), address(stablecoin), RAY) : harness;

        assertEq(h.stablecoinToShares(amount, rate), Math.mulDiv(amount, scale, rate, Math.Rounding.Ceil));
    }

    /// @dev Outside that domain the checked product reverts instead of wrapping.
    function test_stablecoinToShares_productOverflowReverts() public {
        uint256 overflowing = type(uint256).max / RATE_SCALE + 1;
        vm.expectRevert(stdError.arithmeticError);
        harness.stablecoinToShares(overflowing, RATE_SCALE);
    }

    /// @dev A zero rate panics exactly as the rounded `mulDiv` did.
    function test_stablecoinToShares_zeroRateReverts() public {
        vm.expectRevert(stdError.divisionError);
        harness.stablecoinToShares(1 ether, 0);
    }

    function test_gas_batchRetrieve_rowCounts() public {
        _fundAndDeposit(userA, 10_000 ether);
        uint256 rowAmount = 1 ether;
        _batchRows(1, rowAmount);

        uint256 g1 = gasleft();
        _batchRows(1, rowAmount);
        uint256 gas1 = g1 - gasleft();

        uint256 g10 = gasleft();
        _batchRows(10, rowAmount);
        uint256 gas10 = g10 - gasleft();

        uint256 g200 = gasleft();
        _batchRows(200, rowAmount);
        uint256 gas200 = g200 - gasleft();

        // Keep the snapshot observable in `-vv` without asserting absolute numbers (profile-sensitive).
        emit log_named_uint("batchRetrieve gas rows=1", gas1);
        emit log_named_uint("batchRetrieve gas rows=10", gas10);
        emit log_named_uint("batchRetrieve gas rows=200", gas200);
        assertGt(gas10, gas1);
        assertGt(gas200, gas10);
    }

    function _batchRows(uint256 n, uint256 rowAmount) private {
        address[] memory users = new address[](n);
        uint256[] memory amounts = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            users[i] = userA;
            amounts[i] = rowAmount;
        }
        harness.batchRetrieveStablecoin(users, amounts);
    }

    /**
     * @dev Seed virtual books through the public getter slot: `s_shares` is private on the base.
     *      Also bump the harness's protocol-side share count so redeems have something to burn.
     */
    function _creditShares(address user, uint256 shares) private {
        uint256 previous = harness.getUserShares(user);
        stdstore.target(address(harness))
            .sig(harness.getUserShares.selector)
            .with_key(user)
            .checked_write(previous + shares);
        harness.addProtocolShares(shares);
    }
}

/**
 * @notice Minimal LendingHandler: 1:1 mint at the current rate, optional silent-zero redeem.
 * @dev `dcaManager` is the test contract. Protocol shares live on this mock so a reverted redeem
 *      can be shown to leave both the book and the protocol-side count unchanged.
 */
contract LendingHandlerHarness is LendingHandler {
    using SafeERC20 for IERC20;

    uint256 public exchangeRate = 1e18;
    bool public payOut = true;
    uint256 public protocolRedeemCalls;
    uint256 public protocolShares;
    /// @notice BPS of `sharesAmount` actually burned. BPS_DENOMINATOR = full. Positive cash still paid for the fraction.
    uint256 public burnBps = BPS_DENOMINATOR;
    bool public overBurn;
    bool public increaseBalanceOnRedeem;
    bool public revertOnRedeem;

    constructor(address dcaManager, address stablecoin, uint256 exchangeRateDecimals)
        LendingHandler(dcaManager, stablecoin, exchangeRateDecimals)
    {}

    function setExchangeRate(uint256 rate) external {
        exchangeRate = rate;
    }

    function setPayOut(bool shouldPay) external {
        payOut = shouldPay;
    }

    function setBurnBps(uint256 bps) external {
        burnBps = bps;
    }

    function setOverBurn(bool enabled) external {
        overBurn = enabled;
    }

    function setIncreaseBalanceOnRedeem(bool enabled) external {
        increaseBalanceOnRedeem = enabled;
    }

    function setRevertOnRedeem(bool enabled) external {
        revertOnRedeem = enabled;
    }

    function addProtocolShares(uint256 shares) external {
        protocolShares += shares;
    }

    function stablecoinToShares(uint256 stablecoinAmount, uint256 rate) external view returns (uint256) {
        return _stablecoinToShares(stablecoinAmount, rate);
    }

    function batchRetrieveStablecoin(address[] calldata users, uint256[] calldata purchaseAmounts)
        external
        returns (uint256)
    {
        return _batchRetrieveStablecoin(users, purchaseAmounts);
    }

    function batchRetrieveStablecoinWithWeights(address[] calldata users, uint256[] memory amounts)
        external
        returns (uint256 received, uint256[] memory weights)
    {
        received = _batchRetrieveStablecoin(users, amounts);
        return (received, amounts);
    }

    function _viewExchangeRate() internal view override returns (uint256) {
        return exchangeRate;
    }

    function _lendingSpender() internal view override returns (address) {
        return address(this);
    }

    function _receiptSharesBalance() internal view override returns (uint256) {
        return protocolShares;
    }

    function _protocolDeposit(uint256 stablecoinAmount) internal override {
        protocolShares += _stablecoinToShares(stablecoinAmount, exchangeRate);
        i_stablecoin.safeTransfer(address(1), stablecoinAmount);
    }

    function _protocolRedeem(uint256 sharesAmount, uint256 rate) internal override {
        if (revertOnRedeem) revert("Harness: insufficient liquidity");
        protocolRedeemCalls++;

        uint256 toBurn = sharesAmount;
        if (increaseBalanceOnRedeem) {
            protocolShares += 1;
            toBurn = 0;
        } else if (overBurn) {
            toBurn = sharesAmount + 1;
        } else if (burnBps < BPS_DENOMINATOR) {
            toBurn = sharesAmount * burnBps / BPS_DENOMINATOR;
        }
        if (toBurn > 0) {
            protocolShares -= toBurn;
        }

        if (!payOut) return;
        uint256 amount = toBurn > 0 ? _sharesToStablecoin(toBurn, rate) : _sharesToStablecoin(sharesAmount, rate);
        if (amount > 0) {
            MockStablecoin(address(i_stablecoin)).mint(address(this), amount);
        }
    }

    /// @dev Protocol shares leave by `burnBps`, so a short transfer can be modelled like a partial burn.
    function _protocolTransferShares(address, uint256 sharesAmount) internal override {
        protocolShares -= sharesAmount * burnBps / BPS_DENOMINATOR;
    }

    function _receiptToken() internal view override returns (address) {
        return address(this);
    }
}
