// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/**
 * Zealynx fork test: one six-handler launch bundle books exactly what the same batches book when sent alone.
 *
 * Property: on the DeployFinal._mainnetConfig() stack deployed on a pinned Rootstock fork, does ONE honest
 * `batchBuyRbtcAcrossHandlers` call over the six launch handlers (MoC idle, MoC LayerBank, USDRIF idle/LayerBank
 * and USDT0 idle/LayerBank on SwapRouter02) book exactly what the same six batches book when sent alone in the
 * same order and block.
 *
 *   Arm A  one bundle, order [docIdle, docLB, usdrifIdle, usdrifLB, usdt0Idle, usdt0LB]
 *   Arm B  the same six batches as six `batchBuyRbtc` calls (run with and without --isolate)
 *   Arm C  one bundle in reverse order, quotes re-simulated in that order
 *   Arm D  the Arm A bundle whose sixth batch fails its own minimum
 *   Claim  after Arm A every account claims over all six pairs
 *
 * Every arm is checked against an independent ghost (row amounts, the lending clamp from getUserShares and the live
 * getReserveNormalizedIncome, fee settings read at batch time, the handler's measured backing delta as Q) and against
 * each venue's own record (Uniswap Swap events, LayerBank Pool Withdraw events, aToken scaled supply, reserve cash,
 * DOC burn Transfer events, MoC native balance).
 *
 * Funding is only createDcaSchedule by unprivileged users funded with `deal`; the fee collector EOA is pranked as a
 * buyer. The swapper is the DeployFinal INITIAL_SWAPPER acting as an honest bot: positive minimum = live quote
 * (QuoterV2 after simulating the earlier batches of the same bundle, or MoC docsToBtc minus the MoC redeem
 * commission) less TOL_BPS, quotedStablecoinIn = the batch's nominal sum.
 */
import {Test, Vm, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {IPurchaseRbtc} from "../../../src/interfaces/IPurchaseRbtc.sol";
import {IPurchaseFees} from "../../../src/interfaces/IPurchaseFees.sol";
import {IPurchaseUniswap} from "../../../src/interfaces/IPurchaseUniswap.sol";
import {ILendingHandler} from "../../../src/interfaces/ILendingHandler.sol";
import {ICoinPairPrice} from "../../../src/interfaces/ICoinPairPrice.sol";

interface IQuoterV2Zlb {
    function quoteExactInput(bytes memory path, uint256 amountIn)
        external
        returns (uint256 amountOut, uint160[] memory, uint32[] memory, uint256 gasEstimate);
}

interface IMocStateZlb {
    function docsToBtc(uint256) external view returns (uint256);
    function freeDoc() external view returns (uint256);
    function state() external view returns (uint8);
}

interface IMocInrateZlb {
    function REDEEM_DOC_FEES_RBTC() external view returns (uint8);
    function calcCommissionValue(uint256 rbtcAmount, uint8 txType) external view returns (uint256);
    function commissionsAddress() external view returns (address);
}

interface ILbPoolZlb {
    function getReserveNormalizedIncome(address) external view returns (uint256);
}

interface IATokenZlb {
    function scaledBalanceOf(address) external view returns (uint256);
    function scaledTotalSupply() external view returns (uint256);
}

interface IUniPoolZlb {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function liquidity() external view returns (uint128);
}

interface IVmStateZlb {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

contract ZealynxBundleHarness is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

contract ZealynxLaunchBundle is Test {
    uint256 internal constant FORK_BLOCK = 9_487_320;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant TOL_BPS = 50;
    uint256 internal constant NH = 6;
    uint256 internal constant NA = 11;
    uint256 internal constant COLI = 4;

    address internal constant DOC = 0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db;
    address internal constant USDRIF = 0x3A15461d8aE0F0Fb5Fa2629e9DA7D66A794a6e37;
    address internal constant USDT0 = 0x779Ded0c9e1022225f8E0630b35a9b54bE713736;
    address internal constant WRBTC = 0x542fDA317318eBF1d3DEAf76E0b632741A7e677d;
    address internal constant MOC = 0xf773B590aF754D597770937Fa8ea7AbDf2668370;
    address internal constant MOC_STATE = 0xb9C42EFc8ec54490a37cA91c423F7285Fa01e257;
    address internal constant MOC_INRATE = 0xc0f9B54c41E3d0587Ce0F7540738d8d649b0A3F3;
    address internal constant ORACLE = 0xe2927A0620b82A66D67F678FC9b826B0E01B1bFD;
    address internal constant ROUTER = 0x0B14ff67f0014046b4b99057Aec4509640b3947A;
    address internal constant QUOTER = 0xb51727c996C68E60F598A923a5006853cd2fEB31;
    address internal constant P3000 = 0xaeF6fABf3b0C9e5F9d6D5170AfC703A633479Bbd; // WRBTC(token0)/USDT0(token1) 0.30%
    address internal constant P500 = 0xD845702af381f0405661747a6a20bde0401A19d6; // USDRIF(token0)/USDT0(token1) 0.05%
    address internal constant LBPOOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9;
    address internal constant ADOC = 0x3F04280C66314b78E9712A41BF8C1A214460cAa2;
    address internal constant AUSDRIF = 0xc96fBD12bE56Dd565b258d243344bCf792A51128;
    address internal constant AUSDT0 = 0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0;
    address internal constant FEE_COLLECTOR = 0x3caB92C050514A0368D71815CAc42ad746350F16;

    bytes32 internal constant SIG_BATCH =
        keccak256("PurchaseRbtc__SuccessfulRbtcBatchPurchase(address,uint256,uint256)");
    bytes32 internal constant SIG_SWAP = keccak256("Swap(address,address,int256,int256,uint160,uint128,int24)");
    bytes32 internal constant SIG_WITHDRAW = keccak256("Withdraw(address,address,address,uint256)");
    bytes32 internal constant SIG_TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant SIG_RBTC_WITHDRAWN = keccak256("PurchaseRbtc__rBtcWithdrawn(address,uint256)");

    IVmStateZlb internal constant VMS = IVmStateZlb(address(uint160(uint256(keccak256("hevm cheat code")))));

    DeployFinal.FinalStack internal s;
    DcaManager internal mgr;
    address internal bot;
    address internal mocCommissions;

    address[NH] internal H;
    address[NH] internal TOK;
    uint256[NH] internal ROUTE;
    bool[NH] internal LEND;
    bool[NH] internal DEX;
    address[NH] internal ATOK;
    address[NA] internal ACC; // A, B, C, D, collector, p0..p5

    // main rows per handler (in batch row order)
    uint64[][NH] internal ids;
    address[][NH] internal buyer;
    uint256[][NH] internal amt;
    uint256[][NH] internal rowIdx; // index into allIds
    // every schedule created (round-0 and main), for the ledger part of the state vector
    uint64[] internal allIds;
    address[] internal allTok;

    struct Snap {
        uint256[NA][NH] credit;
        uint256[NA][NH] shares;
        uint256[NH] stable;
        uint256[NH] scaled;
        uint256[NH] wrbtc;
        uint256[NH] nativeBal;
        uint256[NH] scaledSupply;
        uint256[NH] cash;
        uint256[NH] rate;
        uint256[] schedBal;
        uint256[] schedAnchor;
        uint256 docSupply;
        uint256 mocBal;
        uint256 commBal;
        uint256 p3000W;
        uint256 p3000U;
        uint256 p3000Sqrt;
        uint256 p3000Liq;
        uint256 p500R;
        uint256 p500U;
        uint256 p500Sqrt;
        uint256 routerU;
        uint256 routerR;
        uint256 routerW;
    }

    struct Legs {
        uint256[NH] qEv;
        uint256[NH] rEv;
        uint256[NH] nEv;
        uint256[NH] qSwap;
        uint256[NH] rSwap;
        uint256[NH] xOut;
        uint256[NH] xIn;
        uint256[NH] rPool;
        uint256[NH] rBurn;
    }

    struct Ghost {
        uint256 G;
        uint256 F;
        uint256 S;
        uint256 R;
        uint256[NA] credit;
        uint256[NA] sharesDebit;
    }

    struct Arm {
        Snap pre;
        Snap post;
        Legs legs;
        uint256[NH] q; // measured backing delta per handler
        uint256[NH] qBot; // bot quote per handler
        uint256 gas;
    }

    /*//////////////////////////////////////////////////////////////
                                 SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() public {
        if (WRBTC.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
        bot = makeAddr("keeper");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(bot));
        vm.setEnv("LENDING_PROTOCOL", "layerbank");
        ZealynxBundleHarness hs = new ZealynxBundleHarness();
        s = hs.deployStack(hs.mainnetConfig());
        mgr = s.dcaManager;
        mocCommissions = IMocInrateZlb(MOC_INRATE).commissionsAddress();

        H = [s.docIdle, s.docLayerBank, s.usdrifIdle, s.usdrifLayerBank, s.usdt0Idle, s.usdt0LayerBank];
        TOK = [DOC, DOC, USDRIF, USDRIF, USDT0, USDT0];
        ROUTE = [uint256(0), 1, 0, 1, 0, 1];
        LEND = [false, true, false, true, false, true];
        DEX = [false, false, true, true, true, true];
        ATOK = [address(0), ADOC, address(0), AUSDRIF, address(0), AUSDT0];
        ACC[0] = makeAddr("userA");
        ACC[1] = makeAddr("userB");
        ACC[2] = makeAddr("userC");
        ACC[3] = makeAddr("userD");
        ACC[4] = FEE_COLLECTOR;
        for (uint256 h; h < NH; ++h) {
            ACC[5 + h] = makeAddr(string.concat("round0_", vm.toString(h)));
        }

        // Round 0 (same block, before every arm): one row per handler, bought by the honest bot, so every handler
        // already holds unclaimed backing (WRBTC or native) and other users' shares when the arms start.
        uint256[NH] memory r0 = [uint256(500e18), 400e18, 300e18, 300e18, 300e6, 300e6];
        for (uint256 h; h < NH; ++h) {
            _create(ACC[5 + h], h, r0[h], r0[h], false);
        }
        IDcaManager.Batch[] memory b0 = new IDcaManager.Batch[](NH);
        for (uint256 h; h < NH; ++h) {
            uint64[] memory one = new uint64[](1);
            one[0] = allIds[h];
            b0[h] = IDcaManager.Batch({
                scheduleIds: one, token: TOK[h], routeIndex: ROUTE[h], minRbtcOut: 0, quotedStablecoinIn: r0[h]
            });
            uint256 q = _quoteOne(h, r0[h]);
            b0[h].minRbtcOut = q * (10_000 - TOL_BPS) / 10_000;
            vm.prank(bot);
            mgr.batchBuyRbtc(b0[h]);
        }

        // Main rows. A: 4 handlers (repeated on docLB); B: 4 handlers (repeated on usdt0LB); C repeated on usdrifLB;
        // collector buys on docIdle. Rows with deposit == purchase leave the LayerBank clamp reachable.
        _create(ACC[0], 0, 300e18, 600e18, true);
        _create(ACC[1], 0, 120e18, 240e18, true);
        _create(ACC[4], 0, 1_000e18, 1_000e18, true);

        _create(ACC[0], 1, 260e18, 260e18, true);
        _create(ACC[2], 1, 1_500e18, 1_500e18, true);
        _create(ACC[0], 1, 75e18, 75e18, true);

        _create(ACC[1], 2, 400e18, 800e18, true);
        _create(ACC[3], 2, 900e18, 900e18, true);

        _create(ACC[2], 3, 350e18, 350e18, true);
        _create(ACC[0], 3, 250e18, 500e18, true);
        _create(ACC[2], 3, 26e18, 26e18, true);

        _create(ACC[3], 4, 700e6, 1_400e6, true);
        _create(ACC[1], 4, 30e6, 60e6, true);

        _create(ACC[1], 5, 249_999_999, 249_999_999, true);
        _create(ACC[0], 5, 1_000e6, 1_000e6, true);
        _create(ACC[1], 5, 251e6, 251e6, true);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _create(address user, uint256 h, uint256 purchase, uint256 deposit, bool main) internal {
        deal(TOK[h], user, deposit);
        vm.startPrank(user);
        IERC20(TOK[h]).approve(H[h], deposit);
        mgr.createDcaSchedule(TOK[h], deposit, purchase, 7 days, ROUTE[h]);
        vm.stopPrank();
        uint64 id = uint64(mgr.getSchedulesCreatedCount());
        allIds.push(id);
        allTok.push(TOK[h]);
        if (main) {
            ids[h].push(id);
            buyer[h].push(user);
            amt[h].push(purchase);
            rowIdx[h].push(allIds.length - 1);
        }
    }

    function _ai(address a) internal view returns (uint256) {
        for (uint256 i; i < NA; ++i) {
            if (ACC[i] == a) return i;
        }
        revert("unknown account");
    }

    function _hi(address a) internal view returns (uint256) {
        for (uint256 i; i < NH; ++i) {
            if (H[i] == a) return i;
        }
        return NH;
    }

    function _nominal(uint256 h) internal view returns (uint256 g) {
        for (uint256 i; i < amt[h].length; ++i) {
            g += amt[h][i];
        }
    }

    /// @dev Honest bot quote: MoC docsToBtc minus the MoC rBTC redeem commission, or QuoterV2 on the handler's path.
    function _quoteOne(uint256 h, uint256 amountIn) internal returns (uint256 q) {
        if (!DEX[h]) {
            uint256 btc = IMocStateZlb(MOC_STATE).docsToBtc(amountIn);
            q = btc
                - IMocInrateZlb(MOC_INRATE).calcCommissionValue(btc, IMocInrateZlb(MOC_INRATE).REDEEM_DOC_FEES_RBTC());
        } else {
            (q,,,) = IQuoterV2Zlb(QUOTER).quoteExactInput(IPurchaseUniswap(H[h]).getSwapPath(), amountIn);
        }
    }

    function _order(bool reverse) internal pure returns (uint256[] memory o) {
        o = new uint256[](NH);
        for (uint256 i; i < NH; ++i) {
            o[i] = reverse ? NH - 1 - i : i;
        }
    }

    /// @dev The bot's bundle: each batch quoted after simulating the earlier batches of the same bundle (PASHOV-L04).
    function _quotedBatches(uint256[] memory order, uint256[NH] memory qBot)
        internal
        returns (IDcaManager.Batch[] memory bs)
    {
        uint256 n = order.length;
        bs = new IDcaManager.Batch[](n);
        for (uint256 k; k < n; ++k) {
            uint256 h = order[k];
            bs[k] = IDcaManager.Batch({
                scheduleIds: ids[h], token: TOK[h], routeIndex: ROUTE[h], minRbtcOut: 0, quotedStablecoinIn: _nominal(h)
            });
        }
        for (uint256 k; k < n; ++k) {
            uint256 snap = VMS.snapshotState();
            for (uint256 j; j < k; ++j) {
                vm.prank(bot);
                mgr.batchBuyRbtc(bs[j]);
            }
            uint256 q = _quoteOne(order[k], bs[k].quotedStablecoinIn);
            VMS.revertToState(snap);
            qBot[order[k]] = q;
            bs[k].minRbtcOut = q * (10_000 - TOL_BPS) / 10_000;
        }
    }

    function _snap() internal view returns (Snap memory x) {
        for (uint256 h; h < NH; ++h) {
            _snapHandler(x, h);
        }
        uint256 n = allIds.length;
        x.schedBal = new uint256[](n);
        x.schedAnchor = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            IDcaManager.DcaSchedule memory d = mgr.getDcaSchedule(allTok[i], allIds[i]);
            x.schedBal[i] = d.tokenBalance;
            x.schedAnchor[i] = d.cadenceAnchor;
        }
        x.docSupply = IERC20(DOC).totalSupply();
        x.mocBal = MOC.balance;
        x.commBal = mocCommissions.balance;
        x.p3000W = IERC20(WRBTC).balanceOf(P3000);
        x.p3000U = IERC20(USDT0).balanceOf(P3000);
        (uint160 sp,,,,,,) = IUniPoolZlb(P3000).slot0();
        x.p3000Sqrt = sp;
        x.p3000Liq = IUniPoolZlb(P3000).liquidity();
        x.p500R = IERC20(USDRIF).balanceOf(P500);
        x.p500U = IERC20(USDT0).balanceOf(P500);
        (sp,,,,,,) = IUniPoolZlb(P500).slot0();
        x.p500Sqrt = sp;
        x.routerU = IERC20(USDT0).balanceOf(ROUTER);
        x.routerR = IERC20(USDRIF).balanceOf(ROUTER);
        x.routerW = IERC20(WRBTC).balanceOf(ROUTER);
    }

    function _snapHandler(Snap memory x, uint256 h) internal view {
        address hh = H[h];
        for (uint256 a; a < NA; ++a) {
            x.credit[h][a] = IPurchaseRbtc(hh).getAccumulatedRbtcBalance(ACC[a]);
            if (LEND[h]) x.shares[h][a] = ILendingHandler(hh).getUserShares(ACC[a]);
        }
        x.stable[h] = IERC20(TOK[h]).balanceOf(hh);
        x.wrbtc[h] = IERC20(WRBTC).balanceOf(hh);
        x.nativeBal[h] = hh.balance;
        if (LEND[h]) {
            x.scaled[h] = IATokenZlb(ATOK[h]).scaledBalanceOf(hh);
            x.scaledSupply[h] = IATokenZlb(ATOK[h]).scaledTotalSupply();
            x.cash[h] = IERC20(TOK[h]).balanceOf(ATOK[h]);
            x.rate[h] = ILbPoolZlb(LBPOOL).getReserveNormalizedIncome(TOK[h]);
        }
    }

    function _eqv(uint256 x, uint256 y, string memory tag, string memory kind, uint256 i, uint256 j) internal {
        if (x != y) {
            assertEq(x, y, string.concat(tag, " ", kind, " [", vm.toString(i), "][", vm.toString(j), "]"));
        }
    }

    function _assertSnapEq(Snap memory a, Snap memory b, string memory tag) internal {
        for (uint256 h; h < NH; ++h) {
            for (uint256 k; k < NA; ++k) {
                _eqv(a.credit[h][k], b.credit[h][k], tag, "credit", h, k);
                _eqv(a.shares[h][k], b.shares[h][k], tag, "shares", h, k);
            }
            _eqv(a.stable[h], b.stable[h], tag, "handlerStable", h, 0);
            _eqv(a.scaled[h], b.scaled[h], tag, "handlerScaled", h, 0);
            _eqv(a.wrbtc[h], b.wrbtc[h], tag, "handlerWrbtc", h, 0);
            _eqv(a.nativeBal[h], b.nativeBal[h], tag, "handlerNative", h, 0);
            _eqv(a.scaledSupply[h], b.scaledSupply[h], tag, "aTokenScaledSupply", h, 0);
            _eqv(a.cash[h], b.cash[h], tag, "reserveCash", h, 0);
            _eqv(a.rate[h], b.rate[h], tag, "normalizedIncome", h, 0);
        }
        for (uint256 i; i < a.schedBal.length; ++i) {
            _eqv(a.schedBal[i], b.schedBal[i], tag, "scheduleBalance", i, 0);
            _eqv(a.schedAnchor[i], b.schedAnchor[i], tag, "scheduleAnchor", i, 0);
        }
        _eqv(a.docSupply, b.docSupply, tag, "docTotalSupply", 0, 0);
        _eqv(a.mocBal, b.mocBal, tag, "mocNative", 0, 0);
        _eqv(a.commBal, b.commBal, tag, "mocCommissionsNative", 0, 0);
        _eqv(a.p3000W, b.p3000W, tag, "p3000Wrbtc", 0, 0);
        _eqv(a.p3000U, b.p3000U, tag, "p3000Usdt0", 0, 0);
        _eqv(a.p3000Sqrt, b.p3000Sqrt, tag, "p3000SqrtPrice", 0, 0);
        _eqv(a.p3000Liq, b.p3000Liq, tag, "p3000Liquidity", 0, 0);
        _eqv(a.p500R, b.p500R, tag, "p500Usdrif", 0, 0);
        _eqv(a.p500U, b.p500U, tag, "p500Usdt0", 0, 0);
        _eqv(a.p500Sqrt, b.p500Sqrt, tag, "p500SqrtPrice", 0, 0);
        _eqv(a.routerU, b.routerU, tag, "routerUsdt0", 0, 0);
        _eqv(a.routerR, b.routerR, tag, "routerUsdrif", 0, 0);
        _eqv(a.routerW, b.routerW, tag, "routerWrbtc", 0, 0);
    }

    function _parse(Vm.Log[] memory logs) internal view returns (Legs memory L) {
        uint256 pendR;
        uint256 pendX;
        bool pend;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory lg = logs[i];
            if (lg.topics.length == 0) continue;
            bytes32 t0 = lg.topics[0];
            if (t0 == SIG_SWAP && lg.emitter == P500) {
                (int256 a0, int256 a1,,,) = abi.decode(lg.data, (int256, int256, uint160, uint128, int24));
                pendR = uint256(a0);
                pendX = uint256(-a1);
                pend = true;
            } else if (t0 == SIG_SWAP && lg.emitter == P3000) {
                uint256 h = _hi(address(uint160(uint256(lg.topics[2]))));
                require(h < NH, "P3000 swap to a non-handler");
                (int256 a0, int256 a1,,,) = abi.decode(lg.data, (int256, int256, uint160, uint128, int24));
                L.qSwap[h] += uint256(-a0);
                if (pend) {
                    L.rSwap[h] += pendR;
                    L.xOut[h] += pendX;
                    L.xIn[h] += uint256(a1);
                    pend = false;
                } else {
                    L.rSwap[h] += uint256(a1);
                }
            } else if (t0 == SIG_WITHDRAW && lg.emitter == LBPOOL) {
                uint256 h = _hi(address(uint160(uint256(lg.topics[2]))));
                require(h < NH, "LayerBank withdraw by a non-handler");
                L.rPool[h] += abi.decode(lg.data, (uint256));
            } else if (t0 == SIG_TRANSFER && lg.emitter == DOC && lg.topics[2] == bytes32(0)) {
                uint256 h = _hi(address(uint160(uint256(lg.topics[1]))));
                if (h < NH) L.rBurn[h] += abi.decode(lg.data, (uint256));
            } else if (t0 == SIG_BATCH) {
                uint256 h = _hi(lg.emitter);
                if (h < NH) {
                    (uint256 q, uint256 r) = abi.decode(lg.data, (uint256, uint256));
                    L.qEv[h] += q;
                    L.rEv[h] += r;
                    L.nEv[h] += 1;
                }
            }
        }
        require(!pend, "dangling USDRIF/USDT0 swap");
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    /// @dev Variable fee, re-derived from the documented formula (not by calling the handler).
    function _vfee(uint256 x, IPurchaseFees.FeeSettings memory fs) internal pure returns (uint256) {
        uint256 mn = fs.minFeeRate;
        uint256 mx = fs.maxFeeRate;
        uint256 lb = fs.feePurchaseLowerBound;
        if (mn == mx) return x * mn / 10_000;
        if (x <= lb) return x * mx / 10_000;
        return (mn * x * x + (mx - mn) * lb * (2 * x - lb)) / (x * 10_000);
    }

    /// @dev Underlying whose half-up rayDiv at `rate` is exactly `shares` (LayerBank exact-burn sizing).
    function _burnAmt(uint256 shares, uint256 rate) internal pure returns (uint256 a) {
        a = shares * rate / RAY;
        if ((a * RAY + rate / 2) / rate < shares) a += 1;
    }

    function _ghost(uint256 h, Snap memory pre, uint256 q) internal view returns (Ghost memory g) {
        uint256 n = buyer[h].length;
        uint256[] memory a = new uint256[](n);
        uint256[NA] memory sh;
        for (uint256 k; k < NA; ++k) {
            sh[k] = pre.shares[h][k];
        }
        for (uint256 i; i < n; ++i) {
            uint256 ai = _ai(buyer[h][i]);
            a[i] = amt[h][i];
            if (LEND[h]) {
                uint256 need = _ceilDiv(a[i] * RAY, pre.rate[h]);
                if (sh[ai] < need) {
                    a[i] = sh[ai] * pre.rate[h] / RAY;
                    need = sh[ai];
                }
                sh[ai] -= need;
                g.sharesDebit[ai] += need;
                g.S += need;
            }
            g.G += a[i];
        }
        IPurchaseFees.FeeSettings memory fs = IPurchaseFees(H[h]).getFeeSettings();
        for (uint256 i; i < n; ++i) {
            uint256 f = _vfee(a[i], fs);
            g.F += f;
            g.credit[_ai(buyer[h][i])] += q * (a[i] - f) / g.G;
        }
        g.credit[COLI] += q * g.F / g.G;
        g.R = LEND[h] ? _burnAmt(g.S, pre.rate[h]) : g.G;
    }

    /// @dev Ghost exactness and venue-record agreement for handler h over one arm.
    function _checkLeg(uint256 h, Arm memory r, string memory tag) internal returns (Ghost memory g) {
        uint256 q = r.q[h];
        g = _ghost(h, r.pre, q);
        for (uint256 a; a < NA; ++a) {
            _eqv(r.post.credit[h][a] - r.pre.credit[h][a], g.credit[a], tag, "creditDelta(h,acct)", h, a);
            _eqv(r.pre.shares[h][a] - r.post.shares[h][a], g.sharesDebit[a], tag, "sharesDebit(h,acct)", h, a);
        }
        _eqv(r.legs.nEv[h], 1, tag, "batchEvents", h, 0);
        _eqv(r.legs.qEv[h], q, tag, "eventQ_vs_measuredBacking", h, 0);
        _eqv(r.legs.rEv[h], g.R, tag, "eventR_vs_ghostR", h, 0);
        if (LEND[h]) {
            _eqv(r.pre.scaled[h] - r.post.scaled[h], g.S, tag, "handlerScaledBurn_vs_ghostS", h, 0);
            _eqv(r.pre.scaledSupply[h] - r.post.scaledSupply[h], g.S, tag, "venueScaledSupplyBurn", h, 0);
            _eqv(r.pre.cash[h] - r.post.cash[h], g.R, tag, "venueReserveCashOut", h, 0);
            _eqv(r.legs.rPool[h], g.R, tag, "venuePoolWithdrawEvent", h, 0);
            _eqv(r.post.stable[h], r.pre.stable[h], tag, "lendingHandlerStableFlat", h, 0);
            _eqv(r.post.rate[h], r.pre.rate[h], tag, "normalizedIncomeFlat", h, 0);
        } else {
            _eqv(r.pre.stable[h] - r.post.stable[h], g.G, tag, "idleHandlerStableSpent", h, 0);
            _eqv(r.legs.rPool[h], 0, tag, "idleNoPoolWithdraw", h, 0);
        }
        if (DEX[h]) {
            _eqv(r.legs.qSwap[h], q, tag, "venueSwapWrbtcOut", h, 0);
            _eqv(r.legs.rSwap[h], g.R, tag, "venueSwapStableIn", h, 0);
            _eqv(r.legs.xOut[h], r.legs.xIn[h], tag, "intermediateOut_vs_In", h, 0);
            _eqv(r.post.nativeBal[h], r.pre.nativeBal[h], tag, "dexHandlerNativeFlat", h, 0);
        } else {
            _eqv(r.legs.rBurn[h], g.R, tag, "venueDocBurn", h, 0);
            _eqv(r.post.wrbtc[h], r.pre.wrbtc[h], tag, "mocHandlerWrbtcFlat", h, 0);
        }
        uint256 today = block.timestamp - (block.timestamp % 1 days);
        for (uint256 i; i < rowIdx[h].length; ++i) {
            uint256 x = rowIdx[h][i];
            _eqv(r.pre.schedBal[x] - r.post.schedBal[x], amt[h][i], tag, "scheduleDebit_nominal", h, i);
            _eqv(r.post.schedAnchor[x], today, tag, "cadenceAnchor", h, i);
            _eqv(r.pre.schedAnchor[x], 0, tag, "dueAtCreation", h, i);
        }
        uint256 sum;
        for (uint256 a; a < NA; ++a) {
            sum += g.credit[a];
        }
        assertLe(sum, q, string.concat(tag, " credits exceed Q"));
        assertLe(q - sum, buyer[h].length + 1, string.concat(tag, " uncredited dust above rows+1"));
        assertGe(q, r.qBot[h] * (10_000 - TOL_BPS) / 10_000, string.concat(tag, " Q below bot minimum"));
    }

    function _checkVenues(Arm memory r, string memory tag) internal {
        Snap memory a = r.pre;
        Snap memory b = r.post;
        _eqv(a.mocBal - b.mocBal, r.q[0] + r.q[1] + (b.commBal - a.commBal), tag, "mocNativeOut_vs_Q+commission", 0, 0);
        _eqv(a.docSupply - b.docSupply, r.legs.rEv[0] + r.legs.rEv[1], tag, "docBurned_vs_R", 0, 0);
        _eqv(a.p3000W - b.p3000W, r.q[2] + r.q[3] + r.q[4] + r.q[5], tag, "p3000WrbtcOut_vs_sumQ", 0, 0);
        _eqv(
            b.p3000U - a.p3000U,
            r.legs.rEv[4] + r.legs.rEv[5] + (a.p500U - b.p500U),
            tag,
            "p3000Usdt0In_vs_R+intermediate",
            0,
            0
        );
        _eqv(b.p500R - a.p500R, r.legs.rEv[2] + r.legs.rEv[3], tag, "p500UsdrifIn_vs_R", 0, 0);
        _eqv(b.routerU, a.routerU, tag, "routerUsdt0Flat", 0, 0);
        _eqv(b.routerR, a.routerR, tag, "routerUsdrifFlat", 0, 0);
        _eqv(b.routerW, a.routerW, tag, "routerWrbtcFlat", 0, 0);
    }

    function _measureQ(Arm memory r) internal view {
        for (uint256 h; h < NH; ++h) {
            r.q[h] = DEX[h] ? r.post.wrbtc[h] - r.pre.wrbtc[h] : r.post.nativeBal[h] - r.pre.nativeBal[h];
        }
    }

    function _flushLogs() internal {
        vm.recordLogs();
        vm.getRecordedLogs();
    }

    /// @dev One bundle in `order`; returns the full arm record. State is NOT reverted here.
    function _armBundle(uint256[] memory order) internal returns (Arm memory r) {
        IDcaManager.Batch[] memory bs = _quotedBatches(order, r.qBot);
        r.pre = _snap();
        _flushLogs();
        uint256 g0 = gasleft();
        vm.prank(bot);
        mgr.batchBuyRbtcAcrossHandlers(bs);
        r.gas = g0 - gasleft();
        r.legs = _parse(vm.getRecordedLogs());
        r.post = _snap();
        _measureQ(r);
    }

    /// @dev The same batches as separate batchBuyRbtc calls, same order, same block.
    function _armSequence(uint256[] memory order) internal returns (Arm memory r) {
        IDcaManager.Batch[] memory bs = _quotedBatches(order, r.qBot);
        r.pre = _snap();
        _flushLogs();
        uint256 g0 = gasleft();
        for (uint256 k; k < bs.length; ++k) {
            vm.prank(bot);
            mgr.batchBuyRbtc(bs[k]);
        }
        r.gas = g0 - gasleft();
        r.legs = _parse(vm.getRecordedLogs());
        r.post = _snap();
        _measureQ(r);
    }

    function _checkArm(Arm memory r, string memory tag) internal {
        for (uint256 h; h < NH; ++h) {
            _checkLeg(h, r, tag);
        }
        _checkVenues(r, tag);
    }

    function _logArm(Arm memory r, string memory tag) internal view {
        for (uint256 h; h < NH; ++h) {
            Ghost memory g = _ghost(h, r.pre, r.q[h]);
            console2.log(
                string.concat(
                    tag,
                    " h",
                    vm.toString(h),
                    " Q=",
                    vm.toString(r.q[h]),
                    " botQuote=",
                    vm.toString(r.qBot[h]),
                    " G=",
                    vm.toString(g.G),
                    " R=",
                    vm.toString(g.R),
                    " S=",
                    vm.toString(g.S),
                    " F=",
                    vm.toString(g.F)
                )
            );
            uint256 fc = r.q[h] * g.F / g.G;
            console2.log(string.concat("   collectorFeeCredit=", vm.toString(fc)));
        }
        console2.log(string.concat(tag, " gas(gasleft delta, excl. intrinsic)=", vm.toString(r.gas)));
    }

    /*//////////////////////////////////////////////////////////////
                                  TESTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Venue facts at the pinned block and the deployed launch configuration.
    function test_00_liveFactsAndConfig() public {
        (uint256 price, bool valid, uint256 lastPub) = ICoinPairPrice(ORACLE).getPriceInfo();
        console2.log("block", block.number, "timestamp", block.timestamp);
        console2.log("block gas limit", block.gaslimit);
        console2.log("oracle price", price, valid ? "valid" : "INVALID", lastPub);
        console2.log("MoC state", IMocStateZlb(MOC_STATE).state(), "freeDoc", IMocStateZlb(MOC_STATE).freeDoc());
        assertTrue(valid, "oracle invalid");
        for (uint256 h; h < NH; ++h) {
            IPurchaseFees.FeeSettings memory fs = IPurchaseFees(H[h]).getFeeSettings();
            assertEq(uint256(fs.minFeeRate), 20, "min fee rate");
            assertEq(uint256(fs.maxFeeRate), 100, "max fee rate (MAINNET env, 100 bps)");
            assertEq(uint256(fs.feePurchaseLowerBound), h < 4 ? 250e18 : 250e6, "fee lower bound");
            assertEq(IPurchaseFees(H[h]).getFeeCollector(), FEE_COLLECTOR, "collector");
            assertEq(s.operationsAdmin.getHandler(TOK[h], ROUTE[h]), H[h], "route map");
            if (DEX[h]) {
                assertEq(IPurchaseUniswap(H[h]).getAmountOutMinimumPercent(), 0.97 ether, "floor");
                bytes memory p = h < 4
                    ? abi.encodePacked(USDRIF, uint24(500), USDT0, uint24(3000), WRBTC)
                    : abi.encodePacked(USDT0, uint24(3000), WRBTC);
                assertEq(IPurchaseUniswap(H[h]).getSwapPath(), p, "path");
            }
            if (LEND[h]) {
                console2.log(
                    string.concat(
                        "h",
                        vm.toString(h),
                        " normalizedIncome=",
                        vm.toString(ILbPoolZlb(LBPOOL).getReserveNormalizedIncome(TOK[h])),
                        " reserveCash=",
                        vm.toString(IERC20(TOK[h]).balanceOf(ATOK[h]))
                    )
                );
            }
            for (uint256 i; i < ids[h].length; ++i) {
                console2.log(
                    string.concat(
                        "row h",
                        vm.toString(h),
                        " id=",
                        vm.toString(ids[h][i]),
                        " buyer#",
                        vm.toString(_ai(buyer[h][i])),
                        " amount=",
                        vm.toString(amt[h][i])
                    )
                );
            }
            console2.log(
                string.concat(
                    "round0 backing h",
                    vm.toString(h),
                    " wrbtc=",
                    vm.toString(IERC20(WRBTC).balanceOf(H[h])),
                    " native=",
                    vm.toString(H[h].balance)
                )
            );
        }
        (uint160 sp, int24 tick,,,,,) = IUniPoolZlb(P3000).slot0();
        console2.log("P3000 sqrtPrice", uint256(sp), "liquidity", uint256(IUniPoolZlb(P3000).liquidity()));
        console2.log("P3000 tick", int256(tick));
        assertTrue(s.operationsAdmin.isSwapper(bot), "bot is swapper");
    }

    /// @notice Arm A: one bundle over the six handlers is ghost-exact per handler and matches every venue record.
    function test_10_armA_bundleGhostAndVenueExact() public {
        Arm memory a = _armBundle(_order(false));
        _logArm(a, "A");
        _checkArm(a, "A");
        _logTables(a);
    }

    function _logTables(Arm memory a) internal view {
        for (uint256 k; k < 5; ++k) {
            string memory line = string.concat("A credit acct#", vm.toString(k));
            for (uint256 h; h < NH; ++h) {
                line = string.concat(
                    line, " h", vm.toString(h), "=", vm.toString(a.post.credit[h][k] - a.pre.credit[h][k])
                );
            }
            console2.log(line);
        }
        for (uint256 h; h < NH; ++h) {
            if (!LEND[h]) continue;
            for (uint256 k; k < 5; ++k) {
                if (a.pre.shares[h][k] == 0) continue;
                console2.log(
                    string.concat(
                        "A shares h",
                        vm.toString(h),
                        " acct#",
                        vm.toString(k),
                        " ",
                        vm.toString(a.pre.shares[h][k]),
                        " -> ",
                        vm.toString(a.post.shares[h][k])
                    )
                );
            }
        }
    }

    /// @notice Arm A, venue-record agreement only (no ghost booking): each handler's reported Q/R equals the venue's
    ///         own record of the leg (Swap event, Pool Withdraw event, DOC burn, aToken supply, reserve cash, MoC
    ///         native, pool balances, router balances). Separates the venue check from the booking ghost so each
    ///         mutant shows which check catches it.
    function test_15_armA_venueRecordsOnly() public {
        Arm memory a = _armBundle(_order(false));
        for (uint256 h; h < NH; ++h) {
            _eqv(a.legs.nEv[h], 1, "Avenue", "batchEvents", h, 0);
            _eqv(a.legs.qEv[h], a.q[h], "Avenue", "eventQ_vs_measuredBacking", h, 0);
            if (DEX[h]) {
                _eqv(a.legs.qSwap[h], a.legs.qEv[h], "Avenue", "swapWrbtcOut_vs_eventQ", h, 0);
                _eqv(a.legs.rSwap[h], a.legs.rEv[h], "Avenue", "swapStableIn_vs_eventR", h, 0);
                _eqv(a.legs.xOut[h], a.legs.xIn[h], "Avenue", "intermediateOut_vs_In", h, 0);
            } else {
                _eqv(a.legs.rBurn[h], a.legs.rEv[h], "Avenue", "docBurn_vs_eventR", h, 0);
            }
            if (LEND[h]) {
                _eqv(a.legs.rPool[h], a.legs.rEv[h], "Avenue", "poolWithdraw_vs_eventR", h, 0);
                _eqv(a.pre.cash[h] - a.post.cash[h], a.legs.rEv[h], "Avenue", "reserveCashOut_vs_eventR", h, 0);
                _eqv(
                    a.pre.scaledSupply[h] - a.post.scaledSupply[h],
                    a.pre.scaled[h] - a.post.scaled[h],
                    "Avenue",
                    "aTokenSupplyBurn_vs_handlerBurn",
                    h,
                    0
                );
            }
        }
        _checkVenues(a, "Avenue");
        _logVenue(a);
    }

    function _logVenue(Arm memory a) internal pure {
        for (uint256 h; h < NH; ++h) {
            console2.log(
                string.concat(
                    "venue h",
                    vm.toString(h),
                    " eventQ=",
                    vm.toString(a.legs.qEv[h]),
                    " swapWrbtcOut=",
                    vm.toString(a.legs.qSwap[h]),
                    " eventR=",
                    vm.toString(a.legs.rEv[h]),
                    " swapIn=",
                    vm.toString(a.legs.rSwap[h])
                )
            );
            console2.log(
                string.concat(
                    "   poolWithdraw=",
                    vm.toString(a.legs.rPool[h]),
                    " docBurn=",
                    vm.toString(a.legs.rBurn[h]),
                    " usdt0Intermediate out/in=",
                    vm.toString(a.legs.xOut[h]),
                    "/",
                    vm.toString(a.legs.xIn[h])
                )
            );
        }
        console2.log("MoC native out", a.pre.mocBal - a.post.mocBal, "commissions in", a.post.commBal - a.pre.commBal);
        console2.log("DOC burned", a.pre.docSupply - a.post.docSupply);
        console2.log("P3000 WRBTC out", a.pre.p3000W - a.post.p3000W, "USDT0 in", a.post.p3000U - a.pre.p3000U);
        console2.log("P500 USDRIF in", a.post.p500R - a.pre.p500R, "USDT0 out", a.pre.p500U - a.post.p500U);
    }

    /// @notice Arm B equals Arm A to the wei on every booked and venue quantity.
    function test_20_armB_sequenceEqualsBundle() public {
        uint256 snap = VMS.snapshotState();
        Arm memory a = _armBundle(_order(false));
        VMS.revertToState(snap);
        Arm memory b = _armSequence(_order(false));
        _logArm(b, "B");
        _checkArm(b, "B");
        _assertSnapEq(a.pre, b.pre, "pre(A)==pre(B)");
        _assertSnapEq(a.post, b.post, "A==B");
        for (uint256 h; h < NH; ++h) {
            _eqv(a.q[h], b.q[h], "A==B", "Q", h, 0);
            _eqv(a.qBot[h], b.qBot[h], "A==B", "botQuote", h, 0);
            _eqv(a.legs.rEv[h], b.legs.rEv[h], "A==B", "eventR", h, 0);
            _eqv(a.legs.qSwap[h], b.legs.qSwap[h], "A==B", "swapOut", h, 0);
            _eqv(a.legs.rPool[h], b.legs.rPool[h], "A==B", "poolWithdraw", h, 0);
            _eqv(a.legs.xIn[h], b.legs.xIn[h], "A==B", "intermediate", h, 0);
        }
        console2.log("bundle gas", a.gas, "sequence gas (sum)", b.gas);
    }

    /// @notice Arm C: reverse order. Ghost-exact under each handler's own Q; MoC and LayerBank legs identical to A.
    function test_30_armC_reverseOrderGhostExact() public {
        uint256 snap = VMS.snapshotState();
        Arm memory a = _armBundle(_order(false));
        VMS.revertToState(snap);
        Arm memory c = _armBundle(_order(true));
        _logArm(c, "C");
        _checkArm(c, "C");
        for (uint256 h; h < NH; ++h) {
            _eqv(c.legs.rEv[h], a.legs.rEv[h], "C vs A", "retrievedR", h, 0);
            if (LEND[h]) {
                _eqv(c.pre.scaled[h] - c.post.scaled[h], a.pre.scaled[h] - a.post.scaled[h], "C vs A", "S", h, 0);
                for (uint256 k; k < NA; ++k) {
                    _eqv(c.post.shares[h][k], a.post.shares[h][k], "C vs A", "shares", h, k);
                }
            }
            if (!DEX[h]) {
                _eqv(c.q[h], a.q[h], "C vs A", "mocQ", h, 0);
                for (uint256 k; k < NA; ++k) {
                    _eqv(c.post.credit[h][k], a.post.credit[h][k], "C vs A", "mocCredit", h, k);
                }
            } else {
                int256 d = int256(c.q[h]) - int256(a.q[h]);
                console2.log(string.concat("C-A dexQ h", vm.toString(h), " wei=", vm.toString(d)));
                console2.log(string.concat("   bps x100=", vm.toString(d * 1_000_000 / int256(a.q[h]))));
            }
        }
        for (uint256 i; i < a.post.schedBal.length; ++i) {
            _eqv(c.post.schedBal[i], a.post.schedBal[i], "C vs A", "scheduleBalance", i, 0);
            _eqv(c.post.schedAnchor[i], a.post.schedAnchor[i], "C vs A", "scheduleAnchor", i, 0);
        }
        // Sensitivity of the A==B comparator: the same comparator sees the order effect between A and C.
        uint256 nd = _countDiff(a.post, c.post);
        console2.log("comparator mismatches A vs C (expected > 0, Dex credits/WRBTC/pool only):", nd);
        assertGt(nd, 0, "comparator must detect the order-driven Dex differences");
    }

    function _countDiff(Snap memory a, Snap memory b) internal returns (uint256 n) {
        for (uint256 h; h < NH; ++h) {
            for (uint256 k; k < NA; ++k) {
                if (a.credit[h][k] != b.credit[h][k]) {
                    ++n;
                    if (!DEX[h]) n += 1_000_000; // a MoC credit difference would be a protocol bug: make it loud
                }
                if (a.shares[h][k] != b.shares[h][k]) n += 1_000_000;
            }
            if (a.wrbtc[h] != b.wrbtc[h]) ++n;
            if (a.nativeBal[h] != b.nativeBal[h]) n += 1_000_000;
            if (a.stable[h] != b.stable[h] || a.scaled[h] != b.scaled[h] || a.cash[h] != b.cash[h]) n += 1_000_000;
        }
        if (a.p3000W != b.p3000W) ++n;
        if (a.p3000U != b.p3000U) ++n;
        if (a.p500R != b.p500R) ++n;
        if (a.p500U != b.p500U) ++n;
        assertLt(n, 1_000_000, "A vs C differs outside the Dex legs");
    }

    /// @notice Arm D: the sixth batch fails its own minimum; the whole bundle reverts and every quantity is restored.
    ///         Same order as A: the sixth batch is USDT0 LayerBank (Dex), whose minimum is passed to SwapRouter02 as
    ///         amountOutMinimum, so the venue's own slippage require fires first.
    function test_40_armD_lateRevertRestoresEverything() public {
        _armD(_order(false), true);
    }

    /// @notice Arm D': reverse order, so the sixth batch is DOC idle (MoC, no venue minimum): PurchaseRbtc's own
    ///         BelowSwapperMinimum fires after MoC already paid, and the whole bundle still restores.
    function test_41_armD_lateRevertMocLeg() public {
        _armD(_order(true), false);
    }

    function _armD(uint256[] memory order, bool dexLast) internal {
        uint256[NH] memory qBot;
        IDcaManager.Batch[] memory bs = _quotedBatches(order, qBot);
        bs[NH - 1].minRbtcOut = qBot[order[NH - 1]] * 2;
        Snap memory pre = _snap();
        vm.prank(bot);
        try mgr.batchBuyRbtcAcrossHandlers(bs) {
            fail("bundle with an unattainable sixth minimum must revert");
        } catch (bytes memory err) {
            _checkDRevert(err, dexLast);
        }
        Snap memory post = _snap();
        _assertSnapEq(pre, post, dexLast ? "D" : "D'");
        // the first five batches alone still go through afterwards (the revert left nothing half-done)
        IDcaManager.Batch[] memory five = new IDcaManager.Batch[](NH - 1);
        for (uint256 k; k < NH - 1; ++k) {
            five[k] = bs[k];
        }
        vm.prank(bot);
        mgr.batchBuyRbtcAcrossHandlers(five);
    }

    function _checkDRevert(bytes memory err, bool dexLast) internal {
        bytes4 sel;
        assembly {
            sel := mload(add(err, 32))
        }
        if (dexLast) {
            assertEq(bytes32(sel), bytes32(bytes4(0x08c379a0)), "Error(string) from the router");
            bytes memory payload = new bytes(err.length - 4);
            for (uint256 i; i < payload.length; ++i) {
                payload[i] = err[i + 4];
            }
            string memory reason = abi.decode(payload, (string));
            console2.log("D revert reason:", reason);
            assertEq(reason, "Too little received", "router slippage require");
        } else {
            assertEq(bytes32(sel), bytes32(IPurchaseRbtc.PurchaseRbtc__BelowSwapperMinimum.selector), "handler minimum");
            console2.log("D' revert: PurchaseRbtc__BelowSwapperMinimum");
        }
    }

    /// @notice Claim arm: after Arm A every account withdraws over all six pairs; payouts equal credits and each
    ///         handler's backing falls by exactly what it paid; only bounded floor dust remains.
    function test_50_claimsPayCreditsExactly() public {
        Arm memory a = _armBundle(_order(false));
        _checkArm(a, "A");
        address[] memory toks = new address[](NH);
        uint256[] memory routes = new uint256[](NH);
        for (uint256 h; h < NH; ++h) {
            toks[h] = TOK[h];
            routes[h] = ROUTE[h];
        }
        Snap memory before = _snap();
        uint256[NH] memory paid;
        _flushLogs();
        for (uint256 k; k < NA; ++k) {
            uint256 due;
            for (uint256 h; h < NH; ++h) {
                due += before.credit[h][k];
            }
            if (due == 0) continue;
            uint256 b0 = ACC[k].balance;
            vm.prank(ACC[k]);
            mgr.withdrawAllAccumulatedRbtc(toks, routes);
            _eqv(ACC[k].balance - b0, due, "claim", "payout_vs_credits", k, 0);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == SIG_RBTC_WITHDRAWN) {
                uint256 h = _hi(logs[i].emitter);
                require(h < NH, "withdrawn event from non-handler");
                paid[h] += abi.decode(logs[i].data, (uint256));
            }
        }
        Snap memory afterAll = _snap();
        for (uint256 h; h < NH; ++h) {
            uint256 credited;
            for (uint256 k; k < NA; ++k) {
                credited += before.credit[h][k];
                _eqv(afterAll.credit[h][k], 0, "claim", "creditLeft", h, k);
            }
            _eqv(paid[h], credited, "claim", "paidEvents_vs_credits", h, 0);
            uint256 b0 = DEX[h] ? before.wrbtc[h] : before.nativeBal[h];
            uint256 b1 = DEX[h] ? afterAll.wrbtc[h] : afterAll.nativeBal[h];
            _eqv(b0 - b1, paid[h], "claim", "backingDrop_vs_paid", h, 0);
            if (DEX[h]) _eqv(afterAll.nativeBal[h], 0, "claim", "dexNativeAfterUnwrap", h, 0);
            // residual = round-0 dust + arm-A dust: at most (rows+1) per batch
            assertLe(b1, (1 + 1) + (buyer[h].length + 1), "residual backing above floor-dust bound");
            console2.log(
                string.concat("claim h", vm.toString(h), " paid=", vm.toString(paid[h]), " residual=", vm.toString(b1))
            );
        }
    }
}
