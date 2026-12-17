// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind, IAccountExecutor, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {Authority, IAccountManager, MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice AccountExecutor delegation: SET_DELEGATE grants, their scope and expiry.
contract AccountExecutorDelegationTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    function test_SetDelegate_MasterGrantsThroughTheLedger() public {
        AccountIntent memory o = _intent(AccountOpKind.SET_DELEGATE);
        o.delegate = dave;
        o.allowed = true;
        vm.expectEmit(true, true, false, true, address(am));
        emit IAccountManager.DelegateSet(alice.mainOf(), dave, type(uint64).max);
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(1, alice.mainOf(), alice, o.nonce, AccountOpKind.SET_DELEGATE, 0);
        _exec(o);
        assertEq(uint8(am.authorityOf(alice.mainOf(), dave)), uint8(Authority.MAIN));

        _setDelegate(alice.mainOf(), dave, false);
        assertEq(uint8(am.authorityOf(alice.mainOf(), dave)), uint8(Authority.NONE));
    }

    function test_SetDelegate_ExpiryBoundsTheDelegatesAuthority() public {
        uint64 until = uint64(vm.getBlockTimestamp() + 1 hours);
        AccountIntent memory o = _intent(AccountOpKind.SET_DELEGATE);
        o.delegate = dave;
        o.allowed = true;
        o.delegateUntil = until;
        vm.expectEmit(true, true, false, true, address(am));
        emit IAccountManager.DelegateSet(alice.mainOf(), dave, until);
        _exec(o);
        assertEq(am.delegationExpiry(alice.mainOf(), dave), until);

        // within the grant the delegate acts for the master
        _exec(_signAs(davePk, _intentBy(dave, AccountOpKind.OPEN_SUB)), NO_PERMIT);

        // past it, the delegate's intents (signed before or after) are refused
        SignedAccountIntent memory si = _signAs(davePk, _intentBy(dave, AccountOpKind.OPEN_SUB));
        vm.warp(uint256(until) + 1);
        vm.expectRevert(_unauthorized(dave, alice.mainOf()));
        _exec(si, NO_PERMIT);
    }

    function test_SetDelegate_OnlyTheMasterMaySign() public {
        bytes32 sub = _openSub(MarginMode.CROSS);
        _setDelegate(alice.mainOf(), dave, true);

        // not a whole-master delegate
        AccountIntent memory o = _intentBy(dave, AccountOpKind.SET_DELEGATE);
        o.delegate = bob;
        o.allowed = true;
        SignedAccountIntent memory si = _signAs(davePk, o);
        vm.expectRevert(_unauthorized(dave, alice.mainOf()));
        _exec(si, NO_PERMIT);

        // nor a sub delegate on its own sub
        _setDelegate(sub, bob, true);
        o = _intentBy(bob, AccountOpKind.SET_DELEGATE);
        o.account = sub;
        o.delegate = makeAddr("eve");
        o.allowed = true;
        si = _signAs(bobPk, o);
        vm.expectRevert(_unauthorized(bob, sub));
        _exec(si, NO_PERMIT);

        // nor another master
        o = _intentBy(bob, AccountOpKind.SET_DELEGATE);
        o.delegate = bob;
        o.allowed = true;
        si = _signAs(bobPk, o);
        vm.expectRevert(_unauthorized(bob, alice.mainOf()));
        _exec(si, NO_PERMIT);
    }

    function test_Delegate_OpensAndClosesSubsForTheMaster() public {
        _setDelegate(alice.mainOf(), dave, true);

        AccountIntent memory open = _intentBy(dave, AccountOpKind.OPEN_SUB);
        open.mode = MarginMode.ISOLATED;
        bytes32 sub = alice.toAccount(AccountLib.toSubId(MarginMode.ISOLATED, 2));
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(2, sub, dave, open.nonce, AccountOpKind.OPEN_SUB, 0);
        _exec(_signAs(davePk, open), NO_PERMIT);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
        assertTrue(_spent(dave, open.nonce));
        assertFalse(_spent(alice, open.nonce)); // nonces are the signer's

        AccountIntent memory close = _intentBy(dave, AccountOpKind.CLOSE_SUB);
        close.account = sub;
        _exec(_signAs(davePk, close), NO_PERMIT);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.CLOSED));
    }

    function test_Delegate_SubScopeClosesItsSubButNeverActsOnMain() public {
        _deposit(100e6);
        bytes32 sub = _openSub(MarginMode.CROSS);
        _setDelegate(sub, dave, true);

        // main-level kinds need a whole-master grant
        AccountIntent memory open = _intentBy(dave, AccountOpKind.OPEN_SUB);
        SignedAccountIntent memory si = _signAs(davePk, open);
        vm.expectRevert(_unauthorized(dave, alice.mainOf()));
        _exec(si, NO_PERMIT);
        AccountIntent memory wd = _intentBy(dave, AccountOpKind.WITHDRAW);
        wd.amount = 1e6;
        si = _signAs(davePk, wd);
        vm.expectRevert(_unauthorized(dave, alice.mainOf()));
        _exec(si, NO_PERMIT);

        // and aiming them at the scoped sub does not get around it
        open.account = sub;
        si = _signAs(davePk, open);
        vm.expectRevert(abi.encodeWithSelector(IAccountExecutor.InvalidAccount.selector, sub));
        _exec(si, NO_PERMIT);
        AccountIntent memory dep = _intentBy(dave, AccountOpKind.DEPOSIT);
        dep.account = sub;
        dep.amount = 1e6;
        si = _signAs(davePk, dep);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.NotMainAccount.selector, sub));
        _exec(si, NO_PERMIT);
        wd.account = sub;
        si = _signAs(davePk, wd);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.NotMainAccount.selector, sub));
        _exec(si, NO_PERMIT);

        AccountIntent memory close = _intentBy(dave, AccountOpKind.CLOSE_SUB);
        close.account = sub;
        _exec(_signAs(davePk, close), NO_PERMIT);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.CLOSED));
    }

    function test_Delegate_DepositsFromItsOwnWallet() public {
        _deposit(100e6);
        uint256 aliceBalanceBefore = token.balanceOf(alice);
        _setDelegate(alice.mainOf(), dave, true);
        token.mint(dave, 500e6);

        _exec(_signAs(davePk, _depositBy(dave, 200e6)), _permitAs(davePk, 200e6, vm.getBlockTimestamp() + 1 hours));

        assertEq(am.balanceOf(alice.mainOf()), 300e6);
        assertEq(token.balanceOf(dave), 300e6);
        assertEq(token.balanceOf(alice), aliceBalanceBefore);
    }

    function test_Deposit_AnySignerFundsAnOpenMainFromItsOwnWallet() public {
        _deposit(100e6);
        token.mint(bob, 50e6);
        AccountIntent memory o = _depositBy(bob, 50e6);

        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(2, alice.mainOf(), bob, o.nonce, AccountOpKind.DEPOSIT, 50e6);
        _exec(_signAs(bobPk, o), _permitAs(bobPk, 50e6, vm.getBlockTimestamp() + 1 hours));

        assertEq(am.balanceOf(alice.mainOf()), 150e6);
        assertEq(token.balanceOf(bob), 0);
        assertTrue(_spent(bob, o.nonce));
        assertEq(uint8(am.authorityOf(alice.mainOf(), bob)), uint8(Authority.NONE));
    }

    function test_Deposit_OnlyTheMasterOpensItsMain() public {
        token.mint(bob, 10e6);
        token.mint(dave, 10e6);

        // a stranger paying for itself cannot open someone else's main
        SignedAccountIntent memory si = _signAs(bobPk, _depositBy(bob, 1e6));
        bytes memory permit = _permitAs(bobPk, 1e6, vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, 0));
        _exec(si, permit);
        assertEq(uint8(am.subStatusOf(alice.mainOf())), uint8(SubStatus.NONE));

        // the master's first grant opens the main, with no funds moved
        _setDelegate(alice.mainOf(), dave, true);
        assertEq(uint8(am.subStatusOf(alice.mainOf())), uint8(SubStatus.OPEN));
        assertEq(am.balanceOf(alice.mainOf()), 0);

        // from then on the delegate, and any signer, funds it from its own wallet
        _exec(_signAs(davePk, _depositBy(dave, 1e6)), _permitAs(davePk, 1e6, vm.getBlockTimestamp() + 1 hours));
        _exec(si, permit);
        assertEq(am.balanceOf(alice.mainOf()), 2e6);
        assertEq(token.balanceOf(alice), 1_000_000e6); // the master's wallet is untouched
    }

    function test_Deposit_TheLPAccountIsRejected() public {
        token.mint(bob, 10e6);
        vm.prank(bob);
        token.approve(address(am), 10e6);

        AccountIntent memory o = _depositBy(bob, 1e6);
        o.account = lp.mainOf();
        SignedAccountIntent memory si = _signAs(bobPk, o);
        vm.expectRevert(IAccountManager.CannotDepositToSpecialAccount.selector);
        _exec(si, NO_PERMIT);
    }

    function test_Delegate_WithdrawalsAlwaysPayTheMaster() public {
        _deposit(100e6);
        _setDelegate(alice.mainOf(), dave, true);
        AccountIntent memory o = _intentBy(dave, AccountOpKind.WITHDRAW);
        o.amount = 40e6;
        _exec(_signAs(davePk, o), NO_PERMIT);
        _approveAndPay(_digest(o));

        assertEq(am.balanceOf(alice.mainOf()), 60e6);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 60e6);
        assertEq(token.balanceOf(dave), 0);
    }

    function test_Delegate_RemovedGrantIsRejected() public {
        _setDelegate(alice.mainOf(), dave, true);
        SignedAccountIntent memory si = _signAs(davePk, _intentBy(dave, AccountOpKind.OPEN_SUB));
        _setDelegate(alice.mainOf(), dave, false);
        vm.expectRevert(_unauthorized(dave, alice.mainOf()));
        _exec(si, NO_PERMIT);
    }

    function test_Delegate_MayBeAnErc1271Wallet() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob); // bob's key controls the delegate wallet
        _setDelegate(alice.mainOf(), address(wallet), true);
        _exec(_signAs(bobPk, _intentBy(address(wallet), AccountOpKind.OPEN_SUB)), NO_PERMIT);
        assertEq(uint8(am.subStatusOf(alice.toAccount(1))), uint8(SubStatus.OPEN));
    }

    function _depositBy(address signer, uint256 amount) internal returns (AccountIntent memory o) {
        o = _intentBy(signer, AccountOpKind.DEPOSIT);
        o.amount = amount;
    }

    function _unauthorized(address signer, bytes32 account) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccountExecutor.Unauthorized.selector, signer, account);
    }
}
