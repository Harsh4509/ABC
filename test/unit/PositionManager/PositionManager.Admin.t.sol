// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {PositionManager} from "src/PositionManager.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {implementationOf, proxyAdminOf} from "../../helpers/Proxies.sol";

/// @notice PositionManager wiring: initializer, owner and risk-admin setters, upgrades.
contract PositionManagerAdminTest is PositionManagerTestBase {
    function test_initialize_whenCalledTwice_shouldRevert() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        positionManager.initialize(rando, address(marketRegistry), 32);
    }

    function test_initialize_whenZeroMaxMarkets_shouldRevert() public {
        address impl = address(new PositionManager());
        vm.expectRevert(IPositionManager.ZeroCap.selector);
        new TransparentUpgradeableProxy(
            impl, owner, abi.encodeCall(PositionManager.initialize, (owner, address(marketRegistry), 0))
        );
    }

    function test_initialize_whenZeroMarketRegistry_shouldRevert() public {
        address impl = address(new PositionManager());
        vm.expectRevert(IPositionManager.ZeroAddress.selector);
        new TransparentUpgradeableProxy(
            impl, owner, abi.encodeCall(PositionManager.initialize, (owner, address(0), 32))
        );
    }

    function test_setLiquidationExecutor_whenZero_shouldRevert() public {
        vm.prank(owner);
        vm.expectRevert(IPositionManager.ZeroAddress.selector);
        positionManager.setLiquidationExecutor(address(0));
    }

    function test_adminSurface_whenCallerNotOwnerOrZeroArgs_shouldRevert() public {
        bytes memory unauthorized =
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, rando);
        vm.startPrank(rando);
        vm.expectRevert(unauthorized);
        positionManager.setTradeExecutor(rando);
        vm.expectRevert(unauthorized);
        positionManager.setMarketRegistry(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        positionManager.setMaxMarketsPerAccount(1);
        vm.stopPrank();

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        positionManager.setMaxMarketsPerAccount(1);

        vm.startPrank(owner);
        vm.expectRevert(IPositionManager.ZeroAddress.selector);
        positionManager.setTradeExecutor(address(0));
        vm.expectRevert(IPositionManager.ZeroAddress.selector);
        positionManager.setMarketRegistry(address(0));
        vm.stopPrank();

        vm.prank(riskAdmin);
        vm.expectRevert(IPositionManager.ZeroCap.selector);
        positionManager.setMaxMarketsPerAccount(0);
    }

    function test_adminSurface_whenOwnerSets_shouldUpdateAndEmit() public {
        address newExecutor = makeAddr("newExecutor");
        address newRegistry = makeAddr("newRegistry");

        vm.startPrank(owner);
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.TradeExecutorSet(newExecutor);
        positionManager.setTradeExecutor(newExecutor);
        assertEq(positionManager.tradeExecutor(), newExecutor);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.MarketRegistrySet(newRegistry);
        positionManager.setMarketRegistry(newRegistry);
        assertEq(address(positionManager.marketRegistry()), newRegistry);
        vm.stopPrank();

        vm.startPrank(riskAdmin);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.MaxMarketsPerAccountSet(7);
        positionManager.setMaxMarketsPerAccount(7);
        assertEq(positionManager.maxMarketsPerAccount(), 7);
        vm.stopPrank();
    }

    function test_upgrade_whenCalledViaProxyAdmin_shouldSwapImplementation() public {
        address newImpl = address(new PositionManager());
        ProxyAdmin admin = proxyAdminOf(address(positionManager));

        // only the ProxyAdmin's owner may upgrade
        vm.prank(rando);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, rando));
        admin.upgradeAndCall(ITransparentUpgradeableProxy(payable(address(positionManager))), newImpl, "");

        vm.prank(owner);
        admin.upgradeAndCall(ITransparentUpgradeableProxy(payable(address(positionManager))), newImpl, "");
        assertEq(implementationOf(address(positionManager)), newImpl);
    }
}
