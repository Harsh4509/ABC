// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerWithdrawTest is AccountManagerTestBase {
    using AccountLib for address;

    uint256 internal requests;

    /// @dev The id the next _request uses; the door passes the intent digest, any unused id works here
    function _nextId() internal view returns (bytes32) {
        return keccak256(abi.encode("withdrawal", requests + 1));
    }

    function _request(address master, uint256 amount) internal returns (bytes32 id) {
        id = _nextId();
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(master.mainOf(), amount, id);
        ++requests;
    }

    function _pay(bytes32 id) internal {
        vm.prank(accountExecutor);
        manager.payWithdrawal(id);
    }

    function _status(bytes32 id) internal view returns (uint8) {
        return uint8(manager.withdrawalOf(id).status);
    }

    function _statusError(bytes32 id, WithdrawalStatus status) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccountManager.InvalidWithdrawalStatus.selector, id, status);
    }

    /// @dev totalDeposits = Σ balances + pendingWithdrawals, over the accounts these tests touch
    function _assertBooks() internal view {
        int256 sum = manager.balanceOf(alice.mainOf()) + manager.balanceOf(bob.mainOf())
            + manager.balanceOf(lp.mainOf()) + manager.balanceOf(treasury.mainOf());
        assertEq(sum + int256(manager.pendingWithdrawals()), int256(manager.totalDeposits()), "books");
        assertEq(token.balanceOf(address(manager)), manager.totalDeposits(), "escrow/token mismatch");
    }

    function testFuzz_RequestEscrowsAndPayIsTheOnlyOutboundLeg(uint128 depositRaw, uint128 withdrawRaw) public {
        uint256 depositAmount = bound(uint256(depositRaw), 1, _tokens(1_000_000));
        uint256 withdrawAmount = bound(uint256(withdrawRaw), 1, depositAmount);
        _deposit(alice, depositAmount);

        vm.expectEmit(true, true, false, true, address(manager));
        emit WithdrawalRequested(_nextId(), alice.mainOf(), withdrawAmount);
        bytes32 id = _request(alice, withdrawAmount);

        assertEq(manager.balanceOf(alice.mainOf()), int256(depositAmount - withdrawAmount));
        assertEq(manager.pendingWithdrawals(), withdrawAmount);
        assertEq(manager.totalDeposits(), depositAmount, "nothing leaves on request");
        IAccountManager.WithdrawalRequest memory r = manager.withdrawalOf(id);
        assertEq(r.master, alice);
        assertEq(r.amount, withdrawAmount);
        assertEq(uint8(r.status), uint8(WithdrawalStatus.PENDING));
        _assertBooks();

        vm.expectEmit(true, true, false, true, address(manager));
        emit WithdrawalPaid(id, alice, withdrawAmount);
        _pay(id);

        assertEq(_status(id), uint8(WithdrawalStatus.PAID));
        assertEq(manager.pendingWithdrawals(), 0);
        // paid to the master, never to a third address
        assertEq(token.balanceOf(alice), _tokens(1_000_000) - depositAmount + withdrawAmount);
        _assertLedgerAndEscrow(depositAmount - withdrawAmount);
        _assertBooks();
    }

    /// @dev Review happens before the payout reaches the ledger, so a pending request is payable
    ///      at once and an unpaid one waits however long it takes.
    function test_APendingRequestHasNoTimingOfItsOwn() public {
        _deposit(alice, 100);
        bytes32 now_ = _request(alice, 40);
        bytes32 later = _request(alice, 60);
        _pay(now_);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(_status(later), uint8(WithdrawalStatus.PENDING), "never released by time");
        assertEq(manager.pendingWithdrawals(), 60);
        _assertBooks();
        _pay(later);
        assertEq(token.balanceOf(alice), _tokens(1_000_000));
    }

    function test_ARequestPaysOnce() public {
        _deposit(alice, 100);
        bytes32 id = _request(alice, 100);
        _pay(id);

        vm.expectRevert(_statusError(id, WithdrawalStatus.PAID));
        _pay(id);
        bytes32 unknown = _nextId();
        vm.expectRevert(_statusError(unknown, WithdrawalStatus.NONE));
        _pay(unknown);
    }

    function test_ARequestIdIsNeverReused() public {
        _deposit(alice, 100);
        bytes32 pending = _request(alice, 40);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.WithdrawalExists.selector, pending));
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(alice.mainOf(), 10, pending);

        _pay(pending);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.WithdrawalExists.selector, pending));
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(alice.mainOf(), 40, pending);
        assertEq(manager.balanceOf(alice.mainOf()), 60, "a refused request debits nothing");
        assertEq(uint8(manager.withdrawalOf(pending).status), uint8(WithdrawalStatus.PAID));
    }

    function test_RequestRequiresAccountExecutorMainAndExistingAccount() public {
        _deposit(alice, 5);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(tradeExecutor);
        manager.requestWithdrawalFor(alice.mainOf(), 1, _nextId());

        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.NotMainAccount.selector, sub));
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(sub, 1, _nextId());

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, bob, uint96(0)));
        _request(bob, 1);
    }

    /// @dev Every caller but the account executor, including the owner and the other doors.
    function test_OnlyTheAccountExecutorPays() public {
        _deposit(alice, 5);
        bytes32 id = _request(alice, 5);
        address[5] memory others = [owner, tradeExecutor, liquidationExecutor, lp, alice];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
            vm.prank(others[i]);
            manager.payWithdrawal(id);
        }
    }

    function test_RequestRejectsTheLP() public {
        _depositLP(10);

        vm.expectRevert(IAccountManager.CannotWithdrawFromLP.selector);
        _request(lp, 1);
        _assertLedgerAndEscrow(10);
    }

    function test_RequestRejectsZeroAndOverdraw() public {
        _deposit(alice, 1);
        vm.expectRevert(IAccountManager.ZeroAmount.selector);
        _request(alice, 0);

        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, alice.mainOf(), uint256(2), uint256(1))
        );
        _request(alice, 2);
        assertEq(manager.balanceOf(alice.mainOf()), 1);
        assertEq(uint8(manager.withdrawalOf(_nextId()).status), uint8(WithdrawalStatus.NONE));
        _assertLedgerAndEscrow(1);
    }

    function test_PayRevertsWhenTheEscrowIsShortOfTheRequest() public {
        _deposit(alice, 100);
        _deposit(bob, 100);
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 50); // LP −50

        bytes32 aliceId = _request(alice, 150);
        bytes32 bobId = _request(bob, 100);
        _pay(aliceId);
        _assertLedgerAndEscrow(50);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InsufficientLiquidity.selector, 100, 50));
        _pay(bobId);
        assertEq(_status(bobId), uint8(WithdrawalStatus.PENDING), "retryable");

        _depositLP(50);
        _pay(bobId);
        assertEq(manager.balanceOf(lp.mainOf()), 0);
        _assertLedgerAndEscrow(0);
        _assertBooks();
    }
}
