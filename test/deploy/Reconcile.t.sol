// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Test} from "forge-std/Test.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";

import {Deploy} from "script/Deploy.s.sol";
import {Reconcile} from "script/Reconcile.s.sol";
import {DeployConfig, DeployConfigLib, MarketEntry} from "script/lib/DeployConfig.sol";
import {Deployment} from "script/lib/DeploymentRegistry.sol";

import {Migration0001} from "./fixtures/MigrationFixture.sol";

/// @dev Exposes execute and points migrations at the test fixture.
contract ReconcileHarness is Reconcile {
    function executeExternal(Deployment memory d, DeployConfig memory cfg, Plan memory p, string memory refDir)
        external
    {
        execute(d, cfg, p, refDir);
    }

    function migrationArtifact(string memory) internal pure override returns (string memory) {
        return "test/deploy/fixtures/MigrationFixture.sol:Migration0001";
    }
}

/// @notice Reconcile against an in-process deployment of the anvil config: what it plans in each
///         situation, and that executing a plan upgrades, then migrates, then lists, in that order.
///         Needs FOUNDRY_PROFILE=deploy like the deploy tests.
contract ReconcileTest is Test {
    Deploy internal deployScript;
    ReconcileHarness internal reconcile;
    Deployment internal d;
    address internal operator = makeAddr("operator");

    modifier deployProfileOnly() {
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("")))) != keccak256("deploy")) {
            vm.skip(true, "needs FOUNDRY_PROFILE=deploy");
            return;
        }
        _;
    }

    function setUp() public {
        vm.setEnv("DEPLOYMENT", "anvil");
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("")))) != keccak256("deploy")) return;
        deployScript = new Deploy();
        reconcile = new ReconcileHarness();
        d = deployScript.deploy(config(), address(deployScript));
    }

    function config() internal view returns (DeployConfig memory cfg) {
        cfg = DeployConfigLib.load("anvil");
        cfg.owner = operator;
    }

    function test_plan_freshDeploymentIsUpToDate() public deployProfileOnly {
        DeployConfig memory cfg = config();
        Reconcile.Plan memory p = reconcile.plan(d, cfg, new string[](0));
        assertEq(p.upgrades.length, 0, "no upgrades");
        assertEq(p.migrations.length, 0, "no migrations");
        assertEq(p.newMarkets, 0, "no markets");
    }

    function test_plan_listsOnlyTheContractsWhoseCodeDiffers() public deployProfileOnly {
        DeployConfig memory cfg = config();
        pointMarginAtOtherCode();
        Reconcile.Plan memory p = reconcile.plan(d, cfg, new string[](0));
        assertEq(p.upgrades.length, 1);
        assertEq(p.upgrades[0], "Margin");
    }

    function test_plan_picksUpAppendedMarkets() public deployProfileOnly {
        DeployConfig memory cfg = config();
        uint256 listed = cfg.markets.length;
        cfg = appendMarket(cfg, cfg.markets[0]);
        Reconcile.Plan memory p = reconcile.plan(d, cfg, new string[](0));
        assertEq(p.firstNewMarket, listed);
        assertEq(p.newMarkets, 1);
    }

    function test_plan_refusesAConfigBehindTheChain() public deployProfileOnly {
        DeployConfig memory cfg = config();
        uint256 listed = cfg.markets.length;
        MarketEntry[] memory shorter = new MarketEntry[](listed - 1);
        for (uint256 i; i < shorter.length; ++i) {
            shorter[i] = cfg.markets[i];
        }
        DeployConfig memory c = cfg;
        c.markets = shorter;
        vm.expectRevert(abi.encodeWithSelector(Reconcile.ConfigBehindChain.selector, listed, listed - 1));
        reconcile.plan(d, c, new string[](0));
    }

    function test_plan_dropsEmptyMigrationEntries() public deployProfileOnly {
        DeployConfig memory cfg = config();
        string[] memory m = new string[](3);
        m[0] = "0001-a.s.sol";
        m[1] = "";
        m[2] = "0002-b.s.sol";
        Reconcile.Plan memory p = reconcile.plan(d, cfg, m);
        assertEq(p.migrations.length, 2);
        assertEq(p.migrations[1], "0002-b.s.sol");
    }

    function test_plan_refusesARegistryWithoutLPEquity() public deployProfileOnly {
        DeployConfig memory cfg = config();
        Deployment memory old = d;
        old.lpEquity.proxy = address(0);
        vm.expectRevert(Reconcile.MissingLPEquity.selector);
        reconcile.plan(old, cfg, new string[](0));
    }

    function test_plan_refusesTheWrongChain() public deployProfileOnly {
        DeployConfig memory cfg = config();
        vm.chainId(421_614);
        vm.expectRevert(abi.encodeWithSelector(Reconcile.WrongChain.selector, 31_337, 421_614));
        reconcile.plan(d, cfg, new string[](0));
    }

    function test_execute_needsTheReferenceBuildForUpgrades() public deployProfileOnly {
        DeployConfig memory cfg = config();
        pointMarginAtOtherCode();
        Reconcile.Plan memory p = reconcile.plan(d, cfg, new string[](0));
        vm.expectRevert(Reconcile.MissingReferenceBuild.selector);
        reconcile.executeExternal(d, cfg, p, "");
    }

    /// @dev One plan with all three kinds of work. The migration must see the upgraded Margin, and
    ///      afterwards the deployment plans nothing.
    function test_execute_upgradesThenMigratesThenLists() public deployProfileOnly {
        DeployConfig memory cfg = config();
        pointMarginAtOtherCode();
        cfg = appendMarket(cfg, cfg.markets[0]);
        string[] memory m = new string[](1);
        m[0] = "0001-fixture.s.sol";
        Reconcile.Plan memory p = reconcile.plan(d, cfg, m);

        vm.recordLogs();
        reconcile.executeExternal(d, cfg, p, copyBuildInfoAsReference());

        address marginImpl = Upgrades.getImplementationAddress(d.margin.proxy);
        assertEq(keccak256(marginImpl.code), keccak256(vm.getDeployedCode("Margin.sol:Margin")), "Margin upgraded");
        assertEq(seenByMigration(), marginImpl, "migration ran after the upgrade");
        MarketRegistry mr = MarketRegistry(d.marketRegistry.proxy);
        assertEq(mr.riskAdmin(), address(0x9001), "migration applied");
        assertEq(mr.nextMarketId(), cfg.markets.length + 1, "appended market listed");

        Reconcile.Plan memory after_ = reconcile.plan(d, cfg, new string[](0));
        assertEq(after_.upgrades.length + after_.newMarkets, 0, "converged");
    }

    /// @dev Makes Margin's proxy run code that is not this checkout's.
    function pointMarginAtOtherCode() internal {
        address other = Upgrades.getImplementationAddress(d.tradeExecutor.proxy);
        vm.prank(Ownable(d.margin.proxyAdmin).owner());
        ProxyAdmin(d.margin.proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(d.margin.proxy), other, "");
    }

    function appendMarket(DeployConfig memory cfg, MarketEntry memory m) internal pure returns (DeployConfig memory) {
        MarketEntry[] memory longer = new MarketEntry[](cfg.markets.length + 1);
        for (uint256 i; i < cfg.markets.length; ++i) {
            longer[i] = cfg.markets[i];
        }
        longer[cfg.markets.length] = m;
        cfg.markets = longer;
        return cfg;
    }

    /// @dev This build stands in for the live commit's build, as script/lib/reference-build.sh makes it.
    function copyBuildInfoAsReference() internal returns (string memory refDir) {
        refDir = "reference-build-info";
        if (vm.exists(refDir)) vm.removeDir(refDir, true);
        vm.createDir(refDir, true);
        VmSafe.DirEntry[] memory entries = vm.readDir("out/build-info");
        for (uint256 i; i < entries.length; ++i) {
            vm.copyFile(entries[i].path, string.concat(refDir, "/", basename(entries[i].path)));
        }
    }

    function seenByMigration() internal view returns (address) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == Migration0001.Ran.selector) return abi.decode(logs[i].data, (address));
        }
        revert("migration did not run");
    }

    function basename(string memory path) internal pure returns (string memory) {
        bytes memory b = bytes(path);
        uint256 start = b.length;
        while (start > 0 && b[start - 1] != "/") --start;
        bytes memory out = new bytes(b.length - start);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[start + i];
        }
        return string(out);
    }
}
