// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, MarginMode, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerLifecycleTest is AccountManagerTestBase {
    using AccountLib for address;

    function test_OpenSubaccountForStartsAfterTheFirstSubStrictlyIncreasesAndEncodesMode() public {
        // opening a sub first opens main and its first CROSS sub, so all three events fire in order
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(alice.mainOf());
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(_firstSub(alice));
        uint96 isolatedId = AccountLib.toSubId(MarginMode.ISOLATED, 2);
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(alice.toAccount(isolatedId));
        assertEq(_openSub(alice, MarginMode.ISOLATED), isolatedId);
        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.OPEN));

        assertEq(_openSub(alice, MarginMode.CROSS), 3);
        assertEq(manager.nextSubId(alice), 4); // the counter, mode-less
        assertEq(uint8(manager.modeOf(_firstSub(alice))), uint8(MarginMode.CROSS));
        assertEq(uint8(manager.modeOf(alice.toAccount(isolatedId))), uint8(MarginMode.ISOLATED));
        assertEq(uint8(manager.subStatusOf(alice.toAccount(isolatedId))), uint8(SubStatus.OPEN));
        assertEq(AccountLib.getCounter(alice.toAccount(isolatedId)), 2);
        assertEq(uint8(manager.modeOf(alice.mainOf())), uint8(MarginMode.CROSS));
        assertEq(_openSub(bob), 2);
    }

    function test_OpenSubaccountForRequiresAccountExecutor() public {
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(alice);
        manager.openSubaccountFor(alice, MarginMode.CROSS);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(liquidationExecutor);
        manager.openSubaccountFor(alice, MarginMode.CROSS);
    }

    function test_DepositOpensMainWithItsFirstCrossSub() public {
        bytes32 first = _firstSub(alice);

        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(alice.mainOf());
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(first);
        _deposit(alice, 1);

        assertEq(uint8(manager.subStatusOf(first)), uint8(SubStatus.OPEN));
        assertEq(uint8(manager.modeOf(first)), uint8(MarginMode.CROSS));
        assertEq(manager.balanceOf(first), 0);
        assertEq(manager.nextSubId(alice), 2);
        // the next sub follows it
        assertEq(_openSub(alice), 2);
        assertEq(manager.nextSubId(alice), 3);
    }

    function test_FirstSubIsOpenedOnlyOnceAndNeverReopened() public {
        _deposit(alice, 5);
        vm.prank(accountExecutor);
        manager.closeSubaccount(_firstSub(alice));

        _deposit(alice, 6);
        _openSub(alice);
        assertEq(uint8(manager.subStatusOf(_firstSub(alice))), uint8(SubStatus.CLOSED));
        assertEq(manager.nextSubId(alice), 3);
    }

    function test_AccountOfReturnsStatusAndBalanceTogether() public {
        (SubStatus status, int256 balance) = manager.accountOf(alice.mainOf());
        assertEq(uint8(status), uint8(SubStatus.NONE));
        assertEq(balance, 0);

        _deposit(alice, 5);
        (status, balance) = manager.accountOf(alice.mainOf());
        assertEq(uint8(status), uint8(SubStatus.OPEN));
        assertEq(balance, manager.balanceOf(alice.mainOf()));
        assertEq(balance, 5);

        vm.prank(accountExecutor);
        manager.closeSubaccount(_firstSub(alice));
        (status, balance) = manager.accountOf(_firstSub(alice));
        assertEq(uint8(status), uint8(SubStatus.CLOSED));
        assertEq(balance, 0);
    }

    function test_TheLPGetsNoFirstSub() public {
        address newLP = makeAddr("newLP");
        vm.prank(owner);
        manager.setLP(newLP);

        assertEq(uint8(manager.subStatusOf(newLP.mainOf())), uint8(SubStatus.OPEN));
        assertEq(uint8(manager.subStatusOf(_firstSub(newLP))), uint8(SubStatus.NONE));
        assertEq(manager.nextSubId(newLP), 1);
        assertEq(uint8(manager.subStatusOf(_firstSub(lp))), uint8(SubStatus.NONE));
    }

    function test_CloseSubaccountRequiresAccountExecutorAndCannotCloseMain() public {
        bytes32 sub = alice.toAccount(_openSub(alice));

        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(tradeExecutor);
        manager.closeSubaccount(sub);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(liquidationExecutor);
        manager.closeSubaccount(sub);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(alice);
        manager.closeSubaccount(sub);

        vm.expectRevert(IAccountManager.CannotCloseMainAccount.selector);
        vm.prank(accountExecutor);
        manager.closeSubaccount(alice.mainOf());

        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);
        assertEq(uint8(manager.subStatusOf(sub)), uint8(SubStatus.CLOSED));
    }

    function test_CloseSubaccountRequiresActiveAndNoPositions() public {
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, uint96(7)));
        vm.prank(accountExecutor);
        manager.closeSubaccount(alice.toAccount(7));

        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);
        positions.setCount(sub, 2);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountHasPositions.selector, alice, subId, uint256(2)));
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);

        positions.setCount(sub, 0);
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountClosed(sub);
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, subId));
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);
    }

    function test_CloseSubaccountSweepsResidualToMain() public {
        _deposit(alice, 10);
        uint96 subId = _openSub(alice, MarginMode.ISOLATED);
        bytes32 sub = alice.toAccount(subId);
        _allocate(alice, subId, 4);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(sub, alice.mainOf(), TransferKind.MARGIN, 4);
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountClosed(sub);
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);

        assertEq(manager.balanceOf(sub), 0);
        assertEq(manager.balanceOf(alice.mainOf()), 10);
        assertEq(uint8(manager.subStatusOf(sub)), uint8(SubStatus.CLOSED));
        _assertLedgerAndEscrow(10);
    }

    function test_ClosedAccountCannotBeReactivatedOrResetToNone() public {
        uint96 closedId = _openSub(alice);
        bytes32 closed = alice.toAccount(closedId);
        bytes32 fresh = alice.toAccount(_openSub(alice));

        vm.prank(accountExecutor);
        manager.closeSubaccount(closed);
        assertEq(uint8(manager.subStatusOf(closed)), uint8(SubStatus.CLOSED));

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, closedId));
        vm.prank(tradeExecutor);
        manager.moveFor(closed, fresh, 0);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, closedId));
        vm.prank(tradeExecutor);
        manager.applyProfit(closed, 0);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, closedId));
        vm.prank(liquidationExecutor);
        manager.seizeToLP(closed, 0);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, closedId));
        vm.prank(accountExecutor);
        manager.closeSubaccount(closed);
        assertEq(uint8(manager.subStatusOf(closed)), uint8(SubStatus.CLOSED));
    }
}
