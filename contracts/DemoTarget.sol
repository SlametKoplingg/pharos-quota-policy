// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title DemoTarget — minimal gasless target, mirrors the official reference app
/// @notice Accepts a positive uint256 (n > 0 succeeds); passing 0 reverts
///         (application-level revert), exactly like the challenge reference
///         application described in the Notion guide (Step 2): "accepts a
///         positive integer successfully; passing 0 triggers an
///         application-level revert".
/// @dev Scenario 6 of the proof plan uses submit(0) to prove the Notion fee
///      rule: an app-level revert still consumes quota + gas is billed to
///      the payer.
contract DemoTarget {
    uint256 public lastValue;
    uint256 public callCount;

    event Received(address indexed sender, uint256 n);

    error ZeroNotAccepted();

    function submit(uint256 n) external {
        if (n == 0) revert ZeroNotAccepted();
        lastValue = n;
        callCount += 1;
        emit Received(msg.sender, n);
    }
}
