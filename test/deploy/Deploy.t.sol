// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Options, Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";

import {AccountExecutor} from "src/AccountExecutor.sol";
import {AccountManager} from "src/AccountManager.sol";
import {LPEquity} from "src/LPEquity.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {RoleBase} from "src/RoleBase.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {Deploy} from "script/Deploy.s.sol";
import {CircleUsdcLib, IFiatToken} from "script/lib/CircleUsdc.sol";
import {DeployConfig, DeployConfigLib, MarketEntry} from "script/lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry} from "script/lib/DeploymentRegistry.sol";

/// @notice Runs script/Deploy.s.sol against the in-process chain exactly as the wrapper would run it
///         on a testnet (anvil config, chain id 31337), then checks the wiring, the market list, the
///         mock USDC and an upgrade through the ProxyAdmin. Needs FOUNDRY_PROFILE=deploy (ffi for the
///         upgrade-safety validator and the Circle artifacts under out-usdc), and skips otherwise.
contract DeployTest is Test {
    Deploy internal script;
    address internal deployer;

    modifier deployProfileOnly() {
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("")))) != keccak256("deploy")) {
            vm.skip(true, "needs FOUNDRY_PROFILE=deploy");
            return;
        }
        _;
    }

    function setUp() public {
        // every test thread sets the same value, so the shared environment stays consistent
        vm.setEnv("DEPLOYMENT", "anvil");
        script = new Deploy();
    }

    function loadCfg() internal view returns (DeployConfig memory) {
        return DeployConfigLib.load("anvil");
    }

    /// @dev Full run as the wrapper does it: broadcast from the default sender, registry written.
    function runScript() internal returns (Deployment memory d) {
        vm.setEnv("ALLOW_REDEPLOY", "true");
        d = script.run();
        deployer = d.deployer;
    }

    function test_run_writesRegistryAndOwnership() public deployProfileOnly {
        Deployment memory d = runScript();
        assertTrue(DeploymentRegistry.exists("anvil"), "registry written");
        Deployment memory back = DeploymentRegistry.read("anvil");
        assertEq(back.name, "anvil");
        assertEq(back.margin.proxy, d.margin.proxy, "registry round trip");
        assertEq(back.margin.proxyAdmin, d.margin.proxyAdmin, "registry round trip");
        assertTrue(d.withdrawalTimelock != address(0));
        assertEq(back.withdrawalTimelock, d.withdrawalTimelock, "registry round trip");
        assertEq(back.lpEquity.proxy, d.lpEquity.proxy, "registry round trip");
        // a registry written before the timelock and LPEquity existed still reads, without them
        Deployment memory old = DeploymentRegistry.read("sepolia-staging");
        assertEq(old.withdrawalTimelock, address(0));
        assertEq(old.lpEquity.proxy, address(0));

        // admin left zero, so the deployer keeps everything, including every ProxyAdmin
        address[8] memory proxies = [
            d.accountManager.proxy,
            d.marketRegistry.proxy,
            d.positionManager.proxy,
            d.margin.proxy,
            d.tradeExecutor.proxy,
            d.liquidationExecutor.proxy,
            d.accountExecutor.proxy,
            d.lpEquity.proxy
        ];
        for (uint256 i; i < proxies.length; ++i) {
            assertEq(Ownable(proxies[i]).owner(), deployer, "logic owner");
            assertEq(Ownable(Upgrades.getAdminAddress(proxies[i])).owner(), deployer, "proxy admin owner");
            assertTrue(Upgrades.getImplementationAddress(proxies[i]).code.length > 0, "impl has code");
        }
        assertEq(d.accountManager.proxyAdmin, Upgrades.getAdminAddress(d.accountManager.proxy));
    }

    function test_run_wiresContracts() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        Deployment memory d = runScript();
        AccountManager am = AccountManager(d.accountManager.proxy);
        MarketRegistry mr = MarketRegistry(d.marketRegistry.proxy);
        PositionManager pm = PositionManager(d.positionManager.proxy);

        assertEq(am.collateralToken(), d.collateralToken);
        assertEq(am.tradeExecutor(), d.tradeExecutor.proxy);
        assertEq(am.accountExecutor(), d.accountExecutor.proxy);
        assertEq(am.liquidationExecutor(), d.liquidationExecutor.proxy);
        assertEq(am.positionManager(), d.positionManager.proxy);
        assertEq(am.lpEquity(), d.lpEquity.proxy);
        assertEq(mr.lpEquity(), d.lpEquity.proxy);
        assertEq(am.lp(), cfg.roles.lp);
        // zero roles in the anvil config: the owner, here the deployer, holds every one
        assertEq(am.riskAdmin(), deployer);
        assertEq(mr.riskAdmin(), deployer);
        assertEq(mr.operator(), deployer);
        assertEq(mr.securityAdmin(), deployer);
        assertEq(mr.positionManager(), d.positionManager.proxy);
        assertEq(address(pm.marketRegistry()), d.marketRegistry.proxy);
        assertEq(pm.tradeExecutor(), d.tradeExecutor.proxy);
        assertEq(pm.liquidationExecutor(), d.liquidationExecutor.proxy);
        assertEq(pm.maxMarketsPerAccount(), cfg.params.maxMarketsPerAccount);
    }

    function test_run_wiresDoors() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        Deployment memory d = runScript();
        Margin margin = Margin(d.margin.proxy);
        TradeExecutor te = TradeExecutor(d.tradeExecutor.proxy);
        LiquidationExecutor le = LiquidationExecutor(d.liquidationExecutor.proxy);
        AccountExecutor ae = AccountExecutor(d.accountExecutor.proxy);
        LPEquity lpe = LPEquity(d.lpEquity.proxy);

        assertEq(address(margin.accountManager()), d.accountManager.proxy);
        assertEq(address(margin.positionManager()), d.positionManager.proxy);
        assertEq(address(margin.marketRegistry()), d.marketRegistry.proxy);
        assertEq(address(te.margin()), address(margin));
        assertEq(address(le.margin()), address(margin));
        assertEq(te.maxBundleAge(), cfg.params.maxBundleAge);
        assertEq(te.cancelDelay(), cfg.params.cancelDelay);
        assertTrue(te.pricingSigners(deployer) && le.pricingSigners(deployer), "deployer is signer");
        assertTrue(te.keepers(deployer) && le.keepers(deployer) && ae.keepers(deployer), "deployer is keeper");
        assertTrue(te.halters(deployer) && le.halters(deployer) && ae.halters(deployer), "deployer is halter");
        assertFalse(te.halted() || le.halted() || ae.halted(), "doors start open");
        assertEq(address(ae.accountManager()), d.accountManager.proxy);

        assertEq(address(lpe.accountManager()), d.accountManager.proxy);
        assertEq(address(lpe.marketRegistry()), d.marketRegistry.proxy);
        assertEq(lpe.maxBundleAge(), cfg.params.maxBundleAge);
        assertEq(lpe.window(), cfg.params.lpEquityWindow);
        assertEq(lpe.maxAge(), cfg.params.lpEquityMaxAge);
        assertTrue(lpe.pricingSigners(deployer) && lpe.keepers(deployer) && lpe.halters(deployer), "LP door");
        assertFalse(lpe.halted(), "the LP door starts open");

        TimelockController tl = TimelockController(payable(d.withdrawalTimelock));
        assertTrue(ae.withdrawalPayers(address(tl)), "the timelock pays");
        assertFalse(ae.withdrawalPayers(deployer), "the deployer does not");
        assertEq(tl.getMinDelay(), cfg.params.withdrawalDelay);
        assertTrue(tl.hasRole(tl.PROPOSER_ROLE(), deployer), "deployer approves when none is configured");
        assertTrue(tl.hasRole(tl.CANCELLER_ROLE(), deployer), "deployer rejects when none is configured");
        assertTrue(tl.hasRole(tl.EXECUTOR_ROLE(), address(0)), "anyone executes");
    }

    function test_run_listsMarketsInConfigOrder() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        Deployment memory d = runScript();
        MarketRegistry mr = MarketRegistry(d.marketRegistry.proxy);
        assertEq(mr.nextMarketId(), cfg.markets.length + 1);
        for (uint16 i; i < cfg.markets.length; ++i) {
            assertMarket(mr, i + 1, cfg.markets[i]);
        }
    }

    function assertMarket(MarketRegistry mr, uint16 id, MarketEntry memory m) internal view {
        IMarketRegistry.MarketConfig memory c = mr.configOf(id);
        assertEq(uint8(mr.statusOf(id)), uint8(IMarketRegistry.MarketStatus.ACTIVE), m.symbol);
        assertEq(c.name, m.symbol);
        assertEq(c.imrFraction, m.imrFraction, m.symbol);
        assertEq(c.mmrFactor, m.mmrFactor, m.symbol);
        assertEq(c.bmrFactor, m.bmrFactor, m.symbol);
        assertEq(c.liqPenaltyRate, m.liqPenaltyRate, m.symbol);
        assertEq(c.maxCommission, m.maxCommission, m.symbol);
        assertEq(c.stepSize, m.stepSize, m.symbol);
        assertEq(c.minSize, m.minSize, m.symbol);
        assertEq(c.maxOINotionalLong, m.maxOINotionalLong, m.symbol);
        assertEq(c.maxOINotionalShort, m.maxOINotionalShort, m.symbol);
        assertEq(c.accrualCaps.maxFundingRate, m.maxFundingRate, m.symbol);
        assertEq(c.accrualCaps.maxFundingMarkup, m.maxFundingMarkup, m.symbol);
        assertEq(c.accrualCaps.maxBorrowRate, m.maxBorrowRate, m.symbol);
        assertEq(c.accrualCaps.maxRollPerUnit, m.maxRollPerUnit, m.symbol);
        assertEq(c.accrualCaps.maxDivPerUnit, m.maxDivPerUnit, m.symbol);
        assertEq(mr.splitFactorOf(id), 1e18, m.symbol);
    }

    function test_run_mockUsdcLooksLikeMainnet() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        Deployment memory d = runScript();
        assertTrue(d.collateralTokenIsMock);
        IERC20Metadata usdc = IERC20Metadata(d.collateralToken);
        assertEq(usdc.name(), "USD Coin");
        assertEq(usdc.symbol(), "USDC");
        assertEq(usdc.decimals(), 6);
        assertEq(IFiatToken(d.collateralToken).masterMinter(), deployer);
        assertEq(Ownable(d.collateralToken).owner(), deployer);

        // Circle proxy admin was moved off the deployer so the deployer can use the token.
        bytes32 adminSlot = keccak256("org.zeppelinos.proxy.admin");
        assertEq(address(uint160(uint256(vm.load(d.collateralToken, adminSlot)))), CircleUsdcLib.DEAD);

        // faucet path, then the LP seeds its ledger account
        address lp = cfg.roles.lp;
        vm.prank(deployer);
        CircleUsdcLib.mint(d.collateralToken, lp, 1_000_000e6);
        assertEq(usdc.balanceOf(lp), 1_000_000e6);
        AccountManager am = AccountManager(d.accountManager.proxy);
        vm.startPrank(lp);
        usdc.approve(address(am), 1_000_000e6);
        am.depositFromLP(1_000_000e6);
        vm.stopPrank();
        assertEq(am.balanceOf(am.lpAccount()), 1_000_000e6);
    }

    /// @dev A separate admin and every role filled. Called without broadcast, so the script
    ///      contract itself is the deployer.
    function test_deploy_handsOffToAdmin() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        address admin = makeAddr("admin");
        cfg.admin = admin;
        cfg.roles.securityAdmin = makeAddr("securityAdmin");
        cfg.roles.riskAdmin = makeAddr("riskAdmin");
        cfg.roles.operator = makeAddr("operator");
        cfg.roles.pricingSigner = makeAddr("signer");
        cfg.roles.keepers = new address[](2);
        cfg.roles.keepers[0] = makeAddr("keeper0");
        cfg.roles.keepers[1] = makeAddr("keeper1");
        cfg.roles.halters = new address[](1);
        cfg.roles.halters[0] = makeAddr("watcher");
        cfg.roles.approvers = new address[](1);
        cfg.roles.approvers[0] = makeAddr("approverSafe");
        cfg.roles.rejecters = new address[](2);
        cfg.roles.rejecters[0] = makeAddr("rejecter0");
        cfg.roles.rejecters[1] = makeAddr("rejecter1");

        Deployment memory out = script.deploy(cfg, address(script));

        AccountManager am = AccountManager(out.accountManager.proxy);
        assertEq(am.owner(), admin);
        assertEq(Ownable(out.accountManager.proxyAdmin).owner(), admin);
        assertEq(Ownable(out.margin.proxyAdmin).owner(), admin);
        assertEq(MarketRegistry(out.marketRegistry.proxy).owner(), admin);
        assertEq(TradeExecutor(out.tradeExecutor.proxy).owner(), admin);
        address[8] memory proxies = [
            out.accountManager.proxy,
            out.marketRegistry.proxy,
            out.positionManager.proxy,
            out.margin.proxy,
            out.tradeExecutor.proxy,
            out.liquidationExecutor.proxy,
            out.accountExecutor.proxy,
            out.lpEquity.proxy
        ];
        for (uint256 i; i < proxies.length; ++i) {
            assertEq(RoleBase(proxies[i]).securityAdmin(), cfg.roles.securityAdmin, "security admin");
            assertEq(RoleBase(proxies[i]).riskAdmin(), cfg.roles.riskAdmin, "risk admin");
            assertEq(RoleBase(proxies[i]).operator(), cfg.roles.operator, "operator");
        }
        TradeExecutor te = TradeExecutor(out.tradeExecutor.proxy);
        LiquidationExecutor le = LiquidationExecutor(out.liquidationExecutor.proxy);
        AccountExecutor ae = AccountExecutor(out.accountExecutor.proxy);
        address[3] memory named = [cfg.roles.securityAdmin, cfg.roles.riskAdmin, cfg.roles.operator];
        for (uint256 i; i < named.length; ++i) {
            assertTrue(te.halters(named[i]) && le.halters(named[i]) && ae.halters(named[i]), "named roles halt");
        }
        assertLPDoorHandedOff(cfg, LPEquity(out.lpEquity.proxy));
        assertTrue(te.pricingSigners(cfg.roles.pricingSigner));
        assertFalse(te.pricingSigners(address(script)), "deployer is not a signer when one is configured");
        assertTrue(te.keepers(cfg.roles.keepers[1]));
        assertFalse(te.keepers(address(script)), "deployer is not a keeper when keepers are configured");
        assertTrue(
            te.halters(cfg.roles.halters[0]) && AccountExecutor(out.accountExecutor.proxy).halters(cfg.roles.halters[0])
        );
        assertFalse(te.halters(address(script)), "deployer is not a halter when halters are configured");
        TimelockController tl = TimelockController(payable(out.withdrawalTimelock));
        assertTrue(AccountExecutor(out.accountExecutor.proxy).withdrawalPayers(address(tl)));
        assertTrue(tl.hasRole(tl.PROPOSER_ROLE(), cfg.roles.approvers[0]));
        assertTrue(tl.hasRole(tl.CANCELLER_ROLE(), cfg.roles.approvers[0]), "a proposer may withdraw its proposal");
        assertTrue(
            tl.hasRole(tl.CANCELLER_ROLE(), cfg.roles.rejecters[0])
                && tl.hasRole(tl.CANCELLER_ROLE(), cfg.roles.rejecters[1])
        );
        assertFalse(tl.hasRole(tl.PROPOSER_ROLE(), cfg.roles.rejecters[0]), "a rejecter cannot approve");
        // the admin outside the timelock can remove a rogue rejecter at once
        assertTrue(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), admin));
        bytes32[3] memory roles = [tl.DEFAULT_ADMIN_ROLE(), tl.PROPOSER_ROLE(), tl.CANCELLER_ROLE()];
        for (uint256 i; i < roles.length; ++i) {
            assertFalse(tl.hasRole(roles[i], address(script)), "deployer holds none");
        }
        bytes32 canceller = tl.CANCELLER_ROLE();
        vm.prank(admin);
        tl.revokeRole(canceller, cfg.roles.rejecters[0]);
        assertFalse(tl.hasRole(tl.CANCELLER_ROLE(), cfg.roles.rejecters[0]));
        // the mock's proxy admin follows the system admin
        bytes32 adminSlot = keccak256("org.zeppelinos.proxy.admin");
        assertEq(address(uint160(uint256(vm.load(out.collateralToken, adminSlot)))), admin);
    }

    function assertLPDoorHandedOff(DeployConfig memory cfg, LPEquity lpe) internal view {
        assertEq(lpe.owner(), cfg.admin);
        assertTrue(lpe.halters(cfg.roles.securityAdmin) && lpe.halters(cfg.roles.halters[0]), "LP door halters");
        assertTrue(lpe.pricingSigners(cfg.roles.pricingSigner) && lpe.keepers(cfg.roles.keepers[0]), "LP door");
        assertFalse(lpe.keepers(address(script)) || lpe.pricingSigners(address(script)), "deployer drops out");
        assertFalse(lpe.halters(address(script)), "deployer is not an LP door halter");
    }

    /// @dev Testnet shape: the deployer keeps the ProxyAdmins, an operator owns the logic contracts
    ///      and may mint the mock USDC.
    function test_deploy_handsOwnershipToOwnerAndAddsMinter() public deployProfileOnly {
        DeployConfig memory cfg = loadCfg();
        address operator = makeAddr("operator");
        cfg.owner = operator;
        cfg.roles.minter = operator;

        Deployment memory out = script.deploy(cfg, address(script));

        address[8] memory proxies = [
            out.accountManager.proxy,
            out.marketRegistry.proxy,
            out.positionManager.proxy,
            out.margin.proxy,
            out.tradeExecutor.proxy,
            out.liquidationExecutor.proxy,
            out.accountExecutor.proxy,
            out.lpEquity.proxy
        ];
        for (uint256 i; i < proxies.length; ++i) {
            assertEq(Ownable(proxies[i]).owner(), operator, "logic owner");
            assertEq(Ownable(Upgrades.getAdminAddress(proxies[i])).owner(), address(script), "proxy admin owner");
        }
        vm.prank(operator);
        CircleUsdcLib.mint(out.collateralToken, operator, 1e6);
        assertEq(IERC20Metadata(out.collateralToken).balanceOf(operator), 1e6, "operator can mint");
    }

    function test_run_refusesSecondDeployWithoutFlag() public deployProfileOnly {
        runScript();
        vm.expectRevert(abi.encodeWithSelector(Deploy.AlreadyDeployed.selector, DeploymentRegistry.pathFor("anvil")));
        script.guardExternal(loadCfg(), false);
    }

    /// @dev The live version's build info is copied to reference-build-info, and the ProxyAdmin
    ///      owner (deployer) swaps Margin's implementation through openzeppelin-foundry-upgrades,
    ///      validated against that reference.
    function test_upgradeThroughProxyAdmin() public deployProfileOnly {
        Deployment memory d = runScript();
        address before = Upgrades.getImplementationAddress(d.margin.proxy);

        string memory refDir = "reference-build-info";
        if (vm.exists(refDir)) vm.removeDir(refDir, true);
        vm.createDir(refDir, true);
        VmSafe.DirEntry[] memory entries = vm.readDir("out/build-info");
        for (uint256 i; i < entries.length; ++i) {
            vm.copyFile(entries[i].path, string.concat(refDir, "/", basename(entries[i].path)));
        }
        Options memory opts;
        opts.referenceBuildInfoDir = refDir;
        opts.referenceContract = "reference-build-info:Margin";
        vm.startPrank(deployer);
        Upgrades.upgradeProxy(d.margin.proxy, "Margin.sol", "", opts);
        vm.stopPrank();
        address after_ = Upgrades.getImplementationAddress(d.margin.proxy);
        assertTrue(after_ != before, "new implementation");
        assertEq(address(Margin(d.margin.proxy).accountManager()), d.accountManager.proxy, "state survives");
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
