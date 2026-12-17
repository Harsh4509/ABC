// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {LPEquity} from "src/LPEquity.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {IPricingBase} from "src/interfaces/IPricingBase.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {LPEquityTestBase} from "../../base/LPEquityTestBase.sol";

/// @notice LPEquity wiring: initializer and security-admin setters.
contract LPEquityAdminTest is LPEquityTestBase {
    function test_initialize_whenCalled_shouldWireAndSetConfig() public view {
        assertEq(address(lpEquity.accountManager()), address(am));
        assertEq(address(lpEquity.marketRegistry()), address(marketRegistry));
        assertTrue(lpEquity.pricingSigners(signer));
        assertEq(lpEquity.maxBundleAge(), MAX_BUNDLE_AGE);
        assertEq(lpEquity.window(), WINDOW);
        assertEq(lpEquity.maxAge(), MAX_AGE);
        assertEq(lpEquity.owner(), address(this));
        assertEq(lpEquity.currentRound().id, 0);
        assertEq(lpEquity.completeAt(), 0);
    }

    function test_initialize_whenCalledTwice_shouldRevert() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        lpEquity.initialize(rando, rando, rando, rando, 1, 1, 1);
    }

    function test_initialize_whenZeroWiring_shouldRevert() public {
        LPEquity impl = new LPEquity();
        vm.expectRevert(IPricingBase.ZeroAddress.selector);
        new TransparentUpgradeableProxy(
            address(impl),
            rando,
            abi.encodeCall(LPEquity.initialize, (rando, address(0), address(marketRegistry), signer, 1, 1, 1))
        );
        vm.expectRevert(IPricingBase.ZeroAddress.selector);
        new TransparentUpgradeableProxy(
            address(impl), rando, abi.encodeCall(LPEquity.initialize, (rando, address(am), address(0), signer, 1, 1, 1))
        );
    }

    function test_setters_whenSecurityAdmin_shouldUpdateAndEmit() public {
        vm.expectEmit(false, false, false, true);
        emit ILPEquity.WindowSet(45);
        lpEquity.setWindow(45);
        vm.expectEmit(false, false, false, true);
        emit ILPEquity.MaxAgeSet(600);
        lpEquity.setMaxAge(600);
        assertEq(lpEquity.window(), 45);
        assertEq(lpEquity.maxAge(), 600);
    }

    function test_setters_whenNotSecurityAdmin_shouldRevert() public {
        vm.startPrank(rando);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        lpEquity.setWindow(1);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        lpEquity.setMaxAge(1);
        vm.stopPrank();

        // the owner sets neither once the role is someone else's
        lpEquity.setSecurityAdmin(rando);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        lpEquity.setWindow(1);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        lpEquity.setMaxAge(1);
    }
}
