// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/**
 * Zealynx fork test: outsider Money on Chain calls with their state KEPT, then the next purchase and every exit.
 *
 * Checks that outsider calls cannot persistently revert or reprice a later purchase or exit. An unprivileged outsider (1,000 rBTC, 100,000 DOC, max DOC approvals to MoC and the
 * MoCExchange module) fires every live MoC and MoCExchange selector with full-arity calldata (1 to 6 words, a DOC
 * handler in every 32-byte position, amounts {1, 1e21, max}, value {0, 1 rBTC}) and NOTHING is reverted between calls.
 * After that, the keeper's next purchase on both DOC handlers and every user exit (rBTC, interest, principal) are
 * replayed and compared with the same replay on an untouched fork.
 *
 * Oracle: the no-attack replay (same block, same time step). Harm = a purchase or exit that reverts, or a user
 * amount that differs. Live MoC, MoCExchange, DOC, LayerBank; DeployFinal mainnet config; block 9,485,760 (MoC above coverage target, price feed valid; timestamp-only warp keeps it valid).
 */
import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DeployFinal} from "../../../script/DeployFinal.s.sol";
import {DcaManager} from "../../../src/DcaManager.sol";
import {IDcaManager} from "../../../src/interfaces/IDcaManager.sol";

interface IATokenZms {
    function scaledBalanceOf(address a) external view returns (uint256);
}

interface IVmStateZms {
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

contract ZealynxMocStateHarness is DeployFinal {
    constructor() {
        environment = Environment.MAINNET;
    }

    function mainnetConfig() external view returns (FinalNetworkConfig memory) {
        return _mainnetConfig();
    }
}

contract ZealynxMocOutsiderState is Test {
    uint256 internal constant FORK_BLOCK = 9_485_760;
    address internal constant MOC = 0xf773B590aF754D597770937Fa8ea7AbDf2668370;
    address internal constant MOC_EXCHANGE = 0x6aCb83bB0281FB847b43cf7dd5e2766BFDF49038;
    address internal constant DOC = 0xe700691dA7b9851F2F35f8b8182c69c53CcaD9Db;
    address internal constant A_DOC = 0x3F04280C66314b78E9712A41BF8C1A214460cAa2;
    uint256 internal constant USERS = 3;
    IVmStateZms internal constant VMS = IVmStateZms(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes internal constant MOC_SELS =
        hex"05903cee06bdce8c0a58f47a0c340a241d28b199219edd9e2768ef092816d68133421c383b3032d23de39c113debd2d83f4ba83a4088374041c0560642af302c43514d5d485cc9554cce0646507718495210570c57a13a165afccf725b0217c85c975abb5cefe4b463b89274682743577caca79c7d28f1e583f3084f8456cb598953902d97f773e6995cc1729d5a3ba89e95db2cb6e08330b7aa53e7bb4872debb5dcd95c273f9eec4d66de8d1a76714d2195192d2fa635edae2844edd7c6c7fe22155f6e2414a73e4bbb5a8eef13ca1f15a2226f715e293";
    bytes internal constant EXCH_SELS =
        hex"06bdce8c08c36d9e0e20ead1119e2ad612529f1f133374bd1a5e89861cabe3bf1f1cb62b3af32abf3debd2d83e215301408d3aad40c10f1945e2c5a646558d1b49ed36375342825357a13a166108a7ef64f9c31f66a4c718691e7d906ef454cf70a08231726904597e7cafda7f13cb067f2c0b47829817188300df4983f3084f955b570a960abe6199c6fe739a80d4219dc29faca62c25c7a8ba1d18ab9757c0b02ff016b978cff3bfac83c2c4d66de8d31cc831d524a168dd62ed3ee22155f6e2414a73f715e293fa8ba490ffb69130";

    DcaManager internal mgr;
    address internal bot;
    address internal outsider;
    address[2] internal handler; // docIdle, docLayerBank
    address[USERS][2] internal users;
    uint64[USERS][2] internal ids;
    uint256 internal ok;
    uint256 internal reverted;

    struct Out {
        uint256[2] creditedRbtc; // rBTC credited to the batch's users by the purchase, per handler
        uint256[USERS][2] rbtcOut;
        uint256[USERS][2] docOut;
        uint256[USERS] interestOut;
    }

    function setUp() public {
        if (DOC.code.length == 0) vm.skip(true); // not on a Rootstock fork: run with `make probe-zealynx`
        vm.rollFork(FORK_BLOCK);
        bot = makeAddr("keeper");
        outsider = makeAddr("outsider");
        vm.setEnv("INITIAL_SWAPPER", vm.toString(bot));
        vm.setEnv("LENDING_PROTOCOL", "layerbank");
        ZealynxMocStateHarness d = new ZealynxMocStateHarness();
        DeployFinal.FinalStack memory s = d.deployStack(d.mainnetConfig());
        mgr = s.dcaManager;
        handler = [s.docIdle, s.docLayerBank];
        for (uint256 h; h < 2; ++h) {
            for (uint256 i; i < USERS; ++i) {
                address u = makeAddr(string.concat("user", vm.toString(h), "-", vm.toString(i)));
                users[h][i] = u;
                deal(DOC, u, 2_000e18);
                vm.startPrank(u);
                IERC20(DOC).approve(handler[h], 2_000e18);
                mgr.createDcaSchedule(DOC, 2_000e18, 100e18 + i * 10e18, 7 days, h);
                vm.stopPrank();
                ids[h][i] = uint64(mgr.getSchedulesCreatedCount());
            }
            _buy(h); // first purchase, so every exit has something to return
        }
        vm.deal(outsider, 1_000 ether);
        deal(DOC, outsider, 100_000e18);
        vm.startPrank(outsider, outsider);
        IERC20(DOC).approve(MOC, type(uint256).max);
        IERC20(DOC).approve(MOC_EXCHANGE, type(uint256).max);
        vm.stopPrank();
    }

    function test_keptStateBatteryThenPurchaseAndExitsMatchBaseline() public {
        uint256 snap = VMS.snapshotState();
        Out memory base = _replay();
        VMS.revertToState(snap);

        _battery(MOC, MOC_SELS);
        _battery(MOC_EXCHANGE, EXCH_SELS);
        console2.log("kept-state battery calls ok / reverted", ok, reverted);
        assertGt(ok, 0, "some outsider calls succeeded and their state was kept");

        Out memory after_ = _replay();
        for (uint256 h; h < 2; ++h) {
            console2.log(
                string.concat(
                    "handler ",
                    vm.toString(h),
                    " purchase credited rBTC base/after ",
                    vm.toString(base.creditedRbtc[h]),
                    " / ",
                    vm.toString(after_.creditedRbtc[h])
                )
            );
            assertEq(after_.creditedRbtc[h], base.creditedRbtc[h], "purchase output unchanged by kept outsider state");
            for (uint256 i; i < USERS; ++i) {
                assertEq(after_.rbtcOut[h][i], base.rbtcOut[h][i], "rBTC exit unchanged");
                assertEq(after_.docOut[h][i], base.docOut[h][i], "principal exit unchanged");
            }
        }
        for (uint256 i; i < USERS; ++i) {
            assertEq(after_.interestOut[i], base.interestOut[i], "interest exit unchanged");
        }
    }

    /// Control 1 (defect mutation): a persistent MoC state that blocks redemption must fail the same replay.
    function test_control_blockedRedeemFailsTheReplay() public {
        vm.mockCallRevert(MOC, abi.encodeWithSignature("redeemFreeDoc(uint256)"), "control: redeem blocked");
        (bool replayed,) = address(this).call(abi.encodeCall(this.replayExternal, ()));
        assertFalse(replayed, "the replay detects a persistent revert of the purchase venue");
    }

    /// Control 2: a real debit of handler DOC by the only authority that can make one (DOC owner = MoCExchange,
    /// verified separately) must change the replay's exits. Proves the amount oracle sees a loss.
    function test_control_ownerBurnChangesTheReplay() public {
        uint256 snap = VMS.snapshotState();
        Out memory base = _replay();
        VMS.revertToState(snap);
        vm.prank(MOC_EXCHANGE);
        (bool burned,) = DOC.call(abi.encodeWithSignature("burn(address,uint256)", handler[0], 1_000e18));
        assertTrue(burned, "the DOC owner can burn handler DOC");
        (bool replayed, bytes memory ret) = address(this).call(abi.encodeCall(this.replayExternal, ()));
        bool differs = !replayed;
        if (replayed) {
            Out memory after_ = abi.decode(ret, (Out));
            for (uint256 i; i < USERS; ++i) {
                if (after_.docOut[0][i] != base.docOut[0][i]) differs = true;
            }
        }
        assertTrue(differs, "the replay detects a debit of pooled handler DOC");
        console2.log("control: owner burn detected; replay reverted =", !replayed);
    }

    function replayExternal() external returns (Out memory) {
        return _replay();
    }

    /// The keeper's next purchase on both DOC handlers, then every user exit; all must succeed.
    function _replay() internal returns (Out memory o) {
        vm.warp(block.timestamp + 7 days);
        for (uint256 h; h < 2; ++h) {
            uint256 before = _credits(h);
            _buy(h);
            o.creditedRbtc[h] = _credits(h) - before;
        }
        address[] memory tokens = new address[](1);
        tokens[0] = DOC;
        uint256[] memory routes = new uint256[](1);
        for (uint256 h; h < 2; ++h) {
            routes[0] = h;
            for (uint256 i; i < USERS; ++i) {
                address u = users[h][i];
                uint256 b0 = u.balance;
                vm.prank(u);
                mgr.withdrawAllAccumulatedRbtc(tokens, routes);
                o.rbtcOut[h][i] = u.balance - b0;
                if (h == 1) {
                    uint256 d0 = IERC20(DOC).balanceOf(u);
                    vm.prank(u);
                    mgr.withdrawAllAccumulatedInterest(tokens, routes);
                    o.interestOut[i] = IERC20(DOC).balanceOf(u) - d0;
                }
                uint256 p0 = IERC20(DOC).balanceOf(u);
                vm.prank(u);
                mgr.withdrawToken(DOC, ids[h][i], type(uint256).max);
                o.docOut[h][i] = IERC20(DOC).balanceOf(u) - p0;
            }
        }
    }

    function _credits(uint256 h) internal view returns (uint256 sum) {
        for (uint256 i; i < USERS; ++i) {
            (bool success, bytes memory ret) =
                handler[h].staticcall(abi.encodeWithSignature("getAccumulatedRbtcBalance(address)", users[h][i]));
            if (success && ret.length >= 32) sum += abi.decode(ret, (uint256));
        }
    }

    function _buy(uint256 h) internal {
        uint64[] memory rows = new uint64[](USERS);
        for (uint256 i; i < USERS; ++i) {
            rows[i] = ids[h][i];
        }
        vm.prank(bot);
        mgr.batchBuyRbtc(
            IDcaManager.Batch({scheduleIds: rows, token: DOC, routeIndex: h, minRbtcOut: 0, quotedStablecoinIn: 0})
        );
    }

    /// Every selector, full-arity templates, state kept. The harm check runs after every call.
    function _battery(address target, bytes memory sels) internal {
        uint256[3] memory amts = [uint256(1), 1e21, type(uint256).max];
        for (uint256 s; s < sels.length / 4; ++s) {
            bytes4 sel = bytes4(
                (uint32(uint8(sels[s * 4])) << 24) | (uint32(uint8(sels[s * 4 + 1])) << 16)
                    | (uint32(uint8(sels[s * 4 + 2])) << 8) | uint32(uint8(sels[s * 4 + 3]))
            );
            for (uint256 v; v < 2; ++v) {
                _fire(target, abi.encodePacked(sel), v);
                for (uint256 arity = 1; arity <= 6; ++arity) {
                    for (uint256 pos; pos < arity; ++pos) {
                        for (uint256 h; h < 2; ++h) {
                            for (uint256 a; a < 3; ++a) {
                                uint256 fmp;
                                assembly ("memory-safe") {
                                    fmp := mload(0x40)
                                }
                                bytes memory cd = abi.encodePacked(sel);
                                for (uint256 w; w < arity; ++w) {
                                    cd = abi.encodePacked(
                                        cd, w == pos ? bytes32(uint256(uint160(handler[h]))) : bytes32(amts[a])
                                    );
                                }
                                _fire(target, cd, v);
                                assembly ("memory-safe") {
                                    mstore(0x40, fmp) // free this call's calldata and return data
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    function _fire(address target, bytes memory cd, uint256 v) internal {
        uint256 raw0 = IERC20(DOC).balanceOf(handler[0]);
        uint256 a0 = IATokenZms(A_DOC).scaledBalanceOf(handler[1]);
        vm.prank(outsider, outsider);
        (bool success,) = target.call{value: v * 1 ether, gas: 5_000_000}(cd);
        if (success) ++ok;
        else ++reverted;
        assertGe(IERC20(DOC).balanceOf(handler[0]), raw0, "idle handler DOC fell (outsider debit)");
        assertGe(IATokenZms(A_DOC).scaledBalanceOf(handler[1]), a0, "LayerBank handler aDOC fell (outsider debit)");
    }
}
