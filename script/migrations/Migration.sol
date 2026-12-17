// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Script} from "forge-std/Script.sol";

import {Deployment} from "../lib/DeploymentRegistry.sol";

/// @title  Migration
/// @notice Base of a one-off change a plain upgrade cannot deliver: a reinitializer call, new
///         wiring, a role change. Reconcile runs each pending migration once per deployment, after
///         that run's upgrades, in the same forge process, so a dry run simulates the migration
///         against the upgraded code.
///
///         A migration lives in script/migrations/<NNNN>-<what-it-does>.s.sol and is a contract
///         named Migration<NNNN> (e.g. Migration0001 in 0001-reinit-margin.s.sol). The numbers set
///         the order. A migration counts as applied on a deployment once the deployment's live
///         commit (the deployed/<name> tag) contains its file, so a fresh deployment starts with
///         every existing migration applied.
///
///         `migrate` sends its own transactions: wrap them in vm.startBroadcast(owner(d)) for
///         calls on the logic contracts, or vm.startBroadcast(proxyAdminOwner(d)) for calls the
///         ProxyAdmin owner must make. A migration that a retry could run twice (the broadcast
///         fails halfway) should check on-chain state before acting.
///
///         Migrations make calls only. A change that needs a new proxy needs a fresh deployment,
///         since the pipeline cannot commit the new address to the registry.
abstract contract Migration is Script {
    function migrate(Deployment calldata d) external virtual;

    /// @notice Owner of the logic contracts (the operator on the testnets).
    function owner(Deployment memory d) internal view returns (address) {
        return Ownable(d.marketRegistry.proxy).owner();
    }

    /// @notice Owner of the ProxyAdmins (the deployer on the testnets).
    function proxyAdminOwner(Deployment memory d) internal view returns (address) {
        return Ownable(d.marketRegistry.proxyAdmin).owner();
    }
}
