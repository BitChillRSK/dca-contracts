// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {vm} from "test/fizz/utils/Hevm.sol";
import {DcaManager} from "src/DcaManager.sol";
import {OperationsAdmin} from "src/OperationsAdmin.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {IPurchaseUniswap} from "src/interfaces/IPurchaseUniswap.sol";
import {IWRBTC} from "src/interfaces/IWRBTC.sol";
import {IUniswapV3SwapRouter} from "src/interfaces/IUniswapV3SwapRouter.sol";
import {ICoinPairPrice} from "src/interfaces/ICoinPairPrice.sol";
import {IdleHandlerDex} from "src/idle/IdleHandlerDex.sol";
import {LayerBankHandlerDex} from "src/layerbank/LayerBankHandlerDex.sol";
import {MockStablecoinWithDecimals} from "test/mocks/MockStablecoinWithDecimals.sol";
import {MockWrbtcToken} from "test/mocks/MockWrbtcToken.sol";
import {MockMocOracle} from "test/mocks/MockMocOracle.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "test/mocks/MockLayerBank.sol";
import {ZealynxRouter6} from "./ZealynxRouter6.sol";

/// @notice ZEALYNX (test-only): stateful Echidna/Medusa harness for the 6-decimal USDT0 Dex routes,
///         which the Fizz suite does not deploy (all its tokens have 18 decimals, so the oracle-floor
///         scale `10^(18 − decimals)` is always 1 there). Real DcaManager, OperationsAdmin,
///         IdleHandlerDex (route 0) and LayerBankHandlerDex (route 1) on a 6-decimal stablecoin, with
///         the launch USDT0 settings (min purchase 25e6, fee 20–100 bps with lower bound 250e6, floor 97%).
///
///  Independent expectations: literal 10^12 scale, the router's linear price, observed balances, the
///  LayerBank index and the AUDIT_GUIDE row rule (ceil shares per row). The fee curve is the spec
///  formula from docs/PURCHASE_FEES.md (same as the Fizz `specFee`).
///
///  SIX-VENUE  measured output == Σ per-batch router output for the measured input (± 1 wei per batch)
///  SIX-FLOOR  measured output ≥ input · 10^12 · 97% / oracle price (− 1 wei per batch)
///  SIX-LIVE   a batch of due, funded, unclamped rows succeeds when the venue beats the floor by 0.1%
///             and any keeper quote leaves >= 0.1% slack
///  SIX-MINOUT a successful batch delivers at least the keeper's minRbtcOut (scaled by retrieval)
///  SIX-CASH   idle spends exactly Σ amounts; LayerBank retrieves Σ amounts plus < 1 share per row
///  SIX-DEBIT  each bought row is debited exactly its purchase amount
///  SIX-SHARES each LayerBank buyer's share drop == Σ ceil(amount · RAY / index) over its rows
///  SIX-CREDIT each account's rBTC credit ≈ q · net / g (3 wei per row + 3; collector +2 per batch)
///  SIX-G*     books <= receipt shares <= books + one per share exit; no idle USDT0 on LayerBank; idle cash == principal; per-user
///             LayerBank value ≥ principal − rounding; rBTC claims ≤ holdings
///  Plus exactness of create / deposit / withdraw / delete / interest / claim.
abstract contract ZealynxSixBase {
    event ZealynxFail(string reason, uint256 a, uint256 b);

    uint256 internal constant RAY = 1e27;
    uint256 internal constant MIN_PURCHASE = 25e6;
    uint16 internal constant FEE_MIN = 20;
    uint16 internal constant FEE_MAX = 100;
    uint112 internal constant FEE_LOWER = 250e6;
    uint256 internal constant PCT = 0.97 ether;
    uint256 internal constant BTC_USD = 50_000;
    uint256 internal constant MAX_DEPOSIT = 200_000e6;
    uint256 internal constant MAX_TRACKED = 30;
    uint256 internal constant MAX_ROWS = 12;

    OperationsAdmin internal operationsAdmin;
    DcaManager internal dcaManager;
    MockStablecoinWithDecimals internal usdt0;
    MockWrbtcToken internal wrbtc;
    ZealynxRouter6 internal router;
    MockMocOracle internal oracle;
    MockLayerBankAToken internal aToken;
    MockLayerBankPool internal pool;
    IdleHandlerDex internal idle;
    LayerBankHandlerDex internal lb;
    address internal swapper = address(0x5A11);
    address internal feeCollector = address(0xFEE0);
    address[3] internal actors = [address(0x1A1), address(0x1A2), address(0x1A3)];

    struct Tracked {
        uint64 id;
        address owner;
        uint256 route;
    }

    Tracked[] internal tracked;
    mapping(address => uint256) internal lbOps; // LayerBank share-moving ops per actor (rounding budget)
    uint256 internal shareExits; // withdrawLendingShares calls (each may forfeit one share to the handler)

    // Witnesses (one per line; read from engine line coverage).
    uint256 internal w6_batchCalls;
    uint256 internal w6_batchOk;
    uint256 internal w6_batchReverted;
    uint256 internal w6_floorRevert;
    uint256 internal w6_okSingle;
    uint256 internal w6_okSameHandlerTwice;
    uint256 internal w6_okBothRoutes;
    uint256 internal w6_okLending;
    uint256 internal w6_okRepeatedBuyer;
    uint256 internal w6_okVarFee;
    uint256 internal w6_clampPredicted;
    uint256 internal w6_creditChecked;
    uint256 internal w6_floorNearBinding;
    uint256 internal w6_interestPaid;
    uint256 internal w6_claimPaid;
    uint256 internal w6_topUp;
    uint256 internal w6_quoted;
    uint256 internal w6_quoteRevert;

    // ――――――――――――――――――――――――――――― setup ―――――――――――――――――――――――――――――

    function _setup() internal {
        operationsAdmin = new OperationsAdmin(address(this));
        dcaManager = new DcaManager(address(operationsAdmin), 1 days, 10, address(this));
        usdt0 = new MockStablecoinWithDecimals(address(this), 6);
        wrbtc = new MockWrbtcToken();
        router = new ZealynxRouter6(wrbtc, BTC_USD);
        vm.deal(address(router), 1e27);
        oracle = new MockMocOracle();
        aToken = new MockLayerBankAToken(address(usdt0));
        pool = new MockLayerBankPool(aToken);
        aToken.setPool(address(pool));
        aToken.setNormalizedIncome(RAY, true);

        IPurchaseFees.FeeSettings memory fs =
            IPurchaseFees.FeeSettings({minFeeRate: FEE_MIN, maxFeeRate: FEE_MAX, feePurchaseLowerBound: FEE_LOWER});
        idle =
            new IdleHandlerDex(address(dcaManager), address(usdt0), _settings(), feeCollector, fs, PCT, address(this));
        lb = new LayerBankHandlerDex(
            address(dcaManager), address(usdt0), address(aToken), _settings(), feeCollector, fs, PCT, address(this)
        );
        operationsAdmin.registerRoute(1, true);
        operationsAdmin.assignHandler(address(usdt0), 0, address(idle));
        operationsAdmin.assignHandler(address(usdt0), 1, address(lb));
        dcaManager.setTokenMinPurchaseAmount(address(usdt0), MIN_PURCHASE);
        operationsAdmin.addSwapper(swapper);

        for (uint256 i; i < 3; i++) {
            usdt0.mint(actors[i], 10_000_000e6);
            vm.prank(actors[i]);
            usdt0.approve(address(idle), type(uint256).max);
            vm.prank(actors[i]);
            usdt0.approve(address(lb), type(uint256).max);
        }
    }

    function _settings() internal view returns (IPurchaseUniswap.UniswapSettings memory s) {
        uint24[] memory fees = new uint24[](1);
        fees[0] = 500;
        s = IPurchaseUniswap.UniswapSettings({
            wrbtc: IWRBTC(address(wrbtc)),
            swapRouter: IUniswapV3SwapRouter(address(router)),
            swapIntermediateTokens: new address[](0),
            swapPoolFeeRates: fees,
            mocOracle: ICoinPairPrice(address(oracle))
        });
    }

    // ――――――――――――――――――――――――――――― helpers ――――――――――――――――――――――――――――

    function _check(bool ok, string memory reason, uint256 a, uint256 b) internal {
        if (!ok) {
            emit ZealynxFail(reason, a, b);
            assert(false);
        }
    }

    function _clamp(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        if (hi <= lo) return lo;
        return lo + x % (hi - lo + 1);
    }

    function _handler(uint256 route) internal view returns (address) {
        return route == 0 ? address(idle) : address(lb);
    }

    function _index() internal view returns (uint256) {
        return aToken.getNormalizedIncome();
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    /// @dev Spec fee (docs/PURCHASE_FEES.md): max rate up to the lower bound, then the tapering curve.
    function _specFee(uint256 x) internal pure returns (uint256) {
        if (x <= FEE_LOWER) return x * FEE_MAX / 10_000;
        return (uint256(FEE_MIN) * x * x + uint256(FEE_MAX - FEE_MIN) * FEE_LOWER * (2 * x - FEE_LOWER)) / (x * 10_000);
    }

    function _sched(uint256 i) internal view returns (IDcaManager.DcaSchedule memory) {
        return dcaManager.getDcaSchedule(address(usdt0), tracked[i].id);
    }

    function _due(IDcaManager.DcaSchedule memory s) internal view returns (bool) {
        if (s.paused || s.purchaseAmount > s.tokenBalance || s.purchaseAmount == 0) return false;
        if (s.cadenceAnchor == 0) return true;
        uint256 dayStart = block.timestamp - (block.timestamp % 1 days);
        return dayStart >= uint256(s.cadenceAnchor) + s.purchasePeriod;
    }

    function _actorIdx(address who) internal view returns (uint256) {
        for (uint256 i; i < 3; i++) {
            if (actors[i] == who) return i;
        }
        return 3; // fee collector
    }

    function _claimable(uint256 a, uint256 route) internal view returns (uint256) {
        address who = a < 3 ? actors[a] : feeCollector;
        return IPurchaseRbtcView(_handler(route)).getAccumulatedRbtcBalance(who);
    }

    function _scheduleIndex(address owner, uint64 id) internal view returns (uint256) {
        (uint64[] memory ids,) = dcaManager.getDcaSchedules(owner, address(usdt0));
        for (uint256 i; i < ids.length; i++) {
            if (ids[i] == id) return i;
        }
        return type(uint256).max;
    }

    // ――――――――――――――――――――――――――――― globals ――――――――――――――――――――――――――――

    function property_six_globals() public {
        _globals();
    }

    function _globals() internal {
        uint256 idx = _index();
        uint256 sumShares;
        uint256[3] memory lbPrincipal;
        uint256 idlePrincipal;
        for (uint256 i; i < tracked.length; i++) {
            IDcaManager.DcaSchedule memory s = _sched(i);
            if (tracked[i].route == 0) idlePrincipal += s.tokenBalance;
            else lbPrincipal[_actorIdx(tracked[i].owner)] += s.tokenBalance;
        }
        for (uint256 a; a < 3; a++) {
            uint256 sh = lb.getUserShares(actors[a]);
            sumShares += sh;
            uint256 value = sh * idx / RAY;
            uint256 tol = (2 * lbOps[actors[a]] + 2) * (idx / RAY + 1);
            _check(
                value + tol >= lbPrincipal[a],
                "SIX-G4: LayerBank principal not backed by own shares",
                value,
                lbPrincipal[a]
            );
        }
        uint256 receipt = aToken.scaledBalanceOf(address(lb));
        _check(sumShares <= receipt, "SIX-G1: books exceed receipt shares", sumShares, receipt);
        _check(
            receipt - sumShares <= shareExits,
            "SIX-G1: unbooked receipt shares beyond one per share exit",
            receipt,
            sumShares
        );
        _check(
            usdt0.balanceOf(address(lb)) == 0,
            "SIX-G2: idle USDT0 left on the LayerBank handler",
            usdt0.balanceOf(address(lb)),
            0
        );
        _check(
            usdt0.balanceOf(address(idle)) == idlePrincipal,
            "SIX-G3: idle cash != idle principal",
            usdt0.balanceOf(address(idle)),
            idlePrincipal
        );
        for (uint256 r; r < 2; r++) {
            uint256 claims;
            for (uint256 a; a < 4; a++) {
                claims += _claimable(a, r);
            }
            address h = _handler(r);
            _check(
                claims <= wrbtc.balanceOf(h) + h.balance,
                "SIX-G5: rBTC claims exceed holdings",
                claims,
                wrbtc.balanceOf(h) + h.balance
            );
        }
    }
}

interface IPurchaseRbtcView {
    function getAccumulatedRbtcBalance(address user) external view returns (uint256);
}
