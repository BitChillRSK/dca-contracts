// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {IdleDocHandlerMoc} from "src/idle/IdleDocHandlerMoc.sol";
import {LayerBankDocHandlerMoc} from "src/layerbank/LayerBankDocHandlerMoc.sol";
import {IPurchaseFees} from "src/interfaces/IPurchaseFees.sol";
import {IPurchaseRbtc} from "src/interfaces/IPurchaseRbtc.sol";
import {ITokenHandler} from "src/interfaces/ITokenHandler.sol";
import {ILendingHandler} from "src/interfaces/ILendingHandler.sol";
import {IDcaManagerAccessControl} from "src/interfaces/IDcaManagerAccessControl.sol";
import {MockStablecoin} from "../../mocks/MockStablecoin.sol";
import {MockMocProxy} from "../../mocks/MockMocProxy.sol";
import {MockLayerBankAToken, MockLayerBankPool} from "../../mocks/MockLayerBank.sol";
import "../../Constants.sol";

/// @dev A MoC mock that takes `extra` more DOC from the handler than the amount it was asked to redeem.
contract ZealynxOverPullMocProxy is MockMocProxy {
    uint256 public extra;

    constructor(address docToken) MockMocProxy(docToken) {}

    function setExtra(uint256 amount) external {
        extra = amount;
    }

    function _beforePayout() internal override {
        if (extra != 0) mockDocToken.transferFrom(msg.sender, address(this), extra);
    }
}

/**
 * @notice Handler-level tests that kill surviving mutants found by the Zealynx mutation campaign
 *         (mewt 4.0.0, 2026-12-14). Each test names the mutant it kills and what the guarded line protects.
 * @dev The handlers are deployed with `dcaManager = address(this)`, so their onlyDcaManager entry points are
 *      callable from the test, as in PurchaseMocBehaviorTest.
 */
contract ZealynxMutationKillers is Test {
    MockStablecoin internal doc;
    ZealynxOverPullMocProxy internal moc;
    IdleDocHandlerMoc internal handler;
    MockLayerBankAToken internal aToken;
    LayerBankDocHandlerMoc internal lendingHandler;
    address internal buyer = address(0xB1);
    address internal saver = address(0xB2);

    function setUp() public {
        doc = new MockStablecoin(address(this));
        moc = new ZealynxOverPullMocProxy(address(doc));
        vm.deal(address(moc), 100 ether);
        handler = new IdleDocHandlerMoc(
            address(this), address(doc), address(0xFEE), address(moc), _feeSettings(), address(this)
        );
        aToken = new MockLayerBankAToken(address(doc));
        aToken.setPool(address(new MockLayerBankPool(aToken)));
        lendingHandler = new LayerBankDocHandlerMoc(
            address(this), address(doc), address(aToken), address(0xFEE), address(moc), _feeSettings(), address(this)
        );
        _deposit(buyer, 100 ether);
        _deposit(saver, 1_000 ether); // pooled principal of a user who is not in the batch
        // Mirrors live MoC's power to take the handler's DOC (PurchaseMocBehaviorTest uses the same allowance).
        vm.prank(address(handler));
        doc.approve(address(moc), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                      PurchaseRbtc: exact venue spend
    //////////////////////////////////////////////////////////////*/

    /// Kills PurchaseRbtc.sol:75 `!=` -> `<`. The idle handler holds every user's pooled DOC, so a
    /// venue that consumes MORE than the batch retrieved spends other users' principal. The full-spend check must
    /// refuse over-consumption, not only under-consumption (the existing tests cover only the short side).
    function test_venueOverPullOfPooledPrincipalReverts() public {
        uint256 purchaseAmount = 25 ether;
        moc.setExtra(1 ether);
        uint256 before = doc.balanceOf(address(handler));
        vm.expectRevert(
            abi.encodeWithSelector(
                IPurchaseRbtc.PurchaseRbtc__InputAmountNotFullySpent.selector,
                purchaseAmount,
                before,
                before - purchaseAmount - 1 ether
            )
        );
        _buy(purchaseAmount);
        assertEq(doc.balanceOf(address(handler)), before, "the saver's principal stays in the handler");
    }

    /// Positive control for the same guard: an exact venue spend still buys.
    function test_exactVenueSpendStillBuys() public {
        uint256 before = doc.balanceOf(address(handler));
        _buy(25 ether);
        assertEq(before - doc.balanceOf(address(handler)), 25 ether, "exactly the batch amount left the handler");
        assertGt(IPurchaseRbtc(address(handler)).getAccumulatedRbtcBalance(buyer), 0, "the buyer was credited");
    }

    /*//////////////////////////////////////////////////////////////
                    DcaManagerAccessControl.onlyDcaManager
    //////////////////////////////////////////////////////////////*/

    /// Kills DcaManagerAccessControl.sol:24 `!=` -> `<`. Every existing negative test calls from a
    /// labelled address that happens to sort below the DcaManager, so a guard that only refuses lower addresses
    /// passes them all. A caller above the DcaManager must be refused too.
    function test_handlerEntryPointsRefuseACallerAboveTheDcaManager() public {
        address high = address(type(uint160).max);
        assertGt(uint160(high), uint160(address(this)), "the caller sorts above the DcaManager");

        vm.prank(high);
        vm.expectRevert(IDcaManagerAccessControl.DcaManagerAccessControl__OnlyDcaManagerCanCall.selector);
        handler.withdrawToken(saver, 1_000 ether);

        vm.prank(high);
        vm.expectRevert(IDcaManagerAccessControl.DcaManagerAccessControl__OnlyDcaManagerCanCall.selector);
        lendingHandler.withdrawShares(saver);

        vm.prank(high);
        vm.expectRevert(IDcaManagerAccessControl.DcaManagerAccessControl__OnlyDcaManagerCanCall.selector);
        lendingHandler.withdrawInterest(saver, 0);

        assertEq(doc.balanceOf(high), 0, "nothing reached the caller");
        assertEq(aToken.balanceOf(saver), 0, "the saver's position was not forced out");
    }

    /// Kills LendingHandler.sol:68 removal of `onlyDcaManager` on `withdrawShares`. No test calls
    /// withdrawShares from outside the DcaManager. Without the guard anyone could push a user's receipt shares
    /// out of the handler while the user's DcaManager schedules still record the balance, leaving those
    /// schedules unbacked (their later purchases would be paid from other users' shares).
    function test_strangerCannotForceAUsersShareExit() public {
        uint256 shares = lendingHandler.getUserShares(saver);
        assertGt(shares, 0);

        vm.prank(address(0xBAD));
        vm.expectRevert(IDcaManagerAccessControl.DcaManagerAccessControl__OnlyDcaManagerCanCall.selector);
        lendingHandler.withdrawShares(saver);

        assertEq(lendingHandler.getUserShares(saver), shares, "the booked shares are unchanged");
        assertEq(aToken.balanceOf(saver), 0, "no receipt shares left the handler");

        // Positive control: the DcaManager itself can still run the exit.
        lendingHandler.withdrawShares(saver);
        assertEq(lendingHandler.getUserShares(saver), 0);
    }

    /*//////////////////////////////////////////////////////////////
                            ERC-165 answers
    //////////////////////////////////////////////////////////////*/

    /// Kills TokenHandler.sol:57 `==` -> `>=` and LendingHandler.sol:124 `==` -> `<=` / `>=`
    ///. OperationsAdmin.assignHandler trusts these answers to keep lending handlers off idle
    /// routes and idle handlers off lending routes; ERC-165 also requires `supportsInterface(0xffffffff)` to be false.
    function test_handlersAnswerOnlyTheirOwnInterfaces() public {
        assertTrue(handler.supportsInterface(type(ITokenHandler).interfaceId));
        assertFalse(handler.supportsInterface(type(ILendingHandler).interfaceId));
        assertTrue(lendingHandler.supportsInterface(type(ITokenHandler).interfaceId));
        assertTrue(lendingHandler.supportsInterface(type(ILendingHandler).interfaceId));

        assertFalse(handler.supportsInterface(0xffffffff), "ERC-165: 0xffffffff is never supported");
        assertFalse(lendingHandler.supportsInterface(0xffffffff), "ERC-165: 0xffffffff is never supported");
        assertFalse(handler.supportsInterface(0x00000000));
        assertFalse(lendingHandler.supportsInterface(0x00000000));
    }

    /*//////////////////////////////////////////////////////////////
                     LayerBankHandler constructor check
    //////////////////////////////////////////////////////////////*/

    /// Kills LayerBankHandler.sol:53 `!=` -> `>`. The existing mismatch test uses an aToken whose
    /// underlying sorts above the stablecoin; an aToken for a lower-address asset must be refused as well, or the
    /// handler would book DOC deposits against a receipt token for another asset.
    function test_layerBankRefusesAnATokenForALowerAddressAsset() public {
        MockStablecoin a = new MockStablecoin(address(this));
        MockStablecoin b = new MockStablecoin(address(this));
        (address low, address high) = address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));
        MockLayerBankAToken otherAToken = new MockLayerBankAToken(low);
        otherAToken.setPool(address(new MockLayerBankPool(otherAToken)));

        vm.expectRevert(ILendingHandler.LendingHandler__UnderlyingMismatch.selector);
        new LayerBankDocHandlerMoc(
            address(this), high, address(otherAToken), address(0xFEE), address(moc), _feeSettings(), address(this)
        );

        // Positive control: the matching aToken deploys.
        MockLayerBankAToken matching = new MockLayerBankAToken(high);
        matching.setPool(address(new MockLayerBankPool(matching)));
        new LayerBankDocHandlerMoc(
            address(this), high, address(matching), address(0xFEE), address(moc), _feeSettings(), address(this)
        );
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _feeSettings() internal pure returns (IPurchaseFees.FeeSettings memory) {
        return IPurchaseFees.FeeSettings({
            minFeeRate: MIN_FEE_RATE, maxFeeRate: MAX_FEE_RATE_TEST, feePurchaseLowerBound: FEE_PURCHASE_LOWER_BOUND
        });
    }

    function _deposit(address user, uint256 amount) internal {
        doc.mint(user, 2 * amount);
        vm.startPrank(user);
        doc.approve(address(handler), type(uint256).max);
        doc.approve(address(lendingHandler), type(uint256).max);
        vm.stopPrank();
        handler.depositToken(user, amount);
        lendingHandler.depositToken(user, amount);
    }

    function _buy(uint256 amount) internal {
        address[] memory buyers = new address[](1);
        buyers[0] = buyer;
        uint64[] memory scheduleIds = new uint64[](1);
        scheduleIds[0] = 1;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        handler.batchBuyRbtc(buyers, scheduleIds, amounts, 0, 0);
    }
}
