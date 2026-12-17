// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {implementationOf, proxyAdminOf} from "../../helpers/Proxies.sol";

/// @notice MarketRegistry wiring: initializer, position manager and LP equity setters, upgrades.
contract MarketRegistryAdminTest is MarketRegistryTestBase {
    function test_initialize_whenCalledTwice_shouldRevert() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        marketRegistry.initialize(rando);
    }

    function test_setPositionManager_whenCallerOwner_shouldUpdateAndEmit() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit IMarketRegistry.PositionManagerSet(rando);
        marketRegistry.setPositionManager(rando);
        assertEq(marketRegistry.positionManager(), rando);
    }

    function test_setPositionManager_whenZeroAddress_shouldRevert() public {
        vm.prank(owner);
        vm.expectRevert(IMarketRegistry.ZeroAddress.selector);
        marketRegistry.setPositionManager(address(0));
    }

    function test_setPositionManager_whenCallerNotOwner_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(_unauthorized(rando));
        marketRegistry.setPositionManager(rando);
    }

    function test_setLPEquity_whenCallerOwner_shouldUpdateAndEmit() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit IMarketRegistry.LPEquitySet(rando);
        marketRegistry.setLPEquity(rando);
        assertEq(marketRegistry.lpEquity(), rando);
    }

    function test_setLPEquity_whenZeroAddress_shouldRevert() public {
        vm.prank(owner);
        vm.expectRevert(IMarketRegistry.ZeroAddress.selector);
        marketRegistry.setLPEquity(address(0));
    }

    function test_setLPEquity_whenCallerNotOwner_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(_unauthorized(rando));
        marketRegistry.setLPEquity(rando);
    }

    function test_upgrade_whenCallerNotProxyAdminOwner_shouldRevert() public {
        address newImpl = address(new MarketRegistry());

        vm.prank(rando);
        vm.expectRevert(_unauthorized(rando));
        proxyAdminOf(address(marketRegistry))
            .upgradeAndCall(ITransparentUpgradeableProxy(payable(address(marketRegistry))), newImpl, "");
    }

    function test_upgrade_whenCallerProxyAdminOwner_shouldSwapImplementation() public {
        address newImpl = address(new MarketRegistry());

        vm.prank(owner);
        proxyAdminOf(address(marketRegistry))
            .upgradeAndCall(ITransparentUpgradeableProxy(payable(address(marketRegistry))), newImpl, "");
        assertEq(implementationOf(address(marketRegistry)), newImpl);
    }

    function _unauthorized(address caller) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, caller);
    }
}
