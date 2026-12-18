// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {console} from "forge-std/Test.sol";
import {ZealynxBatchBooksBase} from "test/zealynx/invariants/ZealynxLendingBatchBooks.t.sol";

/// @notice Fixed replay of a shrunk fuzz sequence (seed 0x5eed): repeated-buyer batches, partial withdrawals and a
///         share exit. Prints each user's books and runs the suite's three checks.
contract ZealynxLendingBatchBooksReplay is ZealynxBatchBooksBase {
    function setUp() public {
        _deploy();
    }

    function _dump(string memory tag) internal view {
        address[] memory us = actor.users();
        uint256 idx = actor.index();
        console.log("----", tag, "index", idx);
        for (uint256 i; i < us.length; ++i) {
            address u = us[i];
            uint256 value = handler.getUserShares(u) * idx / 1e27;
            console.log("user", i);
            console.log("  cashIn   ", actor.cashIn(u));
            console.log("  cashOut  ", actor.cashOut(u));
            console.log("  spent    ", actor.spent(u));
            console.log("  exitValue", actor.exitValue(u));
            console.log("  value    ", value);
            console.log("  tol      ", actor.tokenTolerance(u));
            console.log("  ops      ", actor.ops(u));
            uint256 have = actor.cashOut(u) + actor.spent(u) + actor.exitValue(u) + value;
            if (have < actor.cashIn(u)) console.log("  SHORTFALL", actor.cashIn(u) - have);
        }
    }

    function test_replay_seed5eed() public {
        actor.advanceIndex(113977123225650899474097094534252515419496444858841306122300042134488797428483);
        actor.advanceIndex(2818411919);
        actor.create(12, 2, 2400, 4);
        actor.create(250000000000000000000, 6, 3000000000000000000, 150);
        actor.batchBuy(251964886663138974729323788078774692923981662, 15791);
        actor.advanceIndex(31536000);
        actor.deleteSchedule(100000000000000000000000, 9);
        actor.advanceIndex(55018869786801841450368227481162033709857935795643854596456741548998981240457);
        actor.advanceIndex(2204170690891626633309222478778813937632695548626627593618633);
        actor.advanceIndex(57896044618658097711785492504343953926634992332820282019728792003956564819968);
        actor.deposit(32, 5066592531069567, 10000000000000000000);
        actor.deleteSchedule(1000000000000000000000000000000, 160);
        actor.create(1000000, 300000000000000000000, 99999999999999999998, 950000000000000000);
        actor.deposit(42396913941755556936654186938328322142679471649784381576262641083582743421624, 452, 7);
        actor.create(3600, 3187, 1504611859776494476735, 8);
        actor.batchBuyRepeated(10672, 6);
        actor.create(3600, 21000, 2592000, 21);
        actor.withdraw(300, 2167, 160);
        actor.withdraw(100000000000000000000000, 2000000000000000000000, 100);
        _dump("before exit");
        actor.exitShares(1000000000);
        _dump("after exit");
        _assertBooks();
        _assertLedgers();
        _assertRbtcAndIdle();
        console.log("WITNESS", actor.report());
    }
}

/// @notice Fixed replay of a shrunk loss-mode fuzz sequence (seed 0x0b0b): a repeated buyer runs out of shares
///         mid-batch after the index falls.
contract ZealynxLendingBatchBooksLossReplay is ZealynxBatchBooksBase {
    function setUp() public {
        _deploy(true);
    }

    function test_replay_loss0b0b() public {
        actor.create(1, 4, 0, 0);
        actor.advanceIndex(3);
        actor.create(1, 0, 0, 0);
        actor.create(1, 0, 0, 0);
        actor.create(1, 0, 0, 0);
        actor.deleteSchedule(1, 1);
        actor.create(1, 474999999999998950040, 0, 0);
        actor.advanceIndex(2);
        actor.batchBuyRepeated(0, 0);
        actor.deleteSchedule(1, 0);
        actor.create(2, 0, 0, 0);
        actor.create(1, 0, 0, 0);
        actor.deleteSchedule(1, 0);
        actor.batchBuy(259, 0);
        actor.batchBuyRepeated(0, 0);
    }
}
