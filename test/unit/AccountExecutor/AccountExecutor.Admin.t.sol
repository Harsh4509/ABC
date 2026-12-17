// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {AccountExecutor} from "src/AccountExecutor.sol";
import {IAccountExecutor} from "src/interfaces/IAccountExecutor.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";

/// @notice AccountExecutor wiring: initializer and keeper management.
contract AccountExecutorAdminTest is AccountExecutorTestBase {
    function test_Initialize_OnceOnlyAndImplementationBricked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        accountExecutor.initialize(alice, address(am));
        AccountExecutor impl = new AccountExecutor();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(alice, address(am));
        assertEq(address(accountExecutor.accountManager()), address(am));
    }

    function test_initialize_whenAccountManagerIsZero_shouldRevert() public {
        AccountExecutor impl = new AccountExecutor();
        vm.expectRevert(IAccountExecutor.ZeroAddress.selector);
        new TransparentUpgradeableProxy(
            address(impl), owner, abi.encodeCall(AccountExecutor.initialize, (owner, address(0)))
        );
    }

    function test_SetKeeper_OnlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        accountExecutor.setKeeper(alice, true);
    }
}
