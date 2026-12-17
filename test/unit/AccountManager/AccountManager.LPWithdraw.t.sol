// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerLPWithdrawTest is AccountManagerTestBase {
    using AccountLib for address;

    address internal lpEquity = makeAddr("lpEquity");

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        manager.setLPEquity(lpEquity);
    }

    function test_SetLPEquityUpdatesAndEmitsAndRejectsZeroAndNonOwner() public {
        address next = makeAddr("nextLPEquity");
        vm.expectEmit(true, false, false, true, address(manager));
        emit LPEquitySet(next);
        vm.prank(owner);
        manager.setLPEquity(next);
        assertEq(manager.lpEquity(), next);

        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        vm.prank(owner);
        manager.setLPEquity(address(0));

        vm.expectRevert(_ownableError(alice));
        vm.prank(alice);
        manager.setLPEquity(alice);
    }

    function test_WithdrawFromLPPaysTheLPAndKeepsLedgerAndEscrowInStep() public {
        _depositLP(100);
        uint256 lpTokensBefore = token.balanceOf(lp);

        vm.expectEmit(true, false, false, true, address(manager));
        emit LPWithdrawal(lp.mainOf(), lp, 40);
        vm.prank(lpEquity);
        manager.withdrawFromLP(40);

        assertEq(manager.balanceOf(lp.mainOf()), 60);
        assertEq(token.balanceOf(lp), lpTokensBefore + 40);
        _assertLedgerAndEscrow(60);
    }

    function test_WithdrawFromLPRejectsOtherCallersZeroAndMoreThanTheEscrow() public {
        _depositLP(100);

        vm.expectRevert(IAccountManager.NotLPEquity.selector);
        vm.prank(lp);
        manager.withdrawFromLP(1);

        vm.expectRevert(IAccountManager.ZeroAmount.selector);
        vm.prank(lpEquity);
        manager.withdrawFromLP(0);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InsufficientLiquidity.selector, 101, 100));
        vm.prank(lpEquity);
        manager.withdrawFromLP(101);
        _assertLedgerAndEscrow(100);
    }

    function test_WithdrawFromLPTakesTheLPAccountNegativeWithinTheEscrow() public {
        _deposit(alice, 100);
        _depositLP(50);
        uint256 lpTokensBefore = token.balanceOf(lp);

        vm.prank(lpEquity);
        manager.withdrawFromLP(80);

        assertEq(manager.balanceOf(lp.mainOf()), -30);
        assertEq(manager.balanceOf(alice.mainOf()), 100);
        assertEq(token.balanceOf(lp), lpTokensBefore + 80);
        _assertLedgerAndEscrow(70);
    }

    function test_WithdrawFromLPRejectsWhenTheEscrowIsShortOfTheBalance() public {
        // a loss beyond alice's cash leaves her in debt: the LP holds 150 against 100 escrowed
        _deposit(alice, 100);
        vm.prank(tradeExecutor);
        manager.applyLoss(alice.mainOf(), 150);
        assertEq(manager.balanceOf(lp.mainOf()), 150);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InsufficientLiquidity.selector, 150, 100));
        vm.prank(lpEquity);
        manager.withdrawFromLP(150);
        _assertLedgerAndEscrow(100);
    }

    function test_WithdrawFromLPLeavesTheEscrowOfPendingRequests() public {
        // alice requests 60 of her 100: the 60 stay escrowed for her, in no balance
        _deposit(alice, 100);
        _depositLP(50);
        bytes32 id = keccak256("alice");
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(alice.mainOf(), 60, id);

        // 150 escrowed, 60 of it held for the request: the LP can take at most 90
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InsufficientLiquidity.selector, 91, 90));
        vm.prank(lpEquity);
        manager.withdrawFromLP(91);

        vm.prank(lpEquity);
        manager.withdrawFromLP(90);
        assertEq(manager.balanceOf(lp.mainOf()), -40);

        // the request still pays in full and empties the escrow
        vm.prank(accountExecutor);
        manager.payWithdrawal(id);
        assertEq(manager.pendingWithdrawals(), 0);
        assertEq(manager.totalDeposits(), 0);
        assertEq(token.balanceOf(address(manager)), 0);
    }
}
