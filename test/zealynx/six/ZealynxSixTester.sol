// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ZealynxSixHandlers} from "./ZealynxSixHandlers.sol";

/// @notice ZEALYNX (test-only): Echidna / Medusa entry point of the 6-decimal harness.
contract ZealynxSixTester is ZealynxSixHandlers {
    constructor() payable {
        _setup();
    }
}
