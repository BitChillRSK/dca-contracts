// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LayerBankDocHandlerMoc} from "src/layerbank/LayerBankDocHandlerMoc.sol";
import {ILayerBankAToken} from "src/layerbank/ILayerBankAToken.sol";
import {ILayerBankPool} from "src/layerbank/ILayerBankPool.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import "test/Constants.sol";

/// @dev Real LayerBank lending logic; only exposes the internal batch retrieval the purchase path uses.
contract ZealynxLayerBankBookHarness is LayerBankDocHandlerMoc {
    constructor(address stablecoin, address aToken, IPurchaseFees.FeeSettings memory fees)
        LayerBankDocHandlerMoc(msg.sender, stablecoin, aToken, msg.sender, msg.sender, fees, msg.sender)
    {}

    function exposedBatchRetrieve(address[] calldata users, uint256[] memory amounts)
        external
        returns (uint256 received, uint256[] memory funded)
    {
        received = _batchRetrieveStablecoin(users, amounts);
        funded = amounts;
    }
}

/**
 * @notice Zealynx fork fuzz. Drives the real LayerBank handler logic
 *         against the live Rootstock LayerBank Pool for DOC, USDRIF and USDT0, with random users,
 *         amounts (dust to 20k tokens) and time gaps (index growth). The test contract is the
 *         handler's DcaManager.
 *
 * Independent oracle (not the handler's formulas):
 *  - exactShares[u]: rational shares, 1e18-scaled, = sum(cash in * RAY / I) - sum(value out * RAY / I)
 *    at the live index I read from the Pool, where value out is what the user actually received
 *    (cash or aToken underlying) or the funded batch weight.
 *  - venue backing: sum of booked shares <= aToken.scaledBalanceOf(handler).
 *  - user value: cash out + aTokens received + final claim >= cash in - rounding.
 */
contract ZealynxLayerBankLiveBooks is Test {
    address internal constant POOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9;
    /// @dev Block the checks were last run at; each test rolls the fork here.
    uint256 internal constant FORK_BLOCK = 9_484_547;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant SCALE = 1e18;
    uint256 internal constant OPS = 12;

    struct Market {
        address token;
        address aToken;
        uint256 unit;
    }

    ZealynxLayerBankBookHarness internal h;
    Market internal m;
    address[3] internal users;
    // independent ledger
    mapping(address => uint256) internal exactShares; // 1e18-scaled shares
    mapping(address => uint256) internal cashIn;
    mapping(address => uint256) internal valueOut;
    mapping(address => uint256) internal principal; // DcaManager-style locked principal
    mapping(address => uint256) internal opCount;
    uint256 internal forfeits;

    // partition / branch receipts
    uint256 public cntDeposit;
    uint256 public cntWithdraw;
    uint256 public cntClampedWithdraw;
    uint256 public cntInterest;
    uint256 public cntShareExit;
    uint256 public cntBatch;
    uint256 public cntBatchRepeat;
    uint256 public cntBatchClamp;

    function setUp() public {
        if (POOL.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
    }

    function _market(uint256 k) internal pure returns (Market memory) {
        if (k == 0) {
            return Market(0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db, 0x3F04280C66314b78E9712A41BF8C1A214460cAa2, 1e18);
        }
        if (k == 1) {
            return Market(0x3A15461d8aE0F0Fb5Fa2629e9DA7D66A794a6e37, 0xc96fBD12bE56Dd565b258d243344bCf792A51128, 1e18);
        }
        return Market(0x779Ded0c9e1022225f8E0630b35a9b54bE713736, 0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0, 1e6);
    }

    function _index() internal view returns (uint256) {
        return ILayerBankPool(POOL).getReserveNormalizedIncome(m.token);
    }

    function _amount(uint256 r) internal view returns (uint256) {
        uint256 p = r % 4;
        uint256 x = r >> 2;
        if (p == 0) return 1 + x % 1000; // dust, base units
        if (p == 1) return _bound(x, m.unit, 100 * m.unit);
        if (p == 2) return _bound(x, 100 * m.unit, 5_000 * m.unit);
        return _bound(x, 5_000 * m.unit, 20_000 * m.unit);
    }

    function _claim(address u, uint256 idx) internal view returns (uint256) {
        return h.getUserShares(u) * idx / RAY;
    }

    function _checkBooks(string memory where) internal {
        uint256 sum;
        uint256 idx = _index();
        for (uint256 i; i < 3; ++i) {
            address u = users[i];
            uint256 booked = h.getUserShares(u) * SCALE;
            uint256 tol = (opCount[u] + 1) * SCALE;
            assertLe(booked, exactShares[u] + tol, string.concat(where, ": user over-booked (paid by others)"));
            assertGe(booked + tol, exactShares[u], string.concat(where, ": user under-booked (user loss)"));
            sum += h.getUserShares(u);
            // value: never below what was paid in, beyond a few wei of rounding per operation
            assertGe(
                valueOut[u] + _claim(u, idx) + 3 * (opCount[u] + 1),
                cashIn[u],
                string.concat(where, ": user lost value")
            );
        }
        assertLe(
            sum, ILayerBankAToken(m.aToken).scaledBalanceOf(address(h)), string.concat(where, ": books exceed backing")
        );
    }

    /// @dev `debit` shares bought `value`: at most one share above exact, and worth at least `value` less a wei per row.
    function _checkDebit(uint256 debit, uint256 value, uint256 rows, uint256 idx, string memory what) internal {
        if (debit == 0 && value == 0) return;
        assertLe(debit * SCALE, value * RAY * SCALE / idx + rows * SCALE, string.concat(what, ": user over-debited"));
        assertGe(debit * idx / RAY + rows + 1, value, string.concat(what, ": user paid more than shares debited"));
    }

    function _dec(address u, uint256 shares1e18) internal {
        exactShares[u] = exactShares[u] > shares1e18 ? exactShares[u] - shares1e18 : 0;
    }

    function _sweep(uint256 market, uint256 seeds) internal {
        _sweep(market, seeds, true);
    }

    function test_cumulativeLiveBooks_DOC() public {
        _sweep(0, 30, false);
    }

    function test_cumulativeLiveBooks_USDT0() public {
        _sweep(2, 30, false);
    }

    function _sweep(uint256 market, uint256 seeds, bool isolate) internal {
        for (uint256 s; s < seeds; ++s) {
            if (!isolate) {
                _run(market, uint256(keccak256(abi.encode("sweep", market, s))));
                continue;
            }
            // each run starts from the pinned fork state (the USDRIF reserve has ~232k of supply-cap room)
            uint256 snap = vm.snapshot();
            _run(market, uint256(keccak256(abi.encode("sweep", market, s))));
            uint256[9] memory c = [
                cntDeposit,
                cntWithdraw,
                cntClampedWithdraw,
                cntInterest,
                cntShareExit,
                forfeits,
                cntBatch,
                cntBatchRepeat,
                cntBatchClamp
            ];
            vm.revertTo(snap);
            (cntDeposit, cntWithdraw, cntClampedWithdraw, cntInterest, cntShareExit) = (c[0], c[1], c[2], c[3], c[4]);
            (forfeits, cntBatch, cntBatchRepeat, cntBatchClamp) = (c[5], c[6], c[7], c[8]);
        }
        _logReceipt();
        // branch witnesses: every adverse branch the property is about must have executed
        assertGt(cntWithdraw, 0, "no withdrawal");
        assertGt(cntClampedWithdraw, 0, "no clamped withdrawal");
        assertGt(cntInterest, 0, "no interest withdrawal");
        assertGt(cntShareExit, 0, "no share exit");
        assertGt(forfeits, 0, "no one-share forfeit");
        assertGt(cntBatch, 0, "no batch");
        assertGt(cntBatchRepeat, 0, "no repeated-buyer batch");
        assertGt(cntBatchClamp, 0, "no clamped batch row");
    }

    function test_sweepLiveBooks_DOC() public {
        _sweep(0, 30);
    }

    function test_sweepLiveBooks_USDRIF() public {
        _sweep(1, 30);
    }

    function test_sweepLiveBooks_USDT0() public {
        _sweep(2, 30);
    }

    function _run(uint256 market, uint256 seed) internal {
        users = [
            makeAddr(string.concat("alice", vm.toString(seed))),
            makeAddr(string.concat("bob", vm.toString(seed))),
            makeAddr(string.concat("carol", vm.toString(seed)))
        ];
        m = _market(market);
        IPurchaseFees.FeeSettings memory fees = IPurchaseFees.FeeSettings({
            minFeeRate: MIN_FEE_RATE, maxFeeRate: MAX_FEE_RATE_TEST, feePurchaseLowerBound: FEE_PURCHASE_LOWER_BOUND
        });
        h = new ZealynxLayerBankBookHarness(m.token, m.aToken, fees);

        // every user starts with one ordinary deposit so later operations reach their branches
        for (uint256 i; i < 3; ++i) {
            _deposit(users[i], _amount(uint256(keccak256(abi.encode(seed, "init", i)))));
        }
        _checkBooks("init");

        for (uint256 k; k < OPS; ++k) {
            uint256 r = uint256(keccak256(abi.encode(seed, k)));
            vm.warp(block.timestamp + (r >> 200) % 45 days);
            address u = users[(r >> 8) % 3];
            uint256 op = r % 12;
            uint256 amt = _amount(r >> 16);
            if (op < 3) _deposit(u, amt);
            else if (op < 5) _withdraw(u, amt);
            else if (op < 7) _interest(u);
            else if (op == 7) _shareExit(u);
            else _batch(r);
            _checkBooks(string.concat("op ", vm.toString(op)));
        }
    }

    function _logReceipt() internal {
        emit log_named_string(
            "receipt",
            string.concat(
                "dep ",
                vm.toString(cntDeposit),
                " wd ",
                vm.toString(cntWithdraw),
                " wdClamp ",
                vm.toString(cntClampedWithdraw),
                " int ",
                vm.toString(cntInterest),
                " exit ",
                vm.toString(cntShareExit),
                " forfeit ",
                vm.toString(forfeits),
                " batch ",
                vm.toString(cntBatch),
                " repeat ",
                vm.toString(cntBatchRepeat),
                " clamp ",
                vm.toString(cntBatchClamp)
            )
        );
    }

    function _deposit(address u, uint256 a) internal {
        deal(m.token, u, IERC20(m.token).balanceOf(u) + a);
        vm.prank(u);
        IERC20(m.token).approve(address(h), a);
        uint256 idx = _index();
        uint256 sharesBefore = h.getUserShares(u);
        h.depositToken(u, a);
        uint256 minted = h.getUserShares(u) - sharesBefore;
        uint256 exact = a * RAY * SCALE / idx;
        assertLe(minted * SCALE, exact + SCALE / 2 + 1, "deposit over-credited");
        assertGe(minted * SCALE + SCALE / 2 + 1, exact, "deposit under-credited");
        exactShares[u] += exact;
        cashIn[u] += a;
        principal[u] += a;
        ++opCount[u];
        ++cntDeposit;
    }

    function _withdraw(address u, uint256 requested) internal {
        uint256 idx = _index();
        uint256 claim = _claim(u, idx);
        uint256 balBefore = IERC20(m.token).balanceOf(u);
        uint256 sharesBefore = h.getUserShares(u);
        uint256 returned = h.withdrawToken(u, requested);
        _checkDebit(sharesBefore - h.getUserShares(u), IERC20(m.token).balanceOf(u) - balBefore, 1, idx, "withdraw");
        uint256 got = IERC20(m.token).balanceOf(u) - balBefore;
        assertEq(got, returned, "withdrawToken return != user cash");
        uint256 due = requested < claim ? requested : claim;
        if (requested > claim) ++cntClampedWithdraw;
        // ceil debit + exact-scaled burn: the user gets what is due, or one wei more (KANN-L-05)
        assertGe(got, due, "withdrawal paid less than due");
        assertLe(got, due + 1, "withdrawal paid more than due + 1");
        _dec(u, got * RAY * SCALE / idx);
        valueOut[u] += got;
        principal[u] = principal[u] > requested ? principal[u] - requested : 0;
        ++opCount[u];
        ++cntWithdraw;
    }

    function _interest(address u) internal {
        uint256 idx = _index();
        uint256 claim = _claim(u, idx);
        uint256 locked = principal[u];
        uint256 balBefore = IERC20(m.token).balanceOf(u);
        uint256 sharesBefore = h.getUserShares(u);
        h.withdrawInterest(u, locked);
        _checkDebit(sharesBefore - h.getUserShares(u), IERC20(m.token).balanceOf(u) - balBefore, 1, idx, "interest");
        uint256 got = IERC20(m.token).balanceOf(u) - balBefore;
        if (claim > locked) {
            assertLe(got, claim - locked + 1, "interest paid above accrued + 1");
            // interest never eats locked principal beyond two wei of floor rounding
            assertGe(_claim(u, idx) + 2, locked, "interest withdrawal ate principal");
            ++cntInterest;
        } else {
            assertEq(got, 0, "interest paid with none accrued");
        }
        _dec(u, got * RAY * SCALE / idx);
        valueOut[u] += got;
        ++opCount[u];
    }

    function _shareExit(address u) internal {
        uint256 booked = h.getUserShares(u);
        if (booked == 0) return;
        uint256 scaledBefore = ILayerBankAToken(m.aToken).scaledBalanceOf(u);
        uint256 balBefore = IERC20(m.aToken).balanceOf(u);
        h.withdrawShares(u);
        uint256 moved = ILayerBankAToken(m.aToken).scaledBalanceOf(u) - scaledBefore;
        uint256 gotValue = IERC20(m.aToken).balanceOf(u) - balBefore;
        assertEq(h.getUserShares(u), 0, "share exit left a booked remainder");
        assertTrue(moved == booked || moved + 1 == booked, "share exit moved neither booked nor booked - 1");
        if (moved + 1 == booked) ++forfeits;
        // what moved must match the independent ledger within per-op rounding plus the one-share forfeit
        uint256 tol = (opCount[u] + 2) * 2 * SCALE;
        assertLe(moved * SCALE, exactShares[u] + tol, "share exit moved more than the user's ledger");
        assertGe(moved * SCALE + tol, exactShares[u], "share exit moved less than the user's ledger");
        exactShares[u] = 0; // the user's claim now lives in their own aTokens
        valueOut[u] += gotValue;
        principal[u] = 0;
        ++opCount[u];
        ++cntShareExit;
    }

    function _batch(uint256 r) internal {
        uint256 n = 1 + (r >> 40) % 4;
        address[] memory buyers = new address[](n);
        uint256[] memory amounts = new uint256[](n);
        uint256[] memory planned = new uint256[](n);
        uint256[3] memory before;
        for (uint256 i; i < 3; ++i) {
            before[i] = h.getUserShares(users[i]);
        }
        bool repeat;
        for (uint256 i; i < n; ++i) {
            uint256 ri = uint256(keccak256(abi.encode(r, i)));
            uint256 ui = ri % 3;
            if (before[ui] == 0) return; // a row worth nothing reverts the whole batch by design
            buyers[i] = users[ui];
            amounts[i] = _amount(ri >> 8);
            planned[i] = amounts[i];
            for (uint256 j; j < i; ++j) {
                if (buyers[j] == buyers[i]) repeat = true;
            }
        }
        uint256 idx = _index();
        // a repeated buyer whose earlier rows exhaust the shares would make a later row worth zero
        {
            // element-wise copy: `left = before` would alias the memory array and corrupt `before`
            uint256[3] memory left;
            for (uint256 k; k < 3; ++k) {
                left[k] = before[k];
            }
            for (uint256 i; i < n; ++i) {
                uint256 ui = buyers[i] == users[0] ? 0 : buyers[i] == users[1] ? 1 : 2;
                uint256 need = (amounts[i] * RAY + idx - 1) / idx;
                if (left[ui] == 0 || (left[ui] < need && left[ui] * idx / RAY == 0)) return;
                left[ui] = left[ui] > need ? left[ui] - need : 0;
            }
        }
        uint256 cashBefore = IERC20(m.token).balanceOf(address(h));
        (uint256 received, uint256[] memory funded) = h.exposedBatchRetrieve(buyers, amounts);
        assertEq(IERC20(m.token).balanceOf(address(h)) - cashBefore, received, "batch received != cash delta");
        {
            uint256[3] memory fundedU;
            uint256[3] memory rowsU;
            for (uint256 i; i < n; ++i) {
                uint256 ui = buyers[i] == users[0] ? 0 : buyers[i] == users[1] ? 1 : 2;
                fundedU[ui] += funded[i];
                ++rowsU[ui];
            }
            for (uint256 k; k < 3; ++k) {
                uint256 debit = before[k] - h.getUserShares(users[k]);
                if (rowsU[k] == 0) {
                    assertEq(debit, 0, "batch debited a user with no row");
                } else {
                    _checkDebit(debit, fundedU[k], rowsU[k], idx, "batch");
                    // the buyer's debited shares are worth at least the weight the batch funds for them
                    assertGe(debit * idx / RAY + rowsU[k], fundedU[k], "batch: weight above debited value");
                }
            }
        }
        uint256 fundedSum;
        for (uint256 i; i < n; ++i) {
            fundedSum += funded[i];
            assertLe(funded[i], planned[i], "funded above planned");
            if (funded[i] < planned[i]) ++cntBatchClamp;
            address u = buyers[i];
            _dec(u, funded[i] * RAY * SCALE / idx);
            valueOut[u] += funded[i];
            principal[u] = principal[u] > planned[i] ? principal[u] - planned[i] : 0;
            ++opCount[u];
        }
        assertGe(received, fundedSum, "batch cash below funded weights");
        if (received > fundedSum + n + 1) {
            emit log_named_uint("excess over funded", received - fundedSum);
            emit log_named_uint("rows", n);
            emit log_named_uint("index", idx);
            for (uint256 i; i < n; ++i) {
                emit log_named_uint("planned", planned[i]);
                emit log_named_uint("funded", funded[i]);
            }
        }
        // sum of ceil debits is worth at most fundedSum + n * idx / RAY, and the exact burn adds one wei
        assertLe(received, fundedSum + n * idx / RAY + 2, "batch cash far above funded weights");
        ++cntBatch;
        if (repeat) ++cntBatchRepeat;
    }
}
