// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";

import {AccountExecutor} from "src/AccountExecutor.sol";
import {AccountManager} from "src/AccountManager.sol";
import {LPEquity} from "src/LPEquity.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {RoleBase} from "src/RoleBase.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {CircleUsdcLib, IFiatToken} from "./lib/CircleUsdc.sol";
import {DeployConfig, DeployConfigLib, MarketEntry} from "./lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry, ProxySet} from "./lib/DeploymentRegistry.sol";
import {MarketListingLib} from "./lib/MarketListing.sol";

/// @title  Deploy
/// @notice Deploys and wires the whole V3 system from script/config/<deployment>.json, then writes
///         deployments/<deployment>.json. $DEPLOYMENT names the deployment; only the config differs
///         between deployments.
///
///         Order: collateral token (existing, or the Circle FiatToken mock when the config leaves it
///         zero) -> MarketRegistry -> PositionManager -> AccountManager -> Margin -> TradeExecutor ->
///         LiquidationExecutor -> AccountExecutor -> LPEquity -> deployer takes the named roles -> cross
///         wiring -> keepers and halters -> withdrawal timelock -> markets -> role handoff -> ownership
///         handoff.
///
///         Every proxy is an OpenZeppelin v5 TransparentUpgradeableProxy with its own ProxyAdmin. The
///         ProxyAdmin owner is the configured admin from the start; the deployer owns the logic
///         contracts and holds the named roles only while wiring and listing, and hands them to the
///         configured holders as the last step. Zero addresses in the config mean the deployer keeps
///         that role, except the named roles, where zero means the owner holds it.
///
///         The withdrawal timelock is a plain OpenZeppelin TimelockController, not a proxy: the
///         approvers propose, the rejecters cancel, anyone executes, and the admin (the ProxyAdmin
///         owner) can change its roles directly, so a rogue rejecter cannot block its own removal.
///
///         Run with FOUNDRY_PROFILE=deploy (ffi + build info for the upgrade-safety validator).
contract Deploy is Script {
    using DeployConfigLib for address;

    error AlreadyDeployed(string path);

    function run() external returns (Deployment memory d) {
        DeployConfig memory cfg = DeployConfigLib.load(DeployConfigLib.deploymentName());
        guard(cfg, vm.envOr("ALLOW_REDEPLOY", false));

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        d = deploy(cfg, deployer);
        vm.stopBroadcast();

        // A dry run's addresses are simulated; writing them would make the next run refuse to
        // deploy over a deployment that does not exist.
        if (vm.isContext(VmSafe.ForgeContext.ScriptDryRun)) {
            console2.log("dry run: registry not written");
            return d;
        }
        DeploymentRegistry.write(d);
        console2.log("deployment written to", DeploymentRegistry.pathFor(d.name));
    }

    /// @dev Test hook for the guard; external so expectRevert can target it. Tests pass the redeploy
    ///      flag directly because the environment is shared by every test thread.
    function guardExternal(DeployConfig memory cfg, bool allowRedeploy) external view {
        guard(cfg, allowRedeploy);
    }

    /// @dev Refuses to overwrite a live deployment.
    function guard(DeployConfig memory cfg, bool allowRedeploy) internal view {
        if (DeploymentRegistry.exists(cfg.name) && !allowRedeploy) {
            revert AlreadyDeployed(DeploymentRegistry.pathFor(cfg.name));
        }
    }

    /// @notice The full deploy, callable from tests without broadcasting. `deployer` must be the
    ///         sender of every call made here (the broadcaster, or the calling contract in tests).
    function deploy(DeployConfig memory cfg, address deployer) public returns (Deployment memory d) {
        d.name = cfg.name;
        d.chainId = block.chainid;
        d.deployedAt = block.timestamp;
        d.note = vm.envOr("DEPLOY_NOTE", string(""));
        d.deployer = deployer;
        d.admin = cfg.admin.orDeployer(deployer);

        // ── collateral ──
        if (cfg.collateralToken == address(0)) {
            address usdcAdmin = d.admin == deployer ? CircleUsdcLib.DEAD : d.admin;
            d.collateralToken = CircleUsdcLib.deployMock(deployer, usdcAdmin);
            d.collateralTokenIsMock = true;
            console2.log("mock USDC (Circle FiatTokenV2_2) deployed at", d.collateralToken);
            if (cfg.roles.minter != address(0)) {
                IFiatToken(d.collateralToken).configureMinter(cfg.roles.minter, type(uint256).max);
                console2.log("mock USDC minter", cfg.roles.minter);
            }
        } else {
            d.collateralToken = cfg.collateralToken;
            console2.log("using existing collateral token", d.collateralToken);
        }
        require(
            IERC20Metadata(d.collateralToken).decimals() == ScaleLib.DECIMALS,
            "collateral decimals differ from ScaleLib.DECIMALS"
        );

        // ── core contracts: deployer is temporary owner of the logic, admin owns every ProxyAdmin ──
        d.marketRegistry = proxy("MarketRegistry.sol", d.admin, abi.encodeCall(MarketRegistry.initialize, (deployer)));
        d.positionManager = proxy(
            "PositionManager.sol",
            d.admin,
            abi.encodeCall(
                PositionManager.initialize, (deployer, d.marketRegistry.proxy, cfg.params.maxMarketsPerAccount)
            )
        );
        d.accountManager = proxy(
            "AccountManager.sol", d.admin, abi.encodeCall(AccountManager.initialize, (deployer, d.collateralToken))
        );
        d.margin = proxy(
            "Margin.sol",
            d.admin,
            abi.encodeCall(
                Margin.initialize, (deployer, d.accountManager.proxy, d.positionManager.proxy, d.marketRegistry.proxy)
            )
        );
        address pricingSigner = cfg.roles.pricingSigner.orDeployer(deployer);
        d.tradeExecutor = proxy(
            "TradeExecutor.sol",
            d.admin,
            abi.encodeCall(
                TradeExecutor.initialize,
                (
                    deployer,
                    d.margin.proxy,
                    d.accountManager.proxy,
                    d.positionManager.proxy,
                    d.marketRegistry.proxy,
                    pricingSigner,
                    cfg.params.maxBundleAge,
                    cfg.params.cancelDelay
                )
            )
        );
        d.liquidationExecutor = proxy(
            "LiquidationExecutor.sol",
            d.admin,
            abi.encodeCall(
                LiquidationExecutor.initialize,
                (
                    deployer,
                    d.margin.proxy,
                    d.accountManager.proxy,
                    d.positionManager.proxy,
                    d.marketRegistry.proxy,
                    pricingSigner,
                    cfg.params.maxBundleAge
                )
            )
        );
        d.accountExecutor = proxy(
            "AccountExecutor.sol",
            d.admin,
            abi.encodeCall(AccountExecutor.initialize, (deployer, d.accountManager.proxy))
        );
        d.lpEquity = proxy(
            "LPEquity.sol",
            d.admin,
            abi.encodeCall(
                LPEquity.initialize,
                (
                    deployer,
                    d.accountManager.proxy,
                    d.marketRegistry.proxy,
                    pricingSigner,
                    cfg.params.maxBundleAge,
                    cfg.params.lpEquityWindow,
                    cfg.params.lpEquityMaxAge
                )
            )
        );

        // the deployer lists markets and sets halters, so it holds every named role until the handoff
        setRoles(d, deployer, deployer, deployer);
        wire(cfg, d, deployer);
        listMarkets(MarketRegistry(d.marketRegistry.proxy), cfg.markets);
        handoff(cfg, d, deployer);
    }

    /// @dev The eight contracts that carry the owner and the named roles.
    function roleHolders(Deployment memory d) internal pure returns (RoleBase[8] memory) {
        return [
            RoleBase(d.marketRegistry.proxy),
            RoleBase(d.positionManager.proxy),
            RoleBase(d.accountManager.proxy),
            RoleBase(d.margin.proxy),
            RoleBase(d.tradeExecutor.proxy),
            RoleBase(d.liquidationExecutor.proxy),
            RoleBase(d.accountExecutor.proxy),
            RoleBase(d.lpEquity.proxy)
        ];
    }

    /// @dev Sets the three named roles on every contract. The deployer must still own them.
    function setRoles(Deployment memory d, address securityAdmin, address riskAdmin, address operator) internal {
        RoleBase[8] memory c = roleHolders(d);
        for (uint256 i; i < c.length; ++i) {
            c[i].setSecurityAdmin(securityAdmin);
            c[i].setRiskAdmin(riskAdmin);
            c[i].setOperator(operator);
        }
    }

    /// @dev The configured logic owner, and each named role's holder after the handoff.
    function finalHolders(DeployConfig memory cfg, Deployment memory d)
        internal
        pure
        returns (address owner, address securityAdmin, address riskAdmin, address operator)
    {
        owner = cfg.owner.orDeployer(d.admin);
        securityAdmin = cfg.roles.securityAdmin.orDeployer(owner);
        riskAdmin = cfg.roles.riskAdmin.orDeployer(owner);
        operator = cfg.roles.operator.orDeployer(owner);
    }

    function proxy(string memory artifact, address proxyAdminOwner, bytes memory init)
        internal
        returns (ProxySet memory p)
    {
        p.proxy = Upgrades.deployTransparentProxy(artifact, proxyAdminOwner, init);
        p.proxyAdmin = Upgrades.getAdminAddress(p.proxy);
        console2.log(artifact, "proxy", p.proxy);
    }

    function wire(DeployConfig memory cfg, Deployment memory d, address deployer) internal {
        AccountManager am = AccountManager(d.accountManager.proxy);
        MarketRegistry mr = MarketRegistry(d.marketRegistry.proxy);
        PositionManager pm = PositionManager(d.positionManager.proxy);

        am.setTradeExecutor(d.tradeExecutor.proxy);
        am.setAccountExecutor(d.accountExecutor.proxy);
        am.setLiquidationExecutor(d.liquidationExecutor.proxy);
        am.setPositionManager(d.positionManager.proxy);
        am.setLPEquity(d.lpEquity.proxy);
        am.setLP(cfg.roles.lp);

        mr.setPositionManager(d.positionManager.proxy);
        mr.setLPEquity(d.lpEquity.proxy);

        pm.setTradeExecutor(d.tradeExecutor.proxy);
        pm.setLiquidationExecutor(d.liquidationExecutor.proxy);

        // keepers on the four keeper-gated doors
        address[] memory keepers = cfg.roles.keepers;
        if (keepers.length == 0) {
            keepers = new address[](1);
            keepers[0] = deployer;
        }
        for (uint256 i; i < keepers.length; ++i) {
            TradeExecutor(d.tradeExecutor.proxy).setKeeper(keepers[i], true);
            LiquidationExecutor(d.liquidationExecutor.proxy).setKeeper(keepers[i], true);
            AccountExecutor(d.accountExecutor.proxy).setKeeper(keepers[i], true);
            LPEquity(d.lpEquity.proxy).setKeeper(keepers[i], true);
        }

        // halters on the same four doors: the configured ones, and the final holder of each named
        // role, since the halter list is the only way to halt a door
        (, address securityAdmin, address riskAdmin, address operator) = finalHolders(cfg, d);
        address[] memory halters = new address[](cfg.roles.halters.length + 3);
        for (uint256 i; i < cfg.roles.halters.length; ++i) {
            halters[i] = cfg.roles.halters[i];
        }
        halters[halters.length - 3] = securityAdmin;
        halters[halters.length - 2] = riskAdmin;
        halters[halters.length - 1] = operator;
        for (uint256 i; i < halters.length; ++i) {
            TradeExecutor(d.tradeExecutor.proxy).setHalter(halters[i], true);
            LiquidationExecutor(d.liquidationExecutor.proxy).setHalter(halters[i], true);
            AccountExecutor(d.accountExecutor.proxy).setHalter(halters[i], true);
            LPEquity(d.lpEquity.proxy).setHalter(halters[i], true);
        }

        d.withdrawalTimelock = deployWithdrawalTimelock(cfg, d.admin, deployer);
        AccountExecutor(d.accountExecutor.proxy).setWithdrawalPayer(d.withdrawalTimelock, true);
    }

    /// @dev The timelock every withdrawal payout goes through. Approvers schedule, rejecters cancel,
    ///      execution is open because the account door's halt still stops it. The deployer is the
    ///      admin only while granting cancellers, then hands the admin role to `admin`.
    function deployWithdrawalTimelock(DeployConfig memory cfg, address admin, address deployer)
        internal
        returns (address)
    {
        address[] memory executors = new address[](1); // address(0): anyone may execute
        TimelockController timelock = new TimelockController(
            cfg.params.withdrawalDelay, orDeployer(cfg.roles.approvers, deployer), executors, deployer
        );
        address[] memory rejecters = orDeployer(cfg.roles.rejecters, deployer);
        for (uint256 i; i < rejecters.length; ++i) {
            timelock.grantRole(timelock.CANCELLER_ROLE(), rejecters[i]);
        }
        if (admin != deployer) {
            timelock.grantRole(timelock.DEFAULT_ADMIN_ROLE(), admin);
            timelock.renounceRole(timelock.DEFAULT_ADMIN_ROLE(), deployer);
        }
        console2.log("withdrawal timelock", address(timelock));
        return address(timelock);
    }

    /// @dev The configured holders of a role, or the deployer alone when none is configured.
    function orDeployer(address[] memory holders, address deployer) internal pure returns (address[] memory) {
        if (holders.length != 0) return holders;
        address[] memory only = new address[](1);
        only[0] = deployer;
        return only;
    }

    function listMarkets(MarketRegistry mr, MarketEntry[] memory markets) internal {
        for (uint256 i; i < markets.length; ++i) {
            MarketListingLib.list(mr, markets[i]);
        }
    }

    /// @dev Hands the named roles to their configured holders, then ownership. Ownership stays
    ///      with the deployer when the config leaves owner and admin zero.
    function handoff(DeployConfig memory cfg, Deployment memory d, address deployer) internal {
        (address owner, address securityAdmin, address riskAdmin, address operator) = finalHolders(cfg, d);
        setRoles(d, securityAdmin, riskAdmin, operator);
        console2.log("security admin", securityAdmin);
        console2.log("risk admin", riskAdmin);
        console2.log("operator", operator);

        if (owner == deployer) return;
        RoleBase[8] memory c = roleHolders(d);
        for (uint256 i; i < c.length; ++i) {
            c[i].transferOwnership(owner);
        }
        console2.log("ownership transferred to", owner);
    }
}
