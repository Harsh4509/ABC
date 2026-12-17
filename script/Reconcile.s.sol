// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";

import {DeployConfig, DeployConfigLib} from "./lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry, ProxySet} from "./lib/DeploymentRegistry.sol";
import {MarketListingLib} from "./lib/MarketListing.sol";
import {ReferenceBuild} from "./lib/ReferenceBuild.sol";
import {Migration} from "./migrations/Migration.sol";

/// @title  Reconcile
/// @notice Brings a deployment to the code and config in this checkout. It compares each
///         contract's runtime bytecode with the live implementation and upgrades the ones that
///         differ, runs pending migrations, then lists markets appended to the config. Run it again
///         after a failure and it picks up whatever is still pending. The build is deterministic
///         (no metadata hash), so equal bytecode means the same source.
///
///         Without --broadcast this is the dry run: the whole plan executes against current chain
///         state in one simulation, with no keys needed. Run through script/reconcile.sh, which
///         builds the reference layout and works out the pending migrations.
///
///         Env:
///           DEPLOYMENT                Deployment name, e.g. sepolia.
///           REFERENCE_BUILD_INFO_DIR  Build info of the live commit; required when there are upgrades.
///           MIGRATIONS                Comma-separated pending migration files, in order.
///
///         Upgrades come from the ProxyAdmin owner, migrations from whichever address they need,
///         usually the owner of the logic contracts, and market listings from the risk admin.
contract Reconcile is Script {
    struct Plan {
        string[] upgrades;
        string[] migrations;
        /// @dev Index in the config of the first market that is not on chain yet.
        uint256 firstNewMarket;
        uint256 newMarkets;
    }

    error WrongChain(uint256 registry, uint256 actual);
    error ConfigBehindChain(uint256 onChain, uint256 inConfig);
    error MissingReferenceBuild();
    /// @dev The registry predates the LPEquity door, which only a fresh deployment adds.
    error MissingLPEquity();

    function run() external {
        string memory name = DeployConfigLib.deploymentName();
        DeployConfig memory cfg = DeployConfigLib.load(name);
        Deployment memory d = DeploymentRegistry.read(name);
        Plan memory p = plan(d, cfg, vm.envOr("MIGRATIONS", ",", new string[](0)));
        report(name, p);
        execute(d, cfg, p, vm.envOr("REFERENCE_BUILD_INFO_DIR", string("")));
    }

    /// @notice What it takes to bring `d` to this checkout. Public so tests can check it without
    ///         a chain.
    function plan(Deployment memory d, DeployConfig memory cfg, string[] memory migrations)
        public
        view
        returns (Plan memory p)
    {
        if (d.chainId != block.chainid) revert WrongChain(d.chainId, block.chainid);

        if (d.lpEquity.proxy == address(0)) revert MissingLPEquity();

        string[8] memory names = DeploymentRegistry.names();
        bool[8] memory differs;
        uint256 n;
        for (uint256 i; i < names.length; ++i) {
            address impl = Upgrades.getImplementationAddress(DeploymentRegistry.setOf(d, names[i]).proxy);
            differs[i] = keccak256(impl.code) != keccak256(vm.getDeployedCode(artifact(names[i])));
            if (differs[i]) ++n;
        }
        p.upgrades = new string[](n);
        n = 0;
        for (uint256 i; i < names.length; ++i) {
            if (differs[i]) p.upgrades[n++] = names[i];
        }

        p.migrations = nonEmpty(migrations);

        uint256 listed = MarketRegistry(d.marketRegistry.proxy).nextMarketId() - 1;
        if (listed > cfg.markets.length) revert ConfigBehindChain(listed, cfg.markets.length);
        p.firstNewMarket = listed;
        p.newMarkets = cfg.markets.length - listed;
    }

    function execute(Deployment memory d, DeployConfig memory cfg, Plan memory p, string memory refDir) internal {
        if (isEmpty(p)) return;

        // Every validation runs before the first transaction, so a layout break leaves the
        // deployment untouched instead of half upgraded.
        if (p.upgrades.length != 0 && bytes(refDir).length == 0) revert MissingReferenceBuild();
        for (uint256 i; i < p.upgrades.length; ++i) {
            console2.log("validating", p.upgrades[i], "against the live commit's storage layout");
            Upgrades.validateUpgrade(artifact(p.upgrades[i]), ReferenceBuild.options(refDir, p.upgrades[i]));
        }

        for (uint256 i; i < p.upgrades.length; ++i) {
            upgrade(DeploymentRegistry.setOf(d, p.upgrades[i]), p.upgrades[i]);
        }

        for (uint256 i; i < p.migrations.length; ++i) {
            console2.log("migration", p.migrations[i]);
            Migration(vm.deployCode(migrationArtifact(p.migrations[i]))).migrate(d);
        }

        if (p.newMarkets != 0) {
            MarketRegistry mr = MarketRegistry(d.marketRegistry.proxy);
            vm.startBroadcast(mr.riskAdmin());
            for (uint256 i = p.firstNewMarket; i < cfg.markets.length; ++i) {
                MarketListingLib.list(mr, cfg.markets[i]);
            }
            vm.stopBroadcast();
        }
    }

    /// @dev Deploys the implementation from this checkout and points the proxy at it, both from the
    ///      ProxyAdmin owner. Already validated by execute.
    function upgrade(ProxySet memory s, string memory name) internal {
        bytes memory code = vm.getCode(artifact(name));
        vm.startBroadcast(Ownable(s.proxyAdmin).owner());
        address impl;
        assembly ("memory-safe") {
            impl := create(0, add(code, 0x20), mload(code))
        }
        require(impl != address(0), string.concat("Reconcile: deploying ", name, " failed"));
        ProxyAdmin(s.proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(s.proxy), impl, "");
        vm.stopBroadcast();
        console2.log(name, "upgraded to", impl);
    }

    function report(string memory name, Plan memory p) internal pure {
        console2.log("deployment", name);
        if (isEmpty(p)) {
            console2.log("  up to date: nothing to upgrade, migrate or list");
            return;
        }
        for (uint256 i; i < p.upgrades.length; ++i) {
            console2.log("  upgrade  ", p.upgrades[i]);
        }
        for (uint256 i; i < p.migrations.length; ++i) {
            console2.log("  migrate  ", p.migrations[i]);
        }
        if (p.newMarkets != 0) {
            console2.log("  list markets, config entries from/count", p.firstNewMarket, p.newMarkets);
        }
    }

    function isEmpty(Plan memory p) internal pure returns (bool) {
        return p.upgrades.length == 0 && p.migrations.length == 0 && p.newMarkets == 0;
    }

    function artifact(string memory name) internal pure returns (string memory) {
        return string.concat(name, ".sol:", name);
    }

    /// @dev 0001-reinit-margin.s.sol -> script/migrations/0001-reinit-margin.s.sol:Migration0001
    function migrationArtifact(string memory file) internal pure virtual returns (string memory) {
        bytes memory f = bytes(file);
        require(f.length > 4, string.concat("Reconcile: bad migration file name ", file));
        bytes memory id = new bytes(4);
        for (uint256 i; i < 4; ++i) {
            id[i] = f[i];
        }
        return string.concat("script/migrations/", file, ":Migration", string(id));
    }

    /// @dev vm.envOr splits an empty or trailing-comma value into empty entries; drop them.
    function nonEmpty(string[] memory items) internal pure returns (string[] memory out) {
        uint256 n;
        for (uint256 i; i < items.length; ++i) {
            if (bytes(items[i]).length != 0) ++n;
        }
        out = new string[](n);
        n = 0;
        for (uint256 i; i < items.length; ++i) {
            if (bytes(items[i]).length != 0) out[n++] = items[i];
        }
    }
}
