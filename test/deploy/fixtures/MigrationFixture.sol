// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";

import {Deployment} from "script/lib/DeploymentRegistry.sol";
import {Migration} from "script/migrations/Migration.sol";

/// @notice Stands in for script/migrations/0001-*.s.sol in the Reconcile tests: an owner call that
///         records the implementation it saw, so the test can check it ran after the upgrades.
contract Migration0001 is Migration {
    event Ran(address marginImplementation);

    function migrate(Deployment calldata d) external override {
        vm.startBroadcast(owner(d));
        MarketRegistry(d.marketRegistry.proxy).setRiskAdmin(address(0x9001));
        vm.stopBroadcast();
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        emit Ran(address(uint160(uint256(vm.load(d.margin.proxy, slot)))));
    }
}
