// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ZealynxSameHandlerTest} from "./ZealynxSameHandler.t.sol";
import {console2} from "forge-std/console2.sol";

/// @notice ZEALYNX (test-only): regression for SP-28 with two batches on one MoC handler in one
///         `batchBuyRbtcAcrossHandlers` call (shrunk Echidna counterexample, zero delays). Each batch
///         redeems DOC on MoC separately and each redemption floors rBTC, so the route's credit can sit
///         up to one rBTC wei per batch below nominal/price. Before ZEALYNX-FIX, SP-28 allowed one wei per
///         route and failed here by 19 wei of DOC although each batch spent exactly its nominal amount.
contract ZealynxSP28Regression is ZealynxSameHandlerTest {
    function test_SP28_twoBatchesOneMocHandler() public {
        adv_createLiveness(
            14131072075254882606159813610168090265490856670640130132731,
            4211578202842161463953170506037060986377117424155234118,
            581112170806930602884705802560426968833890330278935,
            948248961546734965088887609654701581443953
        );
        dcaManager_createDcaSchedule_clamped(757826, 549406660776464025756147485264444675916502047272, 1676, 0);
        uint256 before = address(routes[1].handler).balance;
        console2.log("LB DOC MoC handler rBTC before", before);
        zealynx_acrossSameHandlerTwice(
            472273559451232506561647063830939585510546,
            275017360672613689186877639007270894284657493375700401964,
            0,
            0,
            false,
            false
        );
    }
}
