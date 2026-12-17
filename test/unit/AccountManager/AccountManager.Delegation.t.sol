// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Authority, IAccountManager, MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerDelegationTest is AccountManagerTestBase {
    using AccountLib for address;

    address internal delegate = makeAddr("delegate");

    function _grant(bytes32 scope, address who, bool allowed) internal {
        vm.prank(accountExecutor);
        manager.setDelegateFor(scope, who, allowed, 0);
    }

    function _grantUntil(bytes32 scope, address who, uint64 until) internal {
        vm.prank(accountExecutor);
        manager.setDelegateFor(scope, who, true, until);
    }

    function _assertAuthority(bytes32 account, address signer, Authority expected) internal view {
        assertEq(uint8(manager.authorityOf(account, signer)), uint8(expected));
    }

    function test_SetDelegateForRequiresAccountExecutor() public {
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(tradeExecutor);
        manager.setDelegateFor(alice.mainOf(), delegate, true, 0);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(alice);
        manager.setDelegateFor(alice.mainOf(), delegate, true, 0);
    }

    function test_MasterGrantCoversMainAndEverySubIncludingLaterOnes() public {
        bytes32 before = alice.toAccount(_openSub(alice));
        vm.expectEmit(true, true, false, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, type(uint64).max);
        _grant(alice.mainOf(), delegate, true);
        bytes32 later = alice.toAccount(_openSub(alice, MarginMode.ISOLATED));

        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
        _assertAuthority(before, delegate, Authority.MAIN);
        _assertAuthority(later, delegate, Authority.MAIN);
        // never another master's accounts
        _assertAuthority(bob.mainOf(), delegate, Authority.NONE);
        _assertAuthority(bob.toAccount(1), delegate, Authority.NONE);
    }

    function test_SubGrantCoversOnlyThatSub() public {
        bytes32 sub1 = alice.toAccount(_openSub(alice));
        bytes32 sub2 = alice.toAccount(_openSub(alice));
        _grant(sub1, delegate, true);

        _assertAuthority(sub1, delegate, Authority.SUB);
        _assertAuthority(sub2, delegate, Authority.NONE);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
    }

    function test_AuthorityOfIsTheHighestHeld() public {
        bytes32 sub = alice.toAccount(_openSub(alice));
        _assertAuthority(sub, alice, Authority.MASTER);
        _assertAuthority(alice.mainOf(), alice, Authority.MASTER);
        _assertAuthority(sub, delegate, Authority.NONE);

        _grant(sub, delegate, true);
        _assertAuthority(sub, delegate, Authority.SUB);
        _grant(alice.mainOf(), delegate, true);
        _assertAuthority(sub, delegate, Authority.MAIN);
    }

    function test_MainGrantLazilyOpensMainButRemovalDoesNot() public {
        // a removal on an unopened main opens nothing
        _grant(alice.mainOf(), delegate, false);
        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.NONE));
        assertEq(uint8(manager.subStatusOf(_firstSub(alice))), uint8(SubStatus.NONE));

        // a grant opens the main together with its first cross subaccount
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(alice.mainOf());
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(_firstSub(alice));
        vm.expectEmit(true, true, false, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, type(uint64).max);
        _grant(alice.mainOf(), delegate, true);

        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.OPEN));
        assertEq(uint8(manager.subStatusOf(_firstSub(alice))), uint8(SubStatus.OPEN));
        assertEq(manager.nextSubId(alice), 2);
        assertEq(manager.balanceOf(alice.mainOf()), 0);
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
    }

    function test_SubGrantRequiresAnOpenSub() public {
        bytes32 unopened = alice.toAccount(1);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, uint96(1)));
        _grant(unopened, delegate, true);

        bytes32 sub = alice.toAccount(_openSub(alice));
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, uint96(2)));
        _grant(sub, delegate, true);
    }

    function test_SetDelegateForRejectsZeroSelfAndSpecialAccounts() public {
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        _grant(alice.mainOf(), address(0), true);
        vm.expectRevert(IAccountManager.SelfDelegation.selector);
        _grant(alice.mainOf(), alice, true);
        vm.expectRevert(IAccountManager.CannotDelegateSpecialAccount.selector);
        _grant(lp.mainOf(), delegate, true);

        // removing is always allowed, so a grant can be cleared even where none may be set
        _grant(lp.mainOf(), delegate, false);
    }

    function test_RemovingClearsOnlyThatScopesGrant() public {
        bytes32 sub = alice.toAccount(_openSub(alice));
        _grant(alice.mainOf(), delegate, true);
        _grant(sub, delegate, true);

        vm.expectEmit(true, true, false, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, 0);
        _grant(alice.mainOf(), delegate, false);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
        _assertAuthority(sub, delegate, Authority.SUB);

        // a grant on a closed sub can still be removed
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);
        _grant(sub, delegate, false);
        _assertAuthority(sub, delegate, Authority.NONE);
    }

    // ── expiry ──

    function test_GrantWithExpiryIsActiveUpToAndIncludingIt() public {
        bytes32 sub = alice.toAccount(_openSub(alice));
        uint64 until = uint64(vm.getBlockTimestamp() + 100);
        vm.expectEmit(true, true, false, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, until);
        _grantUntil(alice.mainOf(), delegate, until);
        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), until);

        vm.warp(until);
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
        _assertAuthority(sub, delegate, Authority.MAIN);

        vm.warp(uint256(until) + 1);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
        _assertAuthority(sub, delegate, Authority.NONE);
        // the lapsed grant stays readable
        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), until);
    }

    function test_GrantWithoutExpiryNeverLapses() public {
        _grant(alice.mainOf(), delegate, true);
        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), type(uint64).max);
        vm.warp(vm.getBlockTimestamp() + 100 * 365 days);
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
    }

    function test_ExpiredMainGrantFallsThroughToAnActiveSubGrant() public {
        bytes32 sub = alice.toAccount(_openSub(alice));
        _grantUntil(alice.mainOf(), delegate, uint64(vm.getBlockTimestamp() + 10));
        _grant(sub, delegate, true);
        _assertAuthority(sub, delegate, Authority.MAIN);

        vm.warp(vm.getBlockTimestamp() + 11);
        _assertAuthority(sub, delegate, Authority.SUB);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
    }

    function test_RegrantOverwritesTheExpiry() public {
        uint64 start = uint64(vm.getBlockTimestamp());
        _grantUntil(alice.mainOf(), delegate, start + 10);

        // extend
        _grantUntil(alice.mainOf(), delegate, start + 1000);
        vm.warp(start + 11);
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);

        // shorten
        _grantUntil(alice.mainOf(), delegate, start + 20);
        vm.warp(start + 21);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);

        // a lapsed grant can be renewed, here without an expiry
        _grant(alice.mainOf(), delegate, true);
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), type(uint64).max);
    }

    function test_RemovingAnExpiringGrantClearsIt() public {
        _grantUntil(alice.mainOf(), delegate, uint64(vm.getBlockTimestamp() + 100));
        vm.expectEmit(true, true, true, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, 0);
        _grant(alice.mainOf(), delegate, false);
        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), 0);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
    }

    function test_SetDelegateForRemovalIgnoresExpiry() public {
        _grant(alice.mainOf(), delegate, true);

        vm.expectEmit(true, true, false, true, address(manager));
        emit DelegateSet(alice.mainOf(), delegate, 0);
        vm.prank(accountExecutor);
        manager.setDelegateFor(alice.mainOf(), delegate, false, uint64(vm.getBlockTimestamp() + 100));

        assertEq(manager.delegationExpiry(alice.mainOf(), delegate), 0);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
    }

    function test_SetDelegateForRejectsAPastExpiry() public {
        vm.warp(1_700_000_000);
        uint64 past = uint64(vm.getBlockTimestamp() - 1);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidDelegationExpiry.selector, past));
        _grantUntil(alice.mainOf(), delegate, past);

        _grantUntil(alice.mainOf(), delegate, uint64(vm.getBlockTimestamp()));
        _assertAuthority(alice.mainOf(), delegate, Authority.MAIN);
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertAuthority(alice.mainOf(), delegate, Authority.NONE);
    }
}
