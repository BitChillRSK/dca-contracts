// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import {FuzzTester} from "./FuzzTester.sol";
import {ZealynxHandler} from "./handlers/ZealynxHandler.sol";

/// @notice ZEALYNX (test-only): engine entry point for the full Fizz suite (FuzzTester, with all of its handlers
///         and properties) plus ZealynxHandler's same-handler batches (X1/X2) and SP-78. A separate entry
///         point, so campaigns on FuzzTester are unchanged.
contract ZealynxFuzzTester is FuzzTester, ZealynxHandler {
    /// @dev Explicit: an implicit constructor is non-payable, and the engines fund the deployment.
    constructor() payable {}
}
