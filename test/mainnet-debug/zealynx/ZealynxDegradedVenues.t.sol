// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/**
 * Zealynx fork matrix: every user and keeper path with a venue or the oracle in a degraded state.
 *
 * Stack: DeployFinal._mainnetConfig() deployed on a pinned Rootstock fork (six launch handlers).
 * Users (per handler h, one schedule each, purchase P):
 *   U0  A: deposit 3P-1, bought once while healthy -> holds an rBTC credit and balance 2P-1 (top-up probe)
 *   U1  B: deposit 3P, never bought -> the purchase row
 *   U2  C: deposit 2P -> withdrawToken / withdrawTokenAndInterest
 *   U3  D: deposit 2P -> deleteDcaSchedule
 *   U4  E: deposit 2P -> withdrawLendingShares, then the user's own Pool.withdraw
 * After the healthy round the clock moves 30 days (no block roll) so lending interest is material.
 *
 * For each state: apply it once, snapshot, then for each (handler, path) run the path from the snapshot and
 * classify: OK (value and books checked) or REVERT(reason). A success is checked against:
 *   - purchase: rBTC credited vs the healthy-state baseline for the same row (BADPRICE if > 1% worse);
 *   - withdraw / delete: stablecoin received >= amount owed - 1 wei (SHORT otherwise);
 *   - claim: native received == credit;
 *   - shares: aToken scaled received >= booked - 1;
 *   - books after every success: idle cash >= ledger, handler scaled aTokens >= booked shares,
 *     every lending user's share value + 2 >= locked principal, rBTC backing >= credits.
 * Purchase modes: Q = the bot's healthy quote less 50 bps (quote taken, then the venue degrades before
 * inclusion), F = a fresh quote in the degraded state less 50 bps, Z = zero minimum.
 *
 * A BADPRICE on F or Z is classified KNOWN when it is inside an accepted bound: any MoC fill (PASHOV-L21,
 * KRAIT-C-15: MoC pays at its own oracle) and a Dex fill no worse than -350 bps against the healthy baseline
 * (fill down to the 97% oracle floor; PASHOV-L03, whose bot-side control is the 200 bps reference check).
 * A BADPRICE on Q (the pre-degradation quote) is never accepted. Everything else that fails a check is HARM and
 * fails the test.
 */
import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";
import {IPurchaseRbtc} from "../../../src/interfaces/IPurchaseRbtc.sol";
import {IPurchaseUniswap} from "../../../src/interfaces/IPurchaseUniswap.sol";
import {ILendingHandler} from "../../../src/interfaces/ILendingHandler.sol";
import {IUniswapV3SwapRouter} from "../../../src/interfaces/IUniswapV3SwapRouter.sol";

interface IQuoterDV {
    function quoteExactInput(bytes memory path, uint256 amountIn)
        external
        returns (uint256 amountOut, uint160[] memory, uint32[] memory, uint256 gasEstimate);
}

interface IMocStateDV {
    function docsToBtc(uint256) external view returns (uint256);
    function state() external view returns (uint8);
    function globalCoverage() external view returns (uint256);
    function freeDoc() external view returns (uint256);
    function setLiquidationEnabled(bool) external;
    function setProtected(uint256) external;
    function liquidationEnabled() external view returns (bool);
}

interface IMocInrateDV {
    function REDEEM_DOC_FEES_RBTC() external view returns (uint8);
    function calcCommissionValue(uint256 rbtcAmount, uint8 txType) external view returns (uint256);
    function setCommissionRateByTxType(uint8 txType, uint256 value) external;
}

interface IMocDV {
    function pause() external;
    function paused() external view returns (bool);
    function stopper() external view returns (address);
    function governor() external view returns (address);
    function evalLiquidation() external;
    function redeemAllDoc() external;
}

interface IOracleDV {
    function peek() external view returns (bytes32, bool);
    function getPriceInfo() external view returns (uint256, bool, uint256);
}

interface IPoolDV {
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function getReserveNormalizedIncome(address asset) external view returns (uint256);
    function getConfiguration(address asset) external view returns (uint256);
    function ADDRESSES_PROVIDER() external view returns (address);
}

interface IProviderDV {
    function getACLManager() external view returns (address);
    function getACLAdmin() external view returns (address);
    function getPoolConfigurator() external view returns (address);
}

interface IAclDV {
    function addPoolAdmin(address) external;
}

interface IConfiguratorDV {
    function setReservePause(address asset, bool paused) external;
    function setReserveFreeze(address asset, bool freeze) external;
    function setReserveActive(address asset, bool active) external;
    function setSupplyCap(address asset, uint256 newSupplyCap) external;
}

interface IATokenDV {
    function scaledBalanceOf(address) external view returns (uint256);
}

interface IUniPoolDV {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function liquidity() external view returns (uint128);
}

interface IVmStateDV {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

contract ZealynxDegradedVenuesDeployer is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

contract ZealynxDegradedVenues is Test {
    uint256 internal constant FORK_BLOCK = 9_487_320;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant NH = 6;
    uint256 internal constant NU = 5;
    uint256 internal constant TOL_BPS = 50;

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
    address internal constant P3000 = 0xaeF6fABf3b0C9e5F9d6D5170AfC703A633479Bbd; // WRBTC(t0)/USDT0(t1) 0.30%
    address internal constant P500 = 0xD845702af381f0405661747a6a20bde0401A19d6; // USDRIF(t0)/USDT0(t1) 0.05%
    address internal constant LBPOOL = 0x526D06c65777eA6D56d7a1Dd47cD79230dDf72E9;
    address internal constant ADOC = 0x3F04280C66314b78E9712A41BF8C1A214460cAa2;
    address internal constant AUSDRIF = 0xc96fBD12bE56Dd565b258d243344bCf792A51128;
    address internal constant AUSDT0 = 0x6bE7d4cfCe825b106aa88F6916A412c5af230Ec0;
    address internal constant FEE_COLLECTOR = 0x3caB92C050514A0368D71815CAc42ad746350F16;
    uint256 internal constant RESERVES_SLOT = 52; // Pool._reserves (configuration is word 0), verified by cast

    IVmStateDV internal constant VMS = IVmStateDV(address(uint160(uint256(keccak256("hevm cheat code")))));

    // paths
    uint256 internal constant P_BUY_Q = 0;
    uint256 internal constant P_BUY_F = 1;
    uint256 internal constant P_BUY_Z = 2;
    uint256 internal constant P_WITHDRAW = 3;
    uint256 internal constant P_WITHDRAW_INT = 4;
    uint256 internal constant P_INTEREST = 5;
    uint256 internal constant P_TOPUP = 6;
    uint256 internal constant P_SHARES = 7;
    uint256 internal constant P_CLAIM = 8;
    uint256 internal constant P_DELETE = 9;
    uint256 internal constant P_DEPOSIT = 10;
    uint256 internal constant NP = 11;

    DeployFinal.FinalStack internal s;
    DcaManager internal mgr;
    address internal bot;
    address internal outsider;

    address[NH] internal H;
    address[NH] internal TOK;
    uint256[NH] internal ROUTE;
    bool[NH] internal LEND;
    bool[NH] internal DEX;
    address[NH] internal ATOK;
    uint256[NH] internal PA;
    string[NH] internal HN;
    string[NP] internal PN;
    address[NU][NH] internal U;
    uint64[NU][NH] internal SID;

    uint256[NH] internal qHealthy; // bot quote for the U1 row while healthy
    uint256[NH] internal baseCredit; // rBTC credited to U1 by a healthy Q purchase
    uint256 internal oraclePrice;
    uint256 internal oraclePub;

    string internal curState;
    uint256 internal harms;
    uint256 internal knowns;
    uint256 internal oks;
    uint256 internal reverts;
    string internal lastNote;
    uint256 internal tmpC0;
    uint256 internal tmpSb0;

    /*//////////////////////////////////////////////////////////////
                                 SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() public {
        if (WRBTC.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
        vm.txGasPrice(30_000_000); // the keeper's fixed gas price, under MoC maxGasPrice 30.3M (PASHOV-L19)
        bot = makeAddr("keeper");
        outsider = makeAddr("outsider");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(bot));
        vm.setEnv("LENDING_PROTOCOL", "layerbank");
        ZealynxDegradedVenuesDeployer hs = new ZealynxDegradedVenuesDeployer();
        s = hs.deployStack(hs.mainnetConfig());
        mgr = s.dcaManager;

        H = [s.docIdle, s.docLayerBank, s.usdrifIdle, s.usdrifLayerBank, s.usdt0Idle, s.usdt0LayerBank];
        TOK = [DOC, DOC, USDRIF, USDRIF, USDT0, USDT0];
        ROUTE = [uint256(0), 1, 0, 1, 0, 1];
        LEND = [false, true, false, true, false, true];
        DEX = [false, false, true, true, true, true];
        ATOK = [address(0), ADOC, address(0), AUSDRIF, address(0), AUSDT0];
        PA = [uint256(100e18), 100e18, 100e18, 100e18, 100e6, 100e6];
        HN = ["docIdle", "docLB", "usdrifIdle", "usdrifLB", "usdt0Idle", "usdt0LB"];
        PN = [
            "buyQ",
            "buyF",
            "buyZ",
            "withdraw",
            "withdrawInt",
            "interestAll",
            "topUp",
            "lendShares",
            "claim",
            "delete",
            "deposit"
        ];

        (oraclePrice,, oraclePub) = IOracleDV(ORACLE).getPriceInfo();

        for (uint256 h; h < NH; ++h) {
            for (uint256 k; k < NU; ++k) {
                U[h][k] = makeAddr(string.concat("u", vm.toString(h), "_", vm.toString(k)));
            }
            uint256 p = PA[h];
            SID[h][0] = _create(U[h][0], h, p, 3 * p - 1);
            SID[h][1] = _create(U[h][1], h, p, 3 * p);
            SID[h][2] = _create(U[h][2], h, p, 2 * p);
            SID[h][3] = _create(U[h][3], h, p, 2 * p);
            SID[h][4] = _create(U[h][4], h, p, 2 * p);
        }
        // Healthy round: buy U0's row on every handler with the honest bot minimum.
        for (uint256 h; h < NH; ++h) {
            uint256 q = _quote(h, PA[h]);
            vm.prank(bot);
            mgr.batchBuyRbtc(_batch(h, SID[h][0], q * (10_000 - TOL_BPS) / 10_000));
            assertGt(IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(U[h][0]), 0, "healthy credit");
        }
        // Thirty days pass (clock only; the oracle validity is block-based and stays fresh).
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256[NH] memory credits;
        for (uint256 h; h < NH; ++h) {
            qHealthy[h] = _quote(h, PA[h]);
            uint256 snap = VMS.snapshotState();
            uint256 c0 = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(U[h][1]);
            vm.prank(bot);
            mgr.batchBuyRbtc(_batch(h, SID[h][1], qHealthy[h] * (10_000 - TOL_BPS) / 10_000));
            credits[h] = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(U[h][1]) - c0;
            VMS.revertToState(snap); // also reverts this contract's storage: keep the result in memory
        }
        for (uint256 h; h < NH; ++h) {
            baseCredit[h] = credits[h];
            console2.log(
                string.concat(
                    "BASE|", HN[h], "|qHealthy=", vm.toString(qHealthy[h]), " credit=", vm.toString(credits[h])
                )
            );
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 TESTS
    //////////////////////////////////////////////////////////////*/

    function test_00_healthyBaseline() public {
        _runState("HEALTHY", 0);
        _finish(true);
    }

    function test_10_oracleStates() public {
        _runState("ORACLE_STALE_ROLL25", 1);
        _runState("ORACLE_INVALID_FLAG", 2);
        _runState("ORACLE_ZERO_VALID", 3);
        _runState("ORACLE_HIGH_x10", 4);
        _runState("ORACLE_LOW_div10", 5);
        _runState("ORACLE_LOW_half", 6);
        _runState("ORACLE_8DEC_DEXFEED", 7);
        _runState("ORACLE_PEEK_STALE_ONLY", 8);
        _finish(false);
    }

    function test_20_mocStates() public {
        _runState("MOC_PAUSED", 20);
        _runState("MOC_PROTECTION_MODE", 21);
        _runState("MOC_LIQUIDATED", 22);
        _runState("MOC_COMMISSION_5PCT", 23);
        _runState("MOC_FREEDOC_SHORT_50", 24);
        _finish(false);
    }

    function test_30_layerBankStates() public {
        _runState("LB_PAUSED", 30);
        _runState("LB_FROZEN", 31);
        _runState("LB_INACTIVE_SIMULATED", 32);
        _runState("LB_SUPPLY_CAP_FULL", 33);
        _runState("LB_INDEX_PLUS_365D", 34);
        _runState("LB_PAUSED_30D_UNPAUSED", 35);
        _finish(false);
    }

    function test_40_uniswapStates() public {
        _runState("UNI_ADVERSE_4k_INSIDE_FLOOR", 45);
        _runState("UNI_ADVERSE_10k", 40);
        _runState("UNI_ADVERSE_100k", 41);
        _runState("UNI_FAVOURABLE_2BTC", 42);
        _runState("UNI_OUT_OF_RANGE", 43);
        _runState("UNI_HOP_EMPTY_P500", 44);
        _finish(false);
    }

    function test_60_liquidatedDocUserRedeems() public {
        // MoC liquidation (governance enables it; a price crash; anyone calls evalLiquidation), then a BitChill DOC
        // user exits through BitChill and redeems the DOC at MoC as any direct holder would.
        _apply(22);
        assertEq(uint256(IMocStateDV(MOC_STATE).state()), 0, "liquidated");
        for (uint256 h; h < 2; ++h) {
            address u = U[h][3];
            uint256 d0 = IERC20(DOC).balanceOf(u);
            vm.prank(u);
            mgr.deleteDcaSchedule(DOC, SID[h][3], 0);
            uint256 got = IERC20(DOC).balanceOf(u) - d0;
            uint256 n0 = u.balance;
            vm.prank(u);
            IMocDV(MOC).redeemAllDoc();
            uint256 rbtc = u.balance - n0;
            console2.log(
                string.concat(
                    "LIQEXIT|",
                    HN[h],
                    "|DOC out=",
                    vm.toString(got),
                    " redeemAllDoc rBTC=",
                    vm.toString(rbtc),
                    " DOC left=",
                    vm.toString(IERC20(DOC).balanceOf(u))
                )
            );
            assertGe(got + 1, 2 * PA[h], "DOC exit");
            assertGt(rbtc, 0, "holder redemption");
            assertEq(IERC20(DOC).balanceOf(u), 0, "all DOC redeemed");
        }
    }

    function test_50_setReserveActiveRefused() public {
        // Reachability of an inactive reserve while BitChill holds supply: the real configurator call.
        IConfiguratorDV c = _lbAdmin();
        for (uint256 i; i < 3; ++i) {
            address a = i == 0 ? DOC : (i == 1 ? USDRIF : USDT0);
            try c.setReserveActive(a, false) {
                console2.log("SETACTIVE|", vm.toString(a), "|OK (deactivated)");
            } catch (bytes memory e) {
                console2.log("SETACTIVE|", vm.toString(a), "|", _reason(e));
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                               STATE DRIVER
    //////////////////////////////////////////////////////////////*/

    function _runState(string memory name, uint256 st) internal {
        uint256 base = VMS.snapshotState();
        curState = name;
        _apply(st);
        _logStateFacts();
        uint256 applied = VMS.snapshotState();
        // Snapshot reverts also reset this contract's counters, so carry the per-state tallies in memory.
        uint256[4] memory prior = [oks, reverts, knowns, harms];
        uint256[4] memory acc;
        for (uint256 h; h < NH; ++h) {
            for (uint256 p; p < NP; ++p) {
                _runPath(h, p);
                acc[0] += oks - prior[0];
                acc[1] += reverts - prior[1];
                acc[2] += knowns - prior[2];
                acc[3] += harms - prior[3];
                VMS.revertToState(applied);
            }
        }
        VMS.revertToState(base);
        vm.clearMockedCalls();
        oks += acc[0];
        reverts += acc[1];
        knowns += acc[2];
        harms += acc[3];
    }

    function _finish(bool expectAllOk) internal {
        console2.log(
            string.concat(
                "SUMMARY|ok=",
                vm.toString(oks),
                "|revert=",
                vm.toString(reverts),
                "|known=",
                vm.toString(knowns),
                "|harm=",
                vm.toString(harms)
            )
        );
        assertEq(harms, 0, "unaccepted harm in a degraded state");
        if (expectAllOk) assertEq(reverts, 0, "healthy baseline should not revert");
    }

    function _logStateFacts() internal view {
        (uint256 p, bool v, uint256 lp) = IOracleDV(ORACLE).getPriceInfo();
        (bytes32 pk, bool has) = IOracleDV(ORACLE).peek();
        string memory moc;
        try IMocStateDV(MOC_STATE).state() returns (uint8 x) {
            moc = string.concat("mocState=", vm.toString(uint256(x)));
        } catch {
            moc = "mocState=REVERT";
        }
        try IMocStateDV(MOC_STATE).globalCoverage() returns (uint256 cov) {
            moc = string.concat(moc, " cov=", vm.toString(cov));
        } catch {
            moc = string.concat(moc, " cov=REVERT");
        }
        console2.log(
            string.concat(
                "STATE|",
                curState,
                "|block=",
                vm.toString(block.number),
                " priceInfo=",
                vm.toString(p),
                "/",
                v ? "valid" : "INVALID",
                "/pub",
                vm.toString(lp),
                " peek=",
                vm.toString(uint256(pk)),
                "/",
                has ? "has" : "NO",
                " ",
                moc,
                " mocPaused=",
                IMocDV(MOC).paused() ? "1" : "0"
            )
        );
    }

    /*//////////////////////////////////////////////////////////////
                                 STATES
    //////////////////////////////////////////////////////////////*/

    function _apply(uint256 st) internal {
        if (st == 0) return;
        // ---- oracle (shared by MoC peek() and the Dex floor getPriceInfo()) ----
        if (st == 1) {
            vm.roll(vm.getBlockNumber() + 25); // no publication for 25 blocks (validity period is 20)
        } else if (st == 2) {
            _mockOracle(oraclePrice, false, true);
        } else if (st == 3) {
            _mockOracle(0, true, true);
        } else if (st == 4) {
            _mockOracle(oraclePrice * 10, true, true);
        } else if (st == 5) {
            _mockOracle(oraclePrice / 10, true, true);
        } else if (st == 6) {
            _mockOracle(oraclePrice / 2, true, true);
        } else if (st == 7) {
            // misconfiguration: the Dex floor's feed reports 8 decimals; MoC's peek untouched
            vm.mockCall(
                ORACLE,
                abi.encodeWithSelector(IOracleDV.getPriceInfo.selector),
                abi.encode(oraclePrice / 1e10, true, oraclePub)
            );
        } else if (st == 8) {
            // divergence: getPriceInfo valid, peek reports no price (wrapper-side staleness on MoC only)
            vm.mockCall(
                ORACLE, abi.encodeWithSelector(IOracleDV.peek.selector), abi.encode(bytes32(oraclePrice), false)
            );
        }
        // ---- Money on Chain ----
        else if (st == 20) {
            vm.prank(IMocDV(MOC).stopper());
            IMocDV(MOC).pause();
        } else if (st == 21) {
            _mocChanger();
            IMocStateDV(MOC_STATE).setProtected(6e18); // coverage 4.94 < 6 -> protection mode at a fair price
        } else if (st == 22) {
            _mocChanger();
            IMocStateDV(MOC_STATE).setLiquidationEnabled(true);
            _mockOracle(oraclePrice / 5, true, true); // coverage ~0.99 < liq 1.04
            vm.prank(outsider);
            IMocDV(MOC).evalLiquidation();
            vm.clearMockedCalls(); // price recovers; liquidation is terminal
            console2.log("LIQ|state after evalLiquidation:", uint256(IMocStateDV(MOC_STATE).state()));
        } else if (st == 23) {
            _mocChanger();
            IMocInrateDV(MOC_INRATE).setCommissionRateByTxType(IMocInrateDV(MOC_INRATE).REDEEM_DOC_FEES_RBTC(), 5e16);
        } else if (st == 24) {
            // PASHOV-L20 (known): MoC redeems at most freeDoc; 50 DOC free against a 100 DOC row
            vm.mockCall(MOC_STATE, abi.encodeWithSelector(IMocStateDV.freeDoc.selector), abi.encode(uint256(50e18)));
        }
        // ---- LayerBank ----
        else if (st == 30) {
            IConfiguratorDV c = _lbAdmin();
            c.setReservePause(DOC, true);
            c.setReservePause(USDRIF, true);
            c.setReservePause(USDT0, true);
        } else if (st == 31) {
            IConfiguratorDV c = _lbAdmin();
            c.setReserveFreeze(DOC, true);
            c.setReserveFreeze(USDRIF, true);
            c.setReserveFreeze(USDT0, true);
        } else if (st == 32) {
            // unreachable through the configurator while suppliers exist (test_50); simulated by a storage write
            _clearActiveBit(DOC);
            _clearActiveBit(USDRIF);
            _clearActiveBit(USDT0);
        } else if (st == 33) {
            IConfiguratorDV c = _lbAdmin();
            c.setSupplyCap(DOC, 1);
            c.setSupplyCap(USDRIF, 1);
            c.setSupplyCap(USDT0, 1);
        } else if (st == 34) {
            vm.warp(vm.getBlockTimestamp() + 365 days);
        } else if (st == 35) {
            IConfiguratorDV c = _lbAdmin();
            c.setReservePause(DOC, true);
            c.setReservePause(USDRIF, true);
            c.setReservePause(USDT0, true);
            uint256[3] memory during;
            during[0] = IPoolDV(LBPOOL).getReserveNormalizedIncome(DOC);
            vm.warp(vm.getBlockTimestamp() + 30 days);
            during[1] = IPoolDV(LBPOOL).getReserveNormalizedIncome(DOC);
            c.setReservePause(DOC, false);
            c.setReservePause(USDRIF, false);
            c.setReservePause(USDT0, false);
            during[2] = IPoolDV(LBPOOL).getReserveNormalizedIncome(DOC);
            console2.log("LBPAUSE|DOC index at pause / after 30d paused (view) / after unpause:");
            console2.log(during[0], during[1], during[2]);
        }
        // ---- Uniswap V3 ----
        else if (st == 40) {
            _outsiderSwap(USDT0, 3000, WRBTC, 10_000e6);
        } else if (st == 41) {
            _outsiderSwap(USDT0, 3000, WRBTC, 100_000e6);
        } else if (st == 42) {
            _outsiderSwap(WRBTC, 3000, USDT0, 2e18);
        } else if (st == 43) {
            _outsiderSwap(USDT0, 3000, WRBTC, 50_000_000e6);
        } else if (st == 44) {
            _outsiderSwap(USDRIF, 500, USDT0, 50_000_000e18);
        } else if (st == 45) {
            _outsiderSwap(USDT0, 3000, WRBTC, 4_000e6);
        } else {
            revert("unknown state");
        }
    }

    function _mockOracle(uint256 price, bool valid, bool both) internal {
        vm.mockCall(
            ORACLE, abi.encodeWithSelector(IOracleDV.getPriceInfo.selector), abi.encode(price, valid, oraclePub)
        );
        if (both) {
            vm.mockCall(ORACLE, abi.encodeWithSelector(IOracleDV.peek.selector), abi.encode(bytes32(price), valid));
        }
    }

    /// @dev Privileged MoC governance stand-in: the governor authorises this test contract as the changer.
    function _mocChanger() internal {
        address gov = IMocDV(MOC).governor();
        vm.mockCall(gov, abi.encodeWithSignature("isAuthorizedChanger(address)", address(this)), abi.encode(true));
    }

    /// @dev Privileged LayerBank governance stand-in: the live ACLManager answers that this test holds the pool,
    ///      emergency and risk admin roles (the provider's recorded ACL admin no longer holds DEFAULT_ADMIN at this
    ///      block). The live PoolConfigurator then executes the real configuration change.
    function _lbAdmin() internal returns (IConfiguratorDV) {
        IProviderDV prov = IProviderDV(IPoolDV(LBPOOL).ADDRESSES_PROVIDER());
        address acl = prov.getACLManager();
        vm.mockCall(acl, abi.encodeWithSignature("isPoolAdmin(address)", address(this)), abi.encode(true));
        vm.mockCall(acl, abi.encodeWithSignature("isEmergencyAdmin(address)", address(this)), abi.encode(true));
        vm.mockCall(acl, abi.encodeWithSignature("isRiskAdmin(address)", address(this)), abi.encode(true));
        return IConfiguratorDV(prov.getPoolConfigurator());
    }

    function _clearActiveBit(address asset) internal {
        bytes32 slot = keccak256(abi.encode(asset, RESERVES_SLOT));
        uint256 cfg = uint256(vm.load(LBPOOL, slot));
        require(cfg == IPoolDV(LBPOOL).getConfiguration(asset), "reserve slot");
        vm.store(LBPOOL, slot, bytes32(cfg & ~(uint256(1) << 56)));
    }

    function _outsiderSwap(address tin, uint24 fee, address tout, uint256 amount) internal {
        (uint160 s0,,,,,,) = IUniPoolDV(fee == 3000 ? P3000 : P500).slot0();
        deal(tin, outsider, amount);
        vm.startPrank(outsider);
        IERC20(tin).approve(ROUTER, amount);
        uint256 spentBefore = IERC20(tin).balanceOf(outsider);
        uint256 out = IUniswapV3SwapRouter(ROUTER)
            .exactInput(
                IUniswapV3SwapRouter.ExactInputParams({
                    path: abi.encodePacked(tin, fee, tout), recipient: outsider, amountIn: amount, amountOutMinimum: 0
                })
            );
        vm.stopPrank();
        (uint160 s1,,,,,,) = IUniPoolDV(fee == 3000 ? P3000 : P500).slot0();
        console2.log(
            string.concat(
                "UNIMOVE|",
                curState,
                "|in=",
                vm.toString(spentBefore - IERC20(tin).balanceOf(outsider)),
                " out=",
                vm.toString(out),
                " sqrtP ",
                vm.toString(uint256(s0)),
                " -> ",
                vm.toString(uint256(s1)),
                " liq=",
                vm.toString(uint256(IUniPoolDV(fee == 3000 ? P3000 : P500).liquidity()))
            )
        );
    }

    /*//////////////////////////////////////////////////////////////
                                  PATHS
    //////////////////////////////////////////////////////////////*/

    function _runPath(uint256 h, uint256 p) internal {
        lastNote = "";
        if (!LEND[h] && (p == P_WITHDRAW_INT || p == P_INTEREST || p == P_TOPUP || p == P_SHARES)) {
            return; // idle route: not a lending path
        }
        if (p <= P_BUY_Z) return _pathBuy(h, p);
        if (p == P_WITHDRAW || p == P_WITHDRAW_INT) return _pathWithdraw(h, p);
        if (p == P_INTEREST) return _pathInterest(h);
        if (p == P_TOPUP) return _pathTopUp(h);
        if (p == P_SHARES) return _pathShares(h);
        if (p == P_CLAIM) return _pathClaim(h);
        if (p == P_DELETE) return _pathDelete(h);
        if (p == P_DEPOSIT) return _pathDeposit(h);
    }

    function _pathBuy(uint256 h, uint256 mode) internal {
        uint256 minOut;
        if (mode == P_BUY_Q) {
            minOut = qHealthy[h] * (10_000 - TOL_BPS) / 10_000;
        } else if (mode == P_BUY_F) {
            (bool okq, uint256 q) = _tryQuote(h, PA[h]);
            if (!okq) return _record(h, mode, "NOQUOTE (bot cannot quote; no batch sent)", 1);
            minOut = q * (10_000 - TOL_BPS) / 10_000;
        }
        tmpC0 = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(U[h][1]);
        tmpSb0 = IERC20(TOK[h]).balanceOf(H[h]);
        IDcaManager.Batch memory b = _batch(h, SID[h][1], minOut);
        vm.prank(bot);
        try mgr.batchBuyRbtc(b) {
            _checkBuy(h, mode);
        } catch (bytes memory e) {
            _record(h, mode, _reason(e), 1);
        }
    }

    function _checkBuy(uint256 h, uint256 mode) internal {
        uint256 got = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(U[h][1]) - tmpC0;
        int256 dBps = (int256(got) - int256(baseCredit[h])) * 10_000 / int256(baseCredit[h]);
        string memory note = string.concat("OK credit=", vm.toString(got), " vsHealthy=", vm.toString(dBps), "bps");
        uint256 bal = mgr.getDcaSchedule(TOK[h], SID[h][1]).tokenBalance;
        if (bal != 2 * PA[h]) return _harm(h, mode, string.concat(note, " LEDGER bal=", vm.toString(bal)));
        // exact spend: an idle handler's cash falls by P; a lending handler spends everything it redeemed
        uint256 sb1 = IERC20(TOK[h]).balanceOf(H[h]);
        bool exact = LEND[h] ? sb1 == tmpSb0 : tmpSb0 >= sb1 && tmpSb0 - sb1 == PA[h];
        if (!exact) {
            return
                _harm(
                    h, mode, string.concat(note, " UNSPENT handlerCash ", vm.toString(tmpSb0), "->", vm.toString(sb1))
                );
        }
        if (!_books(h)) return _harm(h, mode, string.concat(note, " BOOKS ", lastNote));
        if (dBps < -100) {
            // a worse fill than the healthy baseline
            // Known: MoC fills at whatever MoC pays with a zero or freshly quoted minimum (PASHOV-L21, KRAIT-C-15);
            // Dex fills with a zero or post-move fresh minimum down to the 97% floor (PASHOV-L03).
            // A fill below the minimum the keeper quoted before the degradation (mode Q) is never accepted.
            bool known = mode != P_BUY_Q && (!DEX[h] || dBps >= -350);
            if (known) return _record(h, mode, string.concat(note, " BADPRICE(known: PASHOV-L21/PASHOV-L03)"), 2);
            return _harm(h, mode, string.concat(note, " BADPRICE"));
        }
        _record(h, mode, note, 0);
    }

    function _pathWithdraw(uint256 h, uint256 p) internal {
        address u = U[h][2];
        uint256 b0 = IERC20(TOK[h]).balanceOf(u);
        uint256 owed = PA[h] / 2 + (p == P_WITHDRAW_INT ? _interestView(h, u, 2 * PA[h]) : 0);
        (bool ok, bytes memory err) = _callWithdraw(h, p, u);
        if (!ok) return _record(h, p, _reason(err), 1);
        _checkWithdraw(h, p, IERC20(TOK[h]).balanceOf(u) - b0, owed);
    }

    function _callWithdraw(uint256 h, uint256 p, address u) internal returns (bool ok, bytes memory err) {
        vm.prank(u);
        if (p == P_WITHDRAW) {
            try mgr.withdrawToken(TOK[h], SID[h][2], PA[h] / 2) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        } else {
            try mgr.withdrawTokenAndInterest(TOK[h], SID[h][2], PA[h] / 2) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        }
    }

    function _checkWithdraw(uint256 h, uint256 p, uint256 got, uint256 owed) internal {
        string memory note = string.concat("OK got=", vm.toString(got), " owed~", vm.toString(owed));
        if (got + 1 < PA[h] / 2) return _harm(h, p, string.concat(note, " SHORT"));
        if (got + 2 < owed) return _harm(h, p, string.concat(note, " SHORT_INTEREST"));
        if (mgr.getDcaSchedule(TOK[h], SID[h][2]).tokenBalance != 2 * PA[h] - PA[h] / 2) {
            return _harm(h, p, string.concat(note, " LEDGER"));
        }
        if (!_books(h)) return _harm(h, p, string.concat(note, " BOOKS ", lastNote));
        _record(h, p, note, 0);
    }

    function _pathInterest(uint256 h) internal {
        address u = U[h][0];
        uint256 locked = 2 * PA[h] - 1;
        uint256 i0 = _interestView(h, u, locked);
        uint256 b0 = IERC20(TOK[h]).balanceOf(u);
        address[] memory toks = new address[](1);
        uint256[] memory routes = new uint256[](1);
        toks[0] = TOK[h];
        routes[0] = ROUTE[h];
        vm.prank(u);
        try mgr.withdrawAllAccumulatedInterest(toks, routes) {
            uint256 got = IERC20(TOK[h]).balanceOf(u) - b0;
            string memory note = string.concat("OK got=", vm.toString(got), " quoted=", vm.toString(i0));
            if (got > i0 + 1) return _harm(h, P_INTEREST, string.concat(note, " OVERPAID"));
            if (!_books(h)) return _harm(h, P_INTEREST, string.concat(note, " BOOKS ", lastNote));
            _record(h, P_INTEREST, note, 0);
        } catch (bytes memory e) {
            _record(h, P_INTEREST, _reason(e), 1);
        }
    }

    function _pathTopUp(uint256 h) internal {
        address u = U[h][0];
        vm.prank(u);
        try mgr.topUpFromInterest(TOK[h], SID[h][0], 1) {
            uint256 bal = mgr.getDcaSchedule(TOK[h], SID[h][0]).tokenBalance;
            string memory note = string.concat("OK bal=", vm.toString(bal));
            if (bal != 2 * PA[h]) return _harm(h, P_TOPUP, string.concat(note, " LEDGER"));
            if (!_books(h)) return _harm(h, P_TOPUP, string.concat(note, " UNBACKED ", lastNote));
            _record(h, P_TOPUP, note, 0);
        } catch (bytes memory e) {
            _record(h, P_TOPUP, _reason(e), 1);
        }
    }

    function _pathShares(uint256 h) internal {
        address u = U[h][4];
        uint256 booked = ILendingHandler(H[h]).getUserShares(u);
        uint256 a0 = IATokenDV(ATOK[h]).scaledBalanceOf(u);
        vm.prank(u);
        try mgr.withdrawLendingShares(TOK[h], ROUTE[h]) {
            uint256 got = IATokenDV(ATOK[h]).scaledBalanceOf(u) - a0;
            string memory note = string.concat("OK scaled=", vm.toString(got), "/", vm.toString(booked));
            if (got + 1 < booked) return _harm(h, P_SHARES, string.concat(note, " SHORT"));
            if (!_books(h)) return _harm(h, P_SHARES, string.concat(note, " BOOKS ", lastNote));
            // the user's own redemption at the venue
            uint256 s0 = IERC20(TOK[h]).balanceOf(u);
            vm.prank(u);
            try IPoolDV(LBPOOL).withdraw(TOK[h], type(uint256).max, u) {
                note = string.concat(note, " userRedeem=", vm.toString(IERC20(TOK[h]).balanceOf(u) - s0));
            } catch (bytes memory e) {
                note = string.concat(note, " userRedeem=", _reason(e));
            }
            _record(h, P_SHARES, note, 0);
        } catch (bytes memory e) {
            _record(h, P_SHARES, _reason(e), 1);
        }
    }

    function _pathClaim(uint256 h) internal {
        address u = U[h][0];
        uint256 credit = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(u);
        uint256 n0 = u.balance;
        address[] memory toks = new address[](1);
        uint256[] memory routes = new uint256[](1);
        toks[0] = TOK[h];
        routes[0] = ROUTE[h];
        vm.prank(u);
        try mgr.withdrawAllAccumulatedRbtc(toks, routes) {
            uint256 got = u.balance - n0;
            string memory note = string.concat("OK got=", vm.toString(got), " credit=", vm.toString(credit));
            if (got != credit) return _harm(h, P_CLAIM, string.concat(note, " MISMATCH"));
            if (!_books(h)) return _harm(h, P_CLAIM, string.concat(note, " BOOKS ", lastNote));
            _record(h, P_CLAIM, note, 0);
        } catch (bytes memory e) {
            _record(h, P_CLAIM, _reason(e), 1);
        }
    }

    function _pathDelete(uint256 h) internal {
        address u = U[h][3];
        uint256 b0 = IERC20(TOK[h]).balanceOf(u);
        vm.prank(u);
        try mgr.deleteDcaSchedule(TOK[h], SID[h][3], 0) {
            uint256 got = IERC20(TOK[h]).balanceOf(u) - b0;
            string memory note = string.concat("OK got=", vm.toString(got));
            if (got + 1 < 2 * PA[h]) return _harm(h, P_DELETE, string.concat(note, " SHORT"));
            if (!_books(h)) return _harm(h, P_DELETE, string.concat(note, " BOOKS ", lastNote));
            _record(h, P_DELETE, note, 0);
        } catch (bytes memory e) {
            _record(h, P_DELETE, _reason(e), 1);
        }
    }

    function _pathDeposit(uint256 h) internal {
        address u = U[h][2];
        uint256 amt = PA[h];
        deal(TOK[h], u, amt);
        vm.prank(u);
        IERC20(TOK[h]).approve(H[h], amt);
        vm.prank(u);
        try mgr.depositToken(TOK[h], SID[h][2], amt) {
            string memory note = "OK";
            if (mgr.getDcaSchedule(TOK[h], SID[h][2]).tokenBalance != 3 * amt) {
                return _harm(h, P_DEPOSIT, "OK LEDGER");
            }
            if (!_books(h)) return _harm(h, P_DEPOSIT, string.concat(note, " BOOKS ", lastNote));
            _record(h, P_DEPOSIT, note, 0);
        } catch (bytes memory e) {
            _record(h, P_DEPOSIT, _reason(e), 1);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 CHECKS
    //////////////////////////////////////////////////////////////*/

    /// @dev Handler-level conservation after a successful path.
    function _books(uint256 h) internal returns (bool) {
        uint256 sumBal;
        uint256 sumShares;
        uint256 sumCred = IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(FEE_COLLECTOR);
        uint256 rate = LEND[h] ? IPoolDV(LBPOOL).getReserveNormalizedIncome(TOK[h]) : 0;
        for (uint256 k; k < NU; ++k) {
            address u = U[h][k];
            (, IDcaManager.DcaSchedule[] memory sch) = mgr.getDcaSchedules(u, TOK[h]);
            uint256 locked;
            for (uint256 j; j < sch.length; ++j) {
                locked += sch[j].tokenBalance;
            }
            sumBal += locked;
            sumCred += IPurchaseRbtc(H[h]).getAccumulatedRbtcBalance(u);
            if (LEND[h]) {
                uint256 sh = ILendingHandler(H[h]).getUserShares(u);
                sumShares += sh;
                if (sh * rate / RAY + 2 < locked) {
                    lastNote = string.concat("user", vm.toString(k), " shareValue<principal");
                    return false;
                }
            }
        }
        if (!LEND[h] && IERC20(TOK[h]).balanceOf(H[h]) < sumBal) {
            lastNote = "idle cash < ledger";
            return false;
        }
        if (LEND[h] && IATokenDV(ATOK[h]).scaledBalanceOf(H[h]) < sumShares) {
            lastNote = "handler aTokens < booked shares";
            return false;
        }
        uint256 backing = DEX[h] ? IERC20(WRBTC).balanceOf(H[h]) : H[h].balance;
        if (backing < sumCred) {
            lastNote = "rBTC backing < credits";
            return false;
        }
        return true;
    }

    function _record(uint256 h, uint256 p, string memory outcome, uint256 kind) internal {
        if (kind == 0) ++oks;
        else if (kind == 1) ++reverts;
        else ++knowns;
        console2.log(string.concat("MATRIX|", curState, "|", HN[h], "|", PN[p], "|", outcome));
    }

    function _harm(uint256 h, uint256 p, string memory outcome) internal {
        ++harms;
        console2.log(string.concat("MATRIX|", curState, "|", HN[h], "|", PN[p], "|HARM ", outcome));
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _create(address user, uint256 h, uint256 purchase, uint256 deposit) internal returns (uint64 id) {
        deal(TOK[h], user, deposit);
        vm.startPrank(user);
        IERC20(TOK[h]).approve(H[h], deposit);
        mgr.createDcaSchedule(TOK[h], deposit, purchase, 7 days, ROUTE[h]);
        vm.stopPrank();
        id = uint64(mgr.getSchedulesCreatedCount());
    }

    function _batch(uint256 h, uint64 id, uint256 minOut) internal view returns (IDcaManager.Batch memory b) {
        uint64[] memory ids = new uint64[](1);
        ids[0] = id;
        b = IDcaManager.Batch({
            scheduleIds: ids, token: TOK[h], routeIndex: ROUTE[h], minRbtcOut: minOut, quotedStablecoinIn: PA[h]
        });
    }

    /// @dev Honest bot quote: MoC docsToBtc minus the MoC rBTC redeem commission, or QuoterV2 on the handler's path.
    function _quote(uint256 h, uint256 amountIn) internal returns (uint256 q) {
        if (!DEX[h]) {
            uint256 btc = IMocStateDV(MOC_STATE).docsToBtc(amountIn);
            q = btc - IMocInrateDV(MOC_INRATE).calcCommissionValue(btc, IMocInrateDV(MOC_INRATE).REDEEM_DOC_FEES_RBTC());
        } else {
            (q,,,) = IQuoterDV(QUOTER).quoteExactInput(IPurchaseUniswap(H[h]).getSwapPath(), amountIn);
        }
    }

    function _tryQuote(uint256 h, uint256 amountIn) internal returns (bool, uint256) {
        try this.quoteExt(h, amountIn) returns (uint256 q) {
            return (q > 0, q);
        } catch {
            return (false, 0);
        }
    }

    function quoteExt(uint256 h, uint256 amountIn) external returns (uint256) {
        return _quote(h, amountIn);
    }

    function _interestView(uint256 h, address u, uint256 locked) internal view returns (uint256) {
        uint256 v = ILendingHandler(H[h]).getUserShares(u) * IPoolDV(LBPOOL).getReserveNormalizedIncome(TOK[h]) / RAY;
        return v > locked ? v - locked : 0;
    }

    function _reason(bytes memory e) internal pure returns (string memory) {
        if (e.length < 4) return "REVERT(empty)";
        bytes4 sel = bytes4(e);
        if (sel == 0x08c379a0 && e.length >= 68) {
            bytes memory tail = new bytes(e.length - 4);
            for (uint256 i; i < tail.length; ++i) {
                tail[i] = e[i + 4];
            }
            return string.concat("REVERT(\"", abi.decode(tail, (string)), "\")");
        }
        if (sel == 0x4e487b71 && e.length >= 36) {
            uint256 code;
            assembly {
                code := mload(add(e, 36))
            }
            return string.concat("REVERT(Panic ", vm.toString(code), ")");
        }
        return string.concat("REVERT(", vm.toString(abi.encodePacked(sel)), ")");
    }
}
