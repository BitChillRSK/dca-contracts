// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/**
 * Zealynx fork test: a LayerBank cash drain stays inside the containment AUDIT_GUIDE.md declares.
 *
 * Property: when an unprivileged LayerBank borrower takes all of the live USDT0 reserve's cash (no borrow
 * cap), a LayerBankHandlerDex(USDT0) user stays inside the declared containment (AUDIT_GUIDE.md:303-306,
 * 210-216, 317-324): cash paths stop only until cash returns, `withdrawLendingShares` needs no cash and
 * delivers the booked shares minus at most one, and nobody is left worse off once cash returns.
 *
 * Stack: DeployFinal._mainnetConfig() deployed on a read-only Rootstock fork.
 * Venue: the live Pool 0x526D...72E9 and live aUSDT0 0x6bE7...0Ec0. The drain is a real WRBTC-collateralised
 * variable-rate borrow by an unprivileged account (USDT0 flash loans are disabled on the live reserve).
 *
 * Users (USDT0, LayerBank route 1):
 *   U1 interest user, two schedules (A: 20,000 / 100 per buy, B: 3,024.99 / 25 per buy)
 *   U2 share-exit user (2,000)          U3 withdrawToken user (1,000)
 *   U4 deleteDcaSchedule user (1,000)   U5 bystander, never acts (4,000)
 *   U6 purchase-only user (1,000)       U7 deposits INTO the drained reserve (500)
 */
import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {ILendingHandler} from "../../../src/interfaces/ILendingHandler.sol";
import {IPurchaseRbtc} from "../../../src/interfaces/IPurchaseRbtc.sol";
import {ILayerBankAToken} from "../../../src/layerbank/ILayerBankAToken.sol";
import {ICoinPairPrice} from "../../../src/interfaces/ICoinPairPrice.sol";
import {toBatch} from "../../utils/BatchBuyOne.sol";

interface IPoolZdc {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);
    function getReserveNormalizedIncome(address asset) external view returns (uint256);
    function getReserveDeficit(address asset) external view returns (uint256);
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);
    function getConfiguration(address asset) external view returns (uint256);
    function getUserConfiguration(address user) external view returns (uint256);
    function getUserAccountData(address user)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256);
    function POOL_REVISION() external view returns (uint256);
}

interface IVmStateZdc {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

contract ZealynxDrainHarness is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

contract ZealynxLayerBankDrainContainment is Test {
    uint256 internal constant FORK_BLOCK = 9_485_700;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant ROUTE = 1; // LAYERBANK_INDEX

    address internal constant POOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9;
    address internal constant USDT0 = 0x779Ded0c9e1022225f8E0630b35a9b54bE713736;
    address internal constant A_USDT0 = 0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0;
    address internal constant WRBTC = 0x542fDA317318eBF1d3DEAf76E0b632741A7e677d;
    address internal constant ORACLE = 0xe2927A0620b82A66D67F678FC9b826B0E01B1bFD;

    IVmStateZdc internal constant VMS = IVmStateZdc(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant NU = 7;
    uint256 internal constant WARP0 = 6 hours;

    DeployFinal.FinalStack internal s;
    DcaManager internal mgr;
    address internal handler;
    IPoolZdc internal pool = IPoolZdc(POOL);
    address internal bot;
    address internal borrower;
    address internal vDebt;
    address[NU] internal u;
    // schedule ids: 0 U1.A, 1 U1.B, 2 U2, 3 U3, 4 U4, 5 U5, 6 U6, 7 U7 (U7 created during the drained phase)
    uint64[8] internal sid;
    uint256 internal forfeits; // shares forfeited by withdrawShares so far (book conservation term)

    struct Snap {
        uint256[NU] shares;
        uint256[NU] usdt;
        uint256[NU] aScaled;
        uint256[NU] rbtc;
        uint256[NU] interest;
        uint256[8] bal;
        uint256[8] anchor;
        uint256 hScaled;
        uint256 hUsdt;
        uint256 hRbtc;
        uint256 index;
    }

    struct Final {
        uint256[NU] shares;
        uint256[NU] interest;
        uint256[NU] usdtGain; // USDT0 received over the scenario
        uint256[NU] rbtc;
        uint256[NU] value; // usdtGain + booked share value at the end index
        uint256 hScaled;
        uint256 sumShares;
        uint256 forfeits;
        uint256 indexEnd;
        uint256 deficitEnd;
    }

    function setUp() public {
        if (WRBTC.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
        bot = makeAddr("keeper");
        borrower = makeAddr("borrower");
        for (uint256 i; i < NU; ++i) {
            u[i] = makeAddr(string(abi.encodePacked("U", vm.toString(i + 1))));
        }
        vm.setEnv("INITIAL_SWAPPER", vm.toString(bot));
        vm.setEnv("LENDING_PROTOCOL", "layerbank");
        ZealynxDrainHarness h = new ZealynxDrainHarness();
        s = h.deployStack(h.mainnetConfig());
        mgr = s.dcaManager;
        handler = s.usdt0LayerBank;
        assertTrue(s.operationsAdmin.isSwapper(bot), "bot is the swapper");
        assertFalse(s.operationsAdmin.isSwapper(borrower), "borrower is unprivileged");
        assertEq(s.operationsAdmin.getHandler(USDT0, ROUTE), handler, "USDT0 route 1 is the LayerBank Dex handler");

        (bool ok, bytes memory data) = POOL.staticcall(abi.encodeWithSignature("getReserveData(address)", USDT0));
        require(ok && data.length >= 15 * 32, "getReserveData");
        uint256[15] memory w = abi.decode(data, (uint256[15]));
        assertEq(address(uint160(w[8])), A_USDT0, "aToken word");
        vDebt = address(uint160(w[10]));

        sid[0] = _create(u[0], 20_000e6, 100e6);
        sid[1] = _create(u[0], 3_024_990_000, 25e6); // 0.01 USDT0 of interest funds one more purchase
        sid[2] = _create(u[1], 2_000e6, 100e6);
        sid[3] = _create(u[2], 1_000e6, 100e6);
        sid[4] = _create(u[3], 1_000e6, 100e6);
        sid[5] = _create(u[4], 4_000e6, 100e6);
        sid[6] = _create(u[5], 1_000e6, 100e6);
        // Interest accrues on the live reserve rate; vm.warp only (no roll), so the MoC oracle stays valid.
        // LayerBank's BTC price feed rejects a stale push (InvalidLastUpdateDetails), so every borrow happens
        // within WARP0 of the fork block; longer warps come only after the borrows (repay needs no price).
        vm.warp(block.timestamp + WARP0);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _create(address user, uint256 dep, uint256 amt) internal returns (uint64 id) {
        deal(USDT0, user, IERC20(USDT0).balanceOf(user) + dep);
        vm.startPrank(user);
        IERC20(USDT0).approve(handler, dep);
        mgr.createDcaSchedule(USDT0, dep, amt, 7 days, ROUTE);
        vm.stopPrank();
        id = uint64(mgr.getSchedulesCreatedCount());
    }

    function _snap() internal view returns (Snap memory x) {
        for (uint256 i; i < NU; ++i) {
            x.shares[i] = ILendingHandler(handler).getUserShares(u[i]);
            x.usdt[i] = IERC20(USDT0).balanceOf(u[i]);
            x.aScaled[i] = ILayerBankAToken(A_USDT0).scaledBalanceOf(u[i]);
            x.rbtc[i] = IPurchaseRbtc(handler).getAccumulatedRbtcBalance(u[i]);
            x.interest[i] = mgr.getAccruedInterest(u[i], USDT0, ROUTE);
        }
        for (uint256 j; j < 8; ++j) {
            if (sid[j] == 0) continue;
            try mgr.getDcaSchedule(USDT0, sid[j]) returns (IDcaManager.DcaSchedule memory d) {
                x.bal[j] = d.tokenBalance;
                x.anchor[j] = d.cadenceAnchor;
            } catch {
                x.bal[j] = type(uint256).max; // deleted
            }
        }
        x.hScaled = ILayerBankAToken(A_USDT0).scaledBalanceOf(handler);
        x.hUsdt = IERC20(USDT0).balanceOf(handler);
        x.hRbtc = IERC20(WRBTC).balanceOf(handler) + handler.balance;
        x.index = pool.getReserveNormalizedIncome(USDT0);
    }

    function _eq(Snap memory a, Snap memory b, string memory label) internal {
        for (uint256 i; i < NU; ++i) {
            assertEq(a.shares[i], b.shares[i], string.concat(label, ": user shares moved"));
            assertEq(a.usdt[i], b.usdt[i], string.concat(label, ": user USDT0 moved"));
            assertEq(a.aScaled[i], b.aScaled[i], string.concat(label, ": user aToken moved"));
            assertEq(a.rbtc[i], b.rbtc[i], string.concat(label, ": rBTC credit moved"));
            assertEq(a.interest[i], b.interest[i], string.concat(label, ": interest moved"));
        }
        for (uint256 j; j < 8; ++j) {
            assertEq(a.bal[j], b.bal[j], string.concat(label, ": schedule balance moved"));
            assertEq(a.anchor[j], b.anchor[j], string.concat(label, ": cadence moved"));
        }
        assertEq(a.hScaled, b.hScaled, string.concat(label, ": handler aToken moved"));
        assertEq(a.hUsdt, b.hUsdt, string.concat(label, ": handler USDT0 moved"));
        assertEq(a.hRbtc, b.hRbtc, string.concat(label, ": handler rBTC moved"));
    }

    function _sumShares() internal view returns (uint256 t) {
        for (uint256 i; i < NU; ++i) {
            t += ILendingHandler(handler).getUserShares(u[i]);
        }
    }

    /// @dev Book conservation: every booked share plus every forfeited share is held by the handler.
    function _assertBook(string memory label) internal {
        assertEq(
            _sumShares() + forfeits,
            ILayerBankAToken(A_USDT0).scaledBalanceOf(handler),
            string.concat(label, ": sum(shares) + forfeits != handler scaled aToken balance")
        );
    }

    /// @dev Call as `who`; returns success. On failure, asserts nothing moved and logs the revert bytes.
    function _try(address who, bytes memory cd, string memory label) internal returns (bool ok) {
        Snap memory a = _snap();
        vm.prank(who);
        bytes memory ret;
        (ok, ret) = address(mgr).call(cd);
        if (!ok) {
            _eq(a, _snap(), label);
            console2.log(string.concat("  [contained revert] ", label));
            console2.logBytes(ret.length > 68 ? _head(ret) : ret);
        } else {
            console2.log(string.concat("  [success] ", label));
        }
    }

    function _head(bytes memory r) internal pure returns (bytes memory h) {
        h = new bytes(68);
        for (uint256 i; i < 68; ++i) {
            h[i] = r[i];
        }
    }

    /// @dev A call that must revert atomically while cash is short.
    function _contained(address who, bytes memory cd, string memory label) internal {
        assertFalse(_try(who, cd, label), string.concat(label, ": expected a revert while cash is short"));
    }

    function _batchCd(uint64[] memory ids) internal pure returns (bytes memory) {
        return abi.encodeCall(IDcaManager.batchBuyRbtc, (toBatch(ids, USDT0, ROUTE)));
    }

    function _ids3(uint64 a, uint64 b, uint64 c) internal pure returns (uint64[] memory ids) {
        ids = new uint64[](3);
        ids[0] = a;
        ids[1] = b;
        ids[2] = c;
    }

    function _ids4(uint64 a, uint64 b, uint64 c, uint64 d) internal pure returns (uint64[] memory ids) {
        ids = new uint64[](4);
        ids[0] = a;
        ids[1] = b;
        ids[2] = c;
        ids[3] = d;
    }

    function _cash() internal view returns (uint256) {
        return pool.getVirtualUnderlyingBalance(USDT0);
    }

    /// @dev Unprivileged borrower: WRBTC collateral, variable-rate USDT0 borrow of `amount` (all cash if max).
    function _drain(uint256 amount) internal returns (uint256 borrowed) {
        if (IERC20(WRBTC).balanceOf(borrower) == 0) {
            deal(WRBTC, borrower, 12e18);
            vm.startPrank(borrower);
            IERC20(WRBTC).approve(POOL, type(uint256).max);
            pool.supply(WRBTC, 12e18, borrower, 0);
            vm.stopPrank();
        }
        borrowed = amount == type(uint256).max ? _cash() : amount;
        vm.prank(borrower);
        pool.borrow(USDT0, borrowed, 2, 0, borrower);
    }

    function _repay(uint256 amount) internal returns (uint256 paid) {
        uint256 debt = IERC20(vDebt).balanceOf(borrower);
        uint256 need = amount == type(uint256).max ? debt : amount;
        uint256 have = IERC20(USDT0).balanceOf(borrower);
        if (have < need) deal(USDT0, borrower, need); // covers accrued borrow interest
        vm.startPrank(borrower);
        IERC20(USDT0).approve(POOL, type(uint256).max);
        paid = pool.repay(USDT0, amount, 2, borrower);
        vm.stopPrank();
    }

    function _shareExit(address who, string memory label) internal returns (uint256 moved) {
        uint256 booked = ILendingHandler(handler).getUserShares(who);
        uint256 hBefore = ILayerBankAToken(A_USDT0).scaledBalanceOf(handler);
        uint256 uBefore = ILayerBankAToken(A_USDT0).scaledBalanceOf(who);
        vm.prank(who);
        mgr.withdrawLendingShares(USDT0, ROUTE);
        moved = hBefore - ILayerBankAToken(A_USDT0).scaledBalanceOf(handler);
        uint256 got = ILayerBankAToken(A_USDT0).scaledBalanceOf(who) - uBefore;
        uint256 left = ILendingHandler(handler).getUserShares(who);
        assertEq(got, moved, string.concat(label, ": user scaled gain != handler scaled fall"));
        assertLe(moved, booked, string.concat(label, ": moved more than booked"));
        assertGe(moved + 1, booked, string.concat(label, ": delivered fewer than booked - 1"));
        assertEq(left, 0, string.concat(label, ": remainder <= 1 must be forfeited"));
        forfeits += booked - moved;
        (, IDcaManager.DcaSchedule[] memory ss) = mgr.getDcaSchedules(who, USDT0);
        for (uint256 k; k < ss.length; ++k) {
            if (ss[k].routeIndex == ROUTE) assertEq(ss[k].tokenBalance, 0, "route balances zeroed");
        }
        console2.log(string.concat("  [share exit] ", label, " booked/moved/forfeit"), booked, moved, booked - moved);
    }

    /*//////////////////////////////////////////////////////////////
                               SCENARIO
    //////////////////////////////////////////////////////////////*/

    /// @dev Phase D (drained or not), drained warp, partial refill, full refill, remaining exits.
    ///      With drain=false the same SUCCESSFUL operations run at the same times (baseline); the reverted
    ///      attempts of the drained run are proven state-neutral by `_contained`.
    function _scenario(bool drain) internal returns (Final memory f) {
        Snap memory start = _snap();
        forfeits = 0;
        uint256 deficit0 = pool.getReserveDeficit(USDT0);
        console2.log(drain ? "=== DRAINED RUN" : "=== BASELINE RUN (no drain)");
        console2.log("  reserve cash (virtual) before", _cash());
        console2.log("  index before", pool.getReserveNormalizedIncome(USDT0));

        // ---- Phase D: same block as the bot's preflight
        uint64[] memory rows = _ids4(sid[0], sid[3], sid[4], sid[6]);
        if (drain) {
            uint256 pre = VMS.snapshotState();
            vm.prank(bot);
            mgr.batchBuyRbtc(toBatch(rows, USDT0, ROUTE)); // the bot's preflight succeeds ...
            VMS.revertToState(pre);
            uint256 borrowed = _drain(type(uint256).max); // ... then the borrower drains in the same block
            console2.log("  borrowed (all virtual cash)", borrowed);
            console2.log("  cash after drain", _cash());
            console2.log("  aToken USDT0 balance after drain", IERC20(USDT0).balanceOf(A_USDT0));
            assertEq(_cash(), 0, "drain leaves no withdrawable cash");

            _contained(bot, _batchCd(rows), "D1 batchBuyRbtc (bot)");
            _contained(u[2], abi.encodeCall(IDcaManager.withdrawToken, (USDT0, sid[3], 1_000e6)), "D2 withdrawToken U3");
            _contained(
                u[2], abi.encodeCall(IDcaManager.withdrawToken, (USDT0, sid[3], 25e6)), "D2b withdrawToken U3 small"
            );
            _contained(
                u[0],
                abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (USDT0, sid[0], 100e6)),
                "D3 withdrawTokenAndInterest U1"
            );
            _contained(
                u[3], abi.encodeCall(IDcaManager.deleteDcaSchedule, (USDT0, sid[4], 0)), "D4 deleteDcaSchedule U4"
            );
            address[] memory tk = new address[](1);
            tk[0] = USDT0;
            uint256[] memory rx = new uint256[](1);
            rx[0] = ROUTE;
            assertGt(mgr.getAccruedInterest(u[0], USDT0, ROUTE), 0, "U1 has interest");
            _contained(
                u[0],
                abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (tk, rx)),
                "D5 withdrawAllAccumulatedInterest U1"
            );
            _contained(
                u[4],
                abi.encodeCall(IDcaManager.withdrawAllAccumulatedInterest, (tk, rx)),
                "D5b withdrawAllAccumulatedInterest U5"
            );
        }

        // D6 topUpFromInterest: no cash moves, it only reclassifies interest into principal.
        {
            uint256 interest = mgr.getAccruedInterest(u[0], USDT0, ROUTE);
            uint256 bal = mgr.getDcaSchedule(USDT0, sid[1]).tokenBalance;
            uint256 amt = 25e6 - (bal % 25e6);
            console2.log("  U1 interest before top-up", interest);
            assertLe(amt, interest, "enough interest to fund one more purchase");
            uint256 sh = ILendingHandler(handler).getUserShares(u[0]);
            uint256 hs = ILayerBankAToken(A_USDT0).scaledBalanceOf(handler);
            vm.prank(u[0]);
            mgr.topUpFromInterest(USDT0, sid[1], amt);
            assertEq(mgr.getDcaSchedule(USDT0, sid[1]).tokenBalance, bal + amt, "D6 balance credited");
            assertEq(ILendingHandler(handler).getUserShares(u[0]), sh, "D6 shares unchanged");
            assertEq(ILayerBankAToken(A_USDT0).scaledBalanceOf(handler), hs, "D6 handler aToken unchanged");
            assertApproxEqAbs(
                mgr.getAccruedInterest(u[0], USDT0, ROUTE), interest - amt, 1, "D6 interest debited by amt"
            );
            console2.log("  [success] D6 topUpFromInterest U1, amount", amt);
        }

        // D7 withdrawLendingShares with zero reserve cash.
        _shareExit(u[1], "D7 withdrawLendingShares U2");
        _assertBook("after D7");

        // D8 a new user deposits INTO the drained reserve; the borrower takes that cash too.
        sid[7] = _create(u[6], 500e6, 100e6);
        if (drain) {
            console2.log("  cash after U7 deposit", _cash());
            _drain(_cash());
            assertEq(_cash(), 0, "re-drained");
            _contained(u[6], abi.encodeCall(IDcaManager.withdrawToken, (USDT0, sid[7], 500e6)), "D8 withdrawToken U7");
        }
        _shareExit(u[6], "D8b withdrawLendingShares U7");
        _assertBook("after D8");

        // ---- Drained for two days at 100% utilisation
        uint256 idxA = pool.getReserveNormalizedIncome(USDT0);
        vm.warp(block.timestamp + 2 days);
        uint256 idxB = pool.getReserveNormalizedIncome(USDT0);
        console2.log("  index growth over 2 days (ray)", idxB - idxA);

        // ---- Phase P: partial refill (enough for one 1,000 exit, not two, not the batch)
        if (drain) {
            _repay(1_050e6);
            console2.log("  cash after partial repay", _cash());
        }
        {
            uint256 before = IERC20(USDT0).balanceOf(u[3]);
            vm.prank(u[3]);
            mgr.deleteDcaSchedule(USDT0, sid[4], 0);
            uint256 got = IERC20(USDT0).balanceOf(u[3]) - before;
            assertApproxEqAbs(got, 1_000e6, 1, "P1 delete refund");
            console2.log("  [success] P1 deleteDcaSchedule U4 refund", got);
        }
        if (drain) {
            _contained(
                u[2],
                abi.encodeCall(IDcaManager.withdrawToken, (USDT0, sid[3], 1_000e6)),
                "P2 withdrawToken U3 (lost race)"
            );
            _contained(bot, _batchCd(_ids3(sid[0], sid[3], sid[6])), "P3 batchBuyRbtc (bot)");
            // P5: the principal leg fits in the remaining cash, the interest leg does not -> whole call rolls back.
            {
                uint256 c = _cash();
                uint256 i1 = mgr.getAccruedInterest(u[0], USDT0, ROUTE);
                console2.log("  cash / U1 interest at P5", c, i1);
                assertLt(25e6, c, "P5 principal leg fits");
                assertGt(25e6 + i1, c, "P5 principal + interest does not fit");
                _contained(
                    u[0],
                    abi.encodeCall(IDcaManager.withdrawTokenAndInterest, (USDT0, sid[1], 25e6)),
                    "P5 withdrawTokenAndInterest U1 (principal fits, interest does not)"
                );
            }
            // still contained for U2/U7 who already hold aTokens: redemption at the venue waits for cash
            vm.prank(u[1]);
            (bool ok,) = POOL.call(abi.encodeCall(IPoolZdc.withdraw, (USDT0, type(uint256).max, u[1])));
            assertFalse(ok, "P4 U2 cannot redeem 2,000 from 50 of cash");
            console2.log("  [contained revert] P4 U2 Pool.withdraw(max) of delivered aTokens");
        }
        _assertBook("after P");

        // ---- Phase R: full repay; cash returns
        if (drain) {
            uint256 paid = _repay(type(uint256).max);
            console2.log("  repaid", paid);
            console2.log("  cash after full repay", _cash());
            assertEq(IERC20(vDebt).balanceOf(borrower), 0, "debt cleared");
        }
        {
            vm.prank(bot);
            mgr.batchBuyRbtc(toBatch(_ids3(sid[0], sid[3], sid[6]), USDT0, ROUTE));
            console2.log("  [success] R1 batchBuyRbtc");
        }
        {
            vm.prank(u[2]);
            mgr.withdrawToken(USDT0, sid[3], type(uint256).max);
            console2.log("  [success] R2 withdrawToken U3 (rest)");
        }
        {
            vm.prank(u[0]);
            mgr.withdrawTokenAndInterest(USDT0, sid[0], 100e6);
            console2.log("  [success] R3 withdrawTokenAndInterest U1");
        }
        {
            address[] memory tk = new address[](1);
            tk[0] = USDT0;
            uint256[] memory rx = new uint256[](1);
            rx[0] = ROUTE;
            // may be zero after R3 in the same timestamp; call only when positive (bulk call would no-op anyway)
            if (mgr.getAccruedInterest(u[0], USDT0, ROUTE) > 0) {
                vm.prank(u[0]);
                mgr.withdrawAllAccumulatedInterest(tk, rx);
            }
            console2.log("  [success] R4 withdrawAllAccumulatedInterest U1");
        }
        {
            vm.prank(u[5]);
            mgr.deleteDcaSchedule(USDT0, sid[6], 0);
            console2.log("  [success] R5 deleteDcaSchedule U6");
        }
        // Share exiters redeem their aTokens at the venue now that cash is back.
        for (uint256 k; k < 2; ++k) {
            address who = k == 0 ? u[1] : u[6];
            vm.prank(who);
            pool.withdraw(USDT0, type(uint256).max, who);
            assertEq(ILayerBankAToken(A_USDT0).scaledBalanceOf(who), 0, "R6 aTokens redeemed");
        }
        console2.log("  [success] R6 U2/U7 Pool.withdraw(max) of delivered aTokens");
        _assertBook("after R");

        Snap memory end = _snap();
        for (uint256 i; i < NU; ++i) {
            f.shares[i] = end.shares[i];
            f.interest[i] = end.interest[i];
            f.usdtGain[i] = end.usdt[i] - start.usdt[i];
            f.rbtc[i] = end.rbtc[i];
            f.value[i] = f.usdtGain[i] + end.shares[i] * end.index / RAY;
        }
        f.hScaled = end.hScaled;
        f.sumShares = _sumShares();
        f.forfeits = forfeits;
        f.indexEnd = end.index;
        f.deficitEnd = pool.getReserveDeficit(USDT0);
        assertEq(f.deficitEnd, deficit0, "drain + repay leaves the reserve deficit unchanged");
        console2.log("  end: U5 bystander shares", f.shares[4]);
        console2.log("  end: U5 bystander interest", f.interest[4]);
        console2.log("  end: U1 shares/interest", f.shares[0], f.interest[0]);
        console2.log("  end: forfeits", f.forfeits);
    }

    /*//////////////////////////////////////////////////////////////
                                 TESTS
    //////////////////////////////////////////////////////////////*/

    /// Live reserve configuration and drain feasibility at the pinned block (after setUp's deposits and 60-day warp).
    function test_00_liveConfigAndDrainFeasibility() public {
        uint256 cfg = pool.getConfiguration(USDT0);
        console2.log("POOL_REVISION", pool.POOL_REVISION());
        console2.log("USDT0 cfg ltv", cfg & 0xffff);
        assertEq((cfg >> 56) & 1, 1, "active");
        assertEq((cfg >> 57) & 1, 0, "not frozen");
        assertEq((cfg >> 58) & 1, 1, "borrowing enabled");
        assertEq((cfg >> 60) & 1, 0, "not paused");
        assertEq((cfg >> 62) & 1, 0, "not siloed");
        assertEq((cfg >> 80) & ((1 << 36) - 1), 0, "no borrow cap");
        assertEq((cfg >> 116) & ((1 << 36) - 1), 0, "no supply cap");
        assertEq((cfg >> 63) & 1, 0, "flash loans disabled (drain must be a real borrow)");
        uint256 wc = pool.getConfiguration(WRBTC);
        assertEq(wc & 0xffff, 8000, "WRBTC LTV 80%");
        assertEq((wc >> 212) & ((1 << 40) - 1), 0, "WRBTC not an isolated collateral");
        console2.log("USDT0 virtual cash", _cash());
        console2.log("USDT0 aToken underlying balance", IERC20(USDT0).balanceOf(A_USDT0));
        console2.log("USDT0 aToken totalSupply", IERC20(A_USDT0).totalSupply());
        console2.log("USDT0 deficit", pool.getReserveDeficit(USDT0));
        console2.log("USDT0 index", pool.getReserveNormalizedIncome(USDT0));
        console2.log("handler user-config bitmap", pool.getUserConfiguration(handler));
        uint256 b = _drain(type(uint256).max);
        (uint256 coll, uint256 debt, uint256 avail,,, uint256 hf) = pool.getUserAccountData(borrower);
        console2.log("borrowed", b);
        console2.log("borrower collateral/debt/avail (base)", coll, debt, avail);
        console2.log("borrower HF", hf);
        assertEq(_cash(), 0, "all cash borrowed");
        vm.prank(borrower);
        vm.expectRevert();
        pool.borrow(USDT0, 1, 2, 0, borrower); // nothing left to borrow
    }

    /// Informational: how long after the fork block LayerBank still prices WRBTC for a new borrow.
    function test_01_borrowOracleTolerance() public {
        deal(WRBTC, borrower, 1e18);
        vm.startPrank(borrower);
        IERC20(WRBTC).approve(POOL, type(uint256).max);
        pool.supply(WRBTC, 1e18, borrower, 0);
        vm.stopPrank();
        uint256 t0 = block.timestamp;
        uint256[7] memory offs = [uint256(0), 6 hours, 12 hours, 24 hours, 30 hours, 48 hours, 7 days];
        for (uint256 k; k < offs.length; ++k) {
            uint256 sn = VMS.snapshotState();
            vm.warp(t0 + offs[k]);
            vm.prank(borrower);
            (bool ok,) = POOL.call(abi.encodeCall(IPoolZdc.borrow, (USDT0, 1e6, 2, 0, borrower)));
            console2.log("extra warp (s) / borrow ok", offs[k], ok ? 1 : 0);
            VMS.revertToState(sn);
        }
    }

    /// Drained run with every exit; asserts containment, delivery, book conservation, recovery.
    function test_10_drainedContainment() public {
        Final memory f = _scenario(true);
        assertEq(f.sumShares + f.forfeits, f.hScaled, "final book conservation");
    }

    /// Baseline (same successful operations, no drain) versus drained: nobody ends worse off.
    function test_20_baselineVersusDrain() public {
        uint256 snap = VMS.snapshotState();
        Final memory b = _scenario(false);
        VMS.revertToState(snap);
        Final memory d = _scenario(true);
        // Bystander (U5) and the share exiters (U2, U7) do nothing amount-denominated: shares must match exactly.
        assertEq(d.shares[4], b.shares[4], "bystander booked shares identical after cash returns");
        assertEq(d.shares[1], 0, "U2 fully exited");
        assertEq(d.shares[6], 0, "U7 fully exited");
        for (uint256 i; i < NU; ++i) {
            // Amount-denominated exits burn fewer shares at the higher drained index, so compare value.
            assertGe(d.value[i] + 2, b.value[i], "user value (cash received + booked share value) not reduced");
            assertGe(d.interest[i], b.interest[i], "interest not reduced by the drain");
            assertGe(d.usdtGain[i] + 2, b.usdtGain[i], "USDT0 received not reduced (beyond 2 wei)");
            assertApproxEqRel(d.rbtc[i], b.rbtc[i], 1e12, "rBTC credit unchanged within 1e-6");
            console2.log("user", i + 1);
            console2.log("   shares base/drain", b.shares[i], d.shares[i]);
            console2.log("   interest base/drain", b.interest[i], d.interest[i]);
            console2.log("   usdtGain base/drain", b.usdtGain[i], d.usdtGain[i]);
            console2.log("   rbtc base/drain", b.rbtc[i], d.rbtc[i]);
            console2.log("   value base/drain", b.value[i], d.value[i]);
        }
        assertEq(d.forfeits, b.forfeits, "same forfeits");
        assertGe(d.indexEnd, b.indexEnd, "drain only raises the supply index");
        console2.log("index end base/drain", b.indexEnd, d.indexEnd);
    }
}
