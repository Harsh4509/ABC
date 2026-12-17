// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/// @notice Call log for the PositionManager mock so tests can assert the ORDER of book
///         mutations (e.g. legs reduced in plan order).
contract CallRecorder {
    string[] public log;

    function record(string memory entry) external {
        log.push(entry);
    }

    function count() external view returns (uint256) {
        return log.length;
    }

    function entryAt(uint256 i) external view returns (string memory) {
        return log[i];
    }

    function clear() external {
        delete log;
    }
}
