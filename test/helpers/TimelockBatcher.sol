// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @dev Executes several ready timelock operations in one transaction, the way an executor batches.
contract TimelockBatcher {
    function executeAll(TimelockController timelock, address target, bytes[] calldata data, bytes32[] calldata salts)
        external
    {
        for (uint256 i; i < data.length; ++i) {
            timelock.execute(target, 0, data[i], bytes32(0), salts[i]);
        }
    }
}
