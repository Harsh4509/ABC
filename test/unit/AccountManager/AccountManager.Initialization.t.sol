// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {AccountManager} from "src/AccountManager.sol";
import {IAccountManager, MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";

contract AccountManagerInitializationTest is AccountManagerTestBase {
    using AccountLib for address;

    function test_InitializeSetsOwnerRolesAndTokenAndLeavesWiringUnset() public {
        AccountManager freshImplementation = new AccountManager();
        AccountManager fresh = AccountManager(
            address(
                new ERC1967Proxy(
                    address(freshImplementation), abi.encodeCall(AccountManager.initialize, (owner, address(token)))
                )
            )
        );

        assertEq(fresh.owner(), owner);
        assertEq(fresh.riskAdmin(), address(0));
        assertEq(fresh.collateralToken(), address(token));
        assertEq(fresh.tradeExecutor(), address(0));
        assertEq(fresh.accountExecutor(), address(0));
        assertEq(fresh.liquidationExecutor(), address(0));
        assertEq(fresh.lp(), address(0));
        assertEq(fresh.positionManager(), address(0));
        assertFalse(fresh.depositsPaused());
        assertEq(fresh.totalDeposits(), 0);
    }

    function test_InitializeRejectsZeroOrUnsupportedToken() public {
        AccountManager freshImplementation = new AccountManager();
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        new ERC1967Proxy(address(freshImplementation), abi.encodeCall(AccountManager.initialize, (owner, address(0))));

        MockERC20 mismatched = new MockERC20(18);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.UnsupportedDecimals.selector, uint8(18)));
        new ERC1967Proxy(
            address(freshImplementation), abi.encodeCall(AccountManager.initialize, (owner, address(mismatched)))
        );
    }

    function test_InitializeCannotRunTwice() public {
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        manager.initialize(owner, address(token));
    }

    function test_ImplementationCannotBeInitialized() public {
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        implementation.initialize(owner, address(token));
    }

    function test_ConfigAndDerivedAccountViews() public view {
        assertEq(manager.collateralToken(), address(token));
        assertEq(manager.tradeExecutor(), tradeExecutor);
        assertEq(manager.accountExecutor(), accountExecutor);
        assertEq(manager.liquidationExecutor(), liquidationExecutor);
        assertEq(manager.lp(), lp);
        assertEq(manager.positionManager(), address(positions));
        assertEq(manager.lpAccount(), lp.mainOf());
        assertEq(uint8(manager.subStatusOf(lp.mainOf())), uint8(SubStatus.OPEN));
        assertEq(uint8(manager.modeOf(lp.mainOf())), uint8(MarginMode.CROSS));
    }
}
