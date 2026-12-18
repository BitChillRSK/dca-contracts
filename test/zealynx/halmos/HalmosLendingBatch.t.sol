// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {LendingHarness} from "./HalmosHarnesses.sol";
import {HMockToken, HMockAToken, HMockPool} from "./HalmosMocks.sol";

/// @notice P1 (stateful): production `_batchRetrieveStablecoin` (LendingHandler.sol:188-224) and the real
///         LayerBank redeem sizing (`_protocolRedeem` -> `_underlyingForExactScaledBurn`) against a half-up
///         burning pool double. Users A, B are buyers; C is a bystander. Books == receipt shares at start.
///         Shares are written with vm.store into `s_shares` (slot 0, checked by `forge inspect`).
contract HalmosLendingBatchTest is Test {
    uint256 internal constant RAY = 1e27;
    address internal constant MANAGER = address(0xD1);
    address internal constant A = address(0xA1);
    address internal constant B = address(0xB1);
    address internal constant C = address(0xC1);

    LendingHarness internal h;
    HMockToken internal token;
    HMockAToken internal aToken;
    HMockPool internal pool;

    function setUp() public {
        token = new HMockToken(18);
        aToken = new HMockAToken(address(token));
        pool = new HMockPool(token, aToken);
        aToken.setPool(address(pool));
        h = new LendingHarness(MANAGER, address(token), address(aToken));
    }

    function _seed(address u, uint256 s) internal {
        vm.store(address(h), keccak256(abi.encode(u, uint256(0))), bytes32(s));
    }

    /// @dev Index selector: k picks one concrete index per path, or the symbolic index if k >= 7.
    function _index(uint8 k, uint256 rSym) internal pure returns (uint256 r) {
        if (k == 0) r = RAY;
        else if (k == 1) r = RAY + 1;
        else if (k == 2) r = 1_018_000_000_000_000_000_000_000_000; // ~ live LayerBank index (VF-04)
        else if (k == 3) r = 1_500_000_000_000_000_000_000_000_001;
        else if (k == 4) r = 2 * RAY - 1;
        else if (k == 5) r = 2 * RAY;
        else if (k == 6) r = 7 * RAY + 3;
        else r = rSym;
    }

    function _setup(uint256 r, uint256 sA, uint256 sB, uint256 sC) internal {
        vm.assume(r >= RAY && r < 2 ** 100);
        vm.assume(sA < 2 ** 120 && sB < 2 ** 120 && sC < 2 ** 120);
        pool.setIndex(r);
        _seed(A, sA);
        _seed(B, sB);
        _seed(C, sC);
        aToken.setScaled(address(h), sA + sB + sC);
    }

    /// Two distinct buyers. Clamp never touches another user's shares, never returns more than the
    /// user's share value, every weight is cash-backed, books stay equal to receipt shares.
    function _p1g(uint8 k, uint256 rSym, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) internal {
        uint256 r = _index(k, rSym);
        _setup(r, sA, sB, sC);
        vm.assume(a0 > 0 && a1 > 0);
        address[] memory users = new address[](2);
        users[0] = A;
        users[1] = B;
        uint256[] memory amts = new uint256[](2);
        amts[0] = a0;
        amts[1] = a1;
        (uint256 ret, uint256[] memory w) = h.batchRetrieve(users, amts);

        uint256 eA = h.getUserShares(A);
        uint256 eB = h.getUserShares(B);
        assert(eA <= sA && eB <= sB); // no wrap, no credit
        assert(h.getUserShares(C) == sC); // bystander untouched
        assert(aToken.scaledBalanceOf(address(h)) == eA + eB + sC); // books == receipts
        assert(w[0] <= a0 && w[1] <= a1); // clamp only lowers a weight
        assert(w[0] <= h.toStable(sA - eA, r)); // weight <= value of the shares this row burned
        assert(w[1] <= h.toStable(sB - eB, r));
        assert(w[0] <= h.toStable(sA, r) && w[1] <= h.toStable(sB, r)); // <= value the user held
        assert(ret >= w[0] + w[1]); // every weight is funded by cash received
        assert((ret - w[0] - w[1]) * RAY < 2 * r + RAY); // residue < one share value per row (+1)
    }

    /// Repeated buyer (A, B, A): A's two rows together never debit more than A held and never weigh
    /// more than A's share value; B and C are unaffected by A's clamp.
    function _p1h(uint8 k, uint256 rSym, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) internal {
        uint256 r = _index(k, rSym);
        _setup(r, sA, sB, sC);
        vm.assume(a0 > 0 && a1 > 0 && a2 > 0);
        address[] memory users = new address[](3);
        users[0] = A;
        users[1] = B;
        users[2] = A;
        uint256[] memory amts = new uint256[](3);
        amts[0] = a0;
        amts[1] = a1;
        amts[2] = a2;
        (uint256 ret, uint256[] memory w) = h.batchRetrieve(users, amts);

        uint256 eA = h.getUserShares(A);
        uint256 eB = h.getUserShares(B);
        assert(eA <= sA && eB <= sB);
        assert(h.getUserShares(C) == sC);
        assert(aToken.scaledBalanceOf(address(h)) == eA + eB + sC);
        assert(w[0] <= a0 && w[1] <= a1 && w[2] <= a2);
        assert(w[0] + w[2] <= h.toStable(sA - eA, r)); // A's rows funded only by A's burned shares
        assert(w[1] <= h.toStable(sB - eB, r));
        assert(ret >= w[0] + w[1] + w[2]);
    }

    /// P1k (liveness of the exact-burn sizing, LayerBankHandler.sol:92-130): for every share count s >= 1 and
    /// index r >= RAY, the production redeem sizing makes a half-up pool burn exactly s shares, so
    /// `_measuredProtocolRedeem`'s equality check can never fail on a healthy pool. Reverts are asserted
    /// against (halmos would otherwise drop a reverting path silently).
    function _p1k(uint8 k, uint256 rSym, uint256 s) internal {
        uint256 r = _index(k, rSym);
        vm.assume(r >= RAY && r < 2 ** 100);
        vm.assume(s > 0 && s < 2 ** 120);
        pool.setIndex(r);
        aToken.setScaled(address(h), s + 1); // one spare share so an over-burn shows instead of reverting
        try h.protocolRedeem(s, r) {
            assert(aToken.scaledBalanceOf(address(h)) == 1);
            assert(token.balanceOf(address(h)) == pool.lastWithdrawAmount());
            assert(pool.lastWithdrawAmount() <= h.toStable(s, r) + 1);
        } catch {
            assert(false);
        }
    }

    /// P1j (share exit, LendingHandler.sol:68-85 + LayerBankHandler.sol:108-110): the exiting user receives
    /// s or s-1 scaled shares, ends with a zero book, nobody else's book or receipts change, and the
    /// handler's receipts still cover every remaining book. Never reverts for s >= 1.
    function _p1j(uint8 k, uint256 rSym, uint256 sA, uint256 sC) internal {
        uint256 r = _index(k, rSym);
        _setup(r, sA, 0, sC);
        vm.assume(sA > 0);
        vm.prank(MANAGER);
        try h.withdrawShares(A) returns (uint256 moved) {
            assert(moved == sA || moved + 1 == sA);
            assert(aToken.scaledBalanceOf(A) == moved);
            assert(h.getUserShares(A) == 0);
            assert(h.getUserShares(C) == sC);
            assert(aToken.scaledBalanceOf(address(h)) >= sC);
            assert(aToken.scaledBalanceOf(address(h)) == sA + sC - moved);
        } catch {
            assert(false);
        }
    }

    /// Single-row withdrawal path (LendingHandler._withdrawToken): payout <= value of the user's shares,
    /// debit <= user's shares, bystander untouched; an unclamped request is paid at least in full.
    function _p1i(uint8 k, uint256 rSym, uint256 sA, uint256 sC, uint128 amount) internal {
        uint256 r = _index(k, rSym);
        _setup(r, sA, 0, sC);
        vm.assume(amount > 0);
        uint256 valueBefore = h.toStable(sA, r);
        uint256 balBefore = token.balanceOf(A);
        vm.prank(MANAGER);
        uint256 paid = h.withdrawToken(A, amount);
        uint256 eA = h.getUserShares(A);
        assert(paid == token.balanceOf(A) - balBefore);
        assert(eA <= sA);
        assert(h.getUserShares(C) == sC);
        assert(aToken.scaledBalanceOf(address(h)) == eA + sC);
        assert(paid <= h.toStable(sA - eA, r) + 1); // LayerBank exact-burn sizing may add 1 wei (KANN-I-04)
        if (amount <= valueBefore) assert(paid >= amount);
        else assert(paid <= valueBefore + 1);
    }

    // ---- entry points: *_idx = seven concrete indices (k < 7); *_any = symbolic RAY <= r < 2^100.
    function check_P1g_idx(uint8 k, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) public {
        vm.assume(k < 7);
        _p1g(k, 0, sA, sB, sC, a0, a1);
    }

    function check_P1g_any(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) public {
        _p1g(7, r, sA, sB, sC, a0, a1);
    }

    function check_P1h_idx(uint8 k, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) public {
        vm.assume(k < 7);
        _p1h(k, 0, sA, sB, sC, a0, a1, a2);
    }

    function check_P1h_any(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) public {
        _p1h(7, r, sA, sB, sC, a0, a1, a2);
    }

    function check_P1i_idx(uint8 k, uint256 sA, uint256 sC, uint128 amount) public {
        vm.assume(k < 7);
        _p1i(k, 0, sA, sC, amount);
    }

    function check_P1i_any(uint256 r, uint256 sA, uint256 sC, uint128 amount) public {
        _p1i(7, r, sA, sC, amount);
    }

    function check_P1j_idx(uint8 k, uint256 sA, uint256 sC) public {
        vm.assume(k < 7);
        _p1j(k, 0, sA, sC);
    }

    function check_P1j_any(uint256 r, uint256 sA, uint256 sC) public {
        _p1j(7, r, sA, sC);
    }

    function check_P1k_idx(uint8 k, uint256 s) public {
        vm.assume(k < 7);
        _p1k(k, 0, s);
    }

    function check_P1k_any(uint256 r, uint256 s) public {
        _p1k(7, r, s);
    }

    // ---- P1 spec checks (any index RAY <= r < 2^100, all share balances < 2^120, amounts uint96).
    //      Exact row semantics of `_batchRetrieveStablecoin` against the production conversion functions
    //      (called through the harness, never re-implemented): a covered row debits toShares(a) from its own
    //      buyer at weight a; an uncovered row debits all of that buyer's remaining shares at weight
    //      toStable(remaining). Nobody else's book moves, books == receipt shares, and the batch returns the
    //      cash the pool actually paid. With lemmas L1-L7 (lemmas/lemmas_z3.py) these give the value
    //      properties for every input.

    /// @dev Exact semantics of one batch row for a buyer holding `held` shares: returns what the buyer has
    ///      left. Covered: debit toShares(a), weight a. Uncovered: debit everything, weight toStable(held).
    function _row(uint256 held, uint256 a, uint256 w, uint256 r) internal view returns (uint256 left) {
        uint256 d = h.toShares(a, r);
        if (d > held) {
            assert(w == h.toStable(held, r));
            left = 0;
        } else {
            assert(w == a);
            left = held - d;
        }
    }

    function _batch(address[] memory users, uint96 a0, uint96 a1, uint96 a2)
        internal
        returns (uint256 ret, uint256[] memory w)
    {
        uint256[] memory amts = new uint256[](users.length);
        amts[0] = a0;
        amts[1] = a1;
        if (users.length > 2) amts[2] = a2;
        (ret, w) = h.batchRetrieve(users, amts);
    }

    function check_P1g_spec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1) public {
        _setup(r, sA, sB, sC);
        vm.assume(a0 > 0 && a1 > 0);
        address[] memory users = new address[](2);
        users[0] = A;
        users[1] = B;
        (uint256 ret, uint256[] memory w) = _batch(users, a0, a1, 0);
        assert(h.getUserShares(A) == _row(sA, a0, w[0], r));
        assert(h.getUserShares(B) == _row(sB, a1, w[1], r));
        assert(h.getUserShares(C) == sC);
        assert(aToken.scaledBalanceOf(address(h)) == h.getUserShares(A) + h.getUserShares(B) + sC);
        assert(ret == pool.lastWithdrawAmount());
        assert(token.balanceOf(address(h)) == ret);
    }

    /// Repeated buyer (A, B, A): the second A row sees A's remaining shares after the first row (no stale
    /// read), and B and C are unaffected by A's rows.
    function check_P1h_spec(uint256 r, uint256 sA, uint256 sB, uint256 sC, uint96 a0, uint96 a1, uint96 a2) public {
        _setup(r, sA, sB, sC);
        vm.assume(a0 > 0 && a1 > 0 && a2 > 0);
        address[] memory users = new address[](3);
        users[0] = A;
        users[1] = B;
        users[2] = A;
        (uint256 ret, uint256[] memory w) = _batch(users, a0, a1, a2);
        uint256 rA = _row(sA, a0, w[0], r);
        assert(h.getUserShares(B) == _row(sB, a1, w[1], r));
        assert(h.getUserShares(A) == _row(rA, a2, w[2], r));
        assert(h.getUserShares(C) == sC);
        assert(aToken.scaledBalanceOf(address(h)) == h.getUserShares(A) + h.getUserShares(B) + sC);
        assert(ret == pool.lastWithdrawAmount());
    }

    /// Single-row withdrawal (`_withdrawToken`, LendingHandler.sol:168-180): the request is capped at the
    /// user's share value, the user is debited toShares(capped request) and nothing else moves; the payout
    /// is the cash the pool paid.
    function check_P1i_spec(uint256 r, uint256 sA, uint256 sC, uint128 amount) public {
        _setup(r, sA, 0, sC);
        vm.assume(amount > 0);
        uint256 balBefore = token.balanceOf(A);
        vm.prank(MANAGER);
        uint256 paid = h.withdrawToken(A, amount);
        uint256 value = h.toStable(sA, r);
        uint256 capped = value < amount ? value : amount;
        uint256 d = h.toShares(capped, r);
        assert(h.getUserShares(A) == sA - d);
        assert(h.getUserShares(C) == sC);
        assert(aToken.scaledBalanceOf(address(h)) == sA - d + sC);
        assert(paid == token.balanceOf(A) - balBefore);
        if (d == 0) assert(paid == 0);
        else assert(paid == pool.lastWithdrawAmount());
    }
}
