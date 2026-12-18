// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test, Vm} from "forge-std/Test.sol";
import {DcaManager} from "src/DcaManager.sol";
import {OperationsAdmin} from "src/OperationsAdmin.sol";
import {IDcaManager} from "src/interfaces/IDcaManager.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {IPurchaseUniswap} from "src/interfaces/IPurchaseUniswap.sol";
import {IUniswapV3SwapRouter} from "src/interfaces/IUniswapV3SwapRouter.sol";
import {IWRBTC} from "src/interfaces/IWRBTC.sol";
import {ICoinPairPrice} from "src/interfaces/ICoinPairPrice.sol";
import {IdleDocHandlerMoc} from "src/idle/IdleDocHandlerMoc.sol";
import {IdleHandlerDex} from "src/idle/IdleHandlerDex.sol";
import {LayerBankDocHandlerMoc} from "src/layerbank/LayerBankDocHandlerMoc.sol";
import {LayerBankHandlerDex} from "src/layerbank/LayerBankHandlerDex.sol";
import {MockStablecoin} from "test/mocks/MockStablecoin.sol";
import {MockMocProxy} from "test/mocks/MockMocProxy.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "test/mocks/MockLayerBank.sol";
import {MockSwapRouter02} from "test/mocks/MockSwapRouter02.sol";
import {MockWrbtcToken} from "test/mocks/MockWrbtcToken.sol";
import {MockMocOracle} from "test/mocks/MockMocOracle.sol";

/**
 * @notice Zealynx: one local stack with all four production leaf types on the
 *         repo's mocks. DOC: idle MoC (route 0) and LayerBank MoC (route 1). USDX (18-dec mock
 *         stablecoin): idle Dex (route 0) and LayerBank Dex (route 1). No fork, no RPC.
 */
abstract contract ZealynxFourLeafBase is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant SWAPPER = address(0x5A5A);
    address internal constant FEE_COLLECTOR = address(0xFEE0);
    address internal constant USER = address(0x1001);
    address internal constant USER2 = address(0x1002);
    uint256 internal constant PERIOD = 7 days;
    uint256 internal constant MIN_AMOUNT = 25 ether;

    OperationsAdmin internal ops;
    DcaManager internal dca;
    MockStablecoin internal doc;
    MockStablecoin internal usdx;
    MockMocProxy internal moc;
    MockLayerBankAToken internal aDoc;
    MockLayerBankAToken internal aUsdx;
    MockWrbtcToken internal wrbtc;
    MockSwapRouter02 internal router;
    MockMocOracle internal oracle;
    IdleDocHandlerMoc internal idleDoc;
    LayerBankDocHandlerMoc internal lbDoc;
    IdleHandlerDex internal idleDex;
    LayerBankHandlerDex internal lbDex;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        vm.roll(1_000_000);
        ops = new OperationsAdmin(OWNER);
        dca = new DcaManager(address(ops), PERIOD, 10, OWNER);
        doc = new MockStablecoin(address(this));
        usdx = new MockStablecoin(address(this));
        moc = new MockMocProxy(address(doc));
        vm.deal(address(moc), 1_000_000 ether);
        aDoc = _aToken(address(doc));
        aUsdx = _aToken(address(usdx));
        wrbtc = new MockWrbtcToken();
        router = new MockSwapRouter02(wrbtc, 50_000);
        vm.deal(address(router), 1_000_000 ether);
        oracle = new MockMocOracle();
        _deployHandlers();
        _wire();
    }

    function _aToken(address underlying) private returns (MockLayerBankAToken aToken) {
        aToken = new MockLayerBankAToken(underlying);
        MockLayerBankPool pool = new MockLayerBankPool(aToken);
        aToken.setPool(address(pool));
    }

    function _fees() internal pure returns (IPurchaseFees.FeeSettings memory) {
        return IPurchaseFees.FeeSettings({minFeeRate: 20, maxFeeRate: 100, feePurchaseLowerBound: 250 ether});
    }

    function _uni() internal view returns (IPurchaseUniswap.UniswapSettings memory s) {
        address[] memory mids = new address[](0);
        uint24[] memory feeRates = new uint24[](1);
        feeRates[0] = 3000;
        s = IPurchaseUniswap.UniswapSettings({
            wrbtc: IWRBTC(address(wrbtc)),
            swapRouter: IUniswapV3SwapRouter(address(router)),
            swapIntermediateTokens: mids,
            swapPoolFeeRates: feeRates,
            mocOracle: ICoinPairPrice(address(oracle))
        });
    }

    function _deployHandlers() private {
        idleDoc = new IdleDocHandlerMoc(address(dca), address(doc), FEE_COLLECTOR, address(moc), _fees(), OWNER);
        lbDoc = new LayerBankDocHandlerMoc(
            address(dca), address(doc), address(aDoc), FEE_COLLECTOR, address(moc), _fees(), OWNER
        );
        idleDex = new IdleHandlerDex(address(dca), address(usdx), _uni(), FEE_COLLECTOR, _fees(), 0.97 ether, OWNER);
        lbDex = new LayerBankHandlerDex(
            address(dca), address(usdx), address(aUsdx), _uni(), FEE_COLLECTOR, _fees(), 0.97 ether, OWNER
        );
        // The MoC mock pulls DOC with transferFrom; live MoC burns without an allowance.
        vm.prank(address(idleDoc));
        doc.approve(address(moc), type(uint256).max);
        vm.prank(address(lbDoc));
        doc.approve(address(moc), type(uint256).max);
    }

    function _wire() private {
        vm.startPrank(OWNER);
        ops.registerRoute(1, true);
        ops.assignHandler(address(doc), 0, address(idleDoc));
        ops.assignHandler(address(doc), 1, address(lbDoc));
        ops.assignHandler(address(usdx), 0, address(idleDex));
        ops.assignHandler(address(usdx), 1, address(lbDex));
        ops.addSwapper(SWAPPER);
        dca.setTokenMinPurchaseAmount(address(doc), MIN_AMOUNT);
        dca.setTokenMinPurchaseAmount(address(usdx), MIN_AMOUNT);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fund(address user, MockStablecoin token, uint256 amount, uint256 route) internal {
        token.mint(user, amount);
        address handler = ops.getHandler(address(token), route);
        vm.prank(user);
        token.approve(handler, type(uint256).max);
    }

    /// @dev Create without log checks; returns the new id (the nonce).
    function _createQuiet(address user, MockStablecoin token, uint256 deposit, uint256 purchase, uint256 route)
        internal
        returns (uint64 id)
    {
        _fund(user, token, deposit, route);
        vm.prank(user);
        dca.createDcaSchedule(address(token), deposit, purchase, PERIOD, route);
        id = uint64(dca.getSchedulesCreatedCount());
    }

    function _ids1(uint64 a) internal pure returns (uint64[] memory ids) {
        ids = new uint64[](1);
        ids[0] = a;
    }

    function _ids3(uint64 a, uint64 b, uint64 c) internal pure returns (uint64[] memory ids) {
        ids = new uint64[](3);
        ids[0] = a;
        ids[1] = b;
        ids[2] = c;
    }

    function _pair(address token, uint256 route) internal pure returns (address[] memory t, uint256[] memory r) {
        t = new address[](1);
        t[0] = token;
        r = new uint256[](1);
        r[0] = route;
    }

    function _dupPair(address token, uint256 route) internal pure returns (address[] memory t, uint256[] memory r) {
        t = new address[](2);
        t[0] = token;
        t[1] = token;
        r = new uint256[](2);
        r[0] = route;
        r[1] = route;
    }

    /// @dev Low-level call that returns the revert selector (or 0 on success).
    function _callAs(address as_, address target, bytes memory data) internal returns (bool ok, bytes4 sel) {
        bytes memory ret;
        vm.prank(as_);
        (ok, ret) = target.call(data);
        if (!ok && ret.length >= 4) sel = bytes4(ret);
    }

    /// @dev Logs from `emitter` whose topic0 is `sig`, in emission order.
    function _only(Vm.Log[] memory logs, address emitter, bytes32 sig) internal pure returns (Vm.Log[] memory out) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) ++n;
        }
        out = new Vm.Log[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == sig) {
                out[n++] = logs[i];
            }
        }
    }

    function _one(Vm.Log[] memory logs, address emitter, bytes32 sig) internal pure returns (Vm.Log memory) {
        Vm.Log[] memory found = _only(logs, emitter, sig);
        require(found.length == 1, "expected exactly one log");
        return found[0];
    }

    function _topicAddr(Vm.Log memory l, uint256 i) internal pure returns (address) {
        return address(uint160(uint256(l.topics[i])));
    }
}
