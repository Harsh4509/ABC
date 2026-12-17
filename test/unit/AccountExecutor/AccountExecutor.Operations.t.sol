// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind, IAccountExecutor} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, MarginMode, SubStatus, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";

/// @notice AccountExecutor operations: open and close subaccounts, deposits and withdrawal requests.
contract AccountExecutorOperationsTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    function test_OpenSub_RecordsModeAndEmits() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.mode = MarginMode.ISOLATED;
        bytes32 isolated = alice.toAccount(AccountLib.toSubId(MarginMode.ISOLATED, 2));
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(1, isolated, alice, o.nonce, AccountOpKind.OPEN_SUB, 0);
        _exec(o);
        assertEq(uint8(am.subStatusOf(alice.toAccount(AccountLib.toSubId(MarginMode.CROSS, 1)))), uint8(SubStatus.OPEN));

        assertEq(uint8(am.subStatusOf(isolated)), uint8(SubStatus.OPEN));
        assertEq(uint8(am.modeOf(isolated)), uint8(MarginMode.ISOLATED));
        assertEq(uint8(AccountLib.getMode(isolated)), uint8(MarginMode.ISOLATED));
        assertEq(accountExecutor.opSeq(), 1);
        assertTrue(_spent(alice, o.nonce));

        bytes32 cross = _openSub(MarginMode.CROSS);
        assertEq(cross, alice.toAccount(3));
        assertEq(uint8(am.modeOf(cross)), uint8(MarginMode.CROSS));
        assertEq(accountExecutor.opSeq(), 2);
    }

    function test_Deposit_PullsWithTheMastersPermitIntoMain() public {
        AccountIntent memory o = _intent(AccountOpKind.DEPOSIT);
        o.amount = 250e6;
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(1, alice.mainOf(), alice, o.nonce, AccountOpKind.DEPOSIT, 250e6);
        _exec(_signAs(alicePk, o), _permit(250e6, vm.getBlockTimestamp() + 1 hours));

        assertEq(am.balanceOf(alice.mainOf()), 250e6);
        assertEq(token.balanceOf(address(am)), 250e6);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 250e6);
    }

    function test_Deposit_RevertsWithoutAValidPermit() public {
        AccountIntent memory o = _intent(AccountOpKind.DEPOSIT);
        o.amount = 5e6;
        vm.expectRevert(); // permit fails silently, the pull has no allowance
        _exec(_signAs(alicePk, o), NO_PERMIT);
        assertEq(am.balanceOf(alice.mainOf()), 0);
    }

    function test_Withdraw_OnlyRequestsAndEscrows() public {
        _deposit(100e6);
        AccountIntent memory o = _intent(AccountOpKind.WITHDRAW);
        o.amount = 40e6;
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(2, alice.mainOf(), alice, o.nonce, AccountOpKind.WITHDRAW, 40e6);
        _exec(o);

        assertEq(am.balanceOf(alice.mainOf()), 60e6);
        assertEq(am.pendingWithdrawals(), 40e6);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 100e6, "nothing paid yet");
        assertEq(token.balanceOf(address(am)), 100e6);
        assertEq(uint8(am.withdrawalOf(_digest(o)).status), uint8(WithdrawalStatus.PENDING), "keyed by the digest");
    }

    function test_Withdraw_LedgerRulesStillApply() public {
        _deposit(10e6);
        AccountIntent memory o = _intent(AccountOpKind.WITHDRAW);
        o.amount = 11e6;
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccountManager.InsufficientBalance.selector, alice.mainOf(), uint256(11e6), uint256(10e6)
            )
        );
        _exec(o);
        assertFalse(_spent(alice, o.nonce)); // a reverted op burns nothing
    }

    function test_CloseSub_SweepsResidualToMain() public {
        _deposit(100e6);
        bytes32 sub = _openSub(MarginMode.ISOLATED);
        vm.prank(tradeExecutor);
        am.moveFor(alice.mainOf(), sub, 30e6);

        AccountIntent memory o = _intent(AccountOpKind.CLOSE_SUB);
        o.account = sub;
        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit AccountOpExecuted(3, sub, alice, o.nonce, AccountOpKind.CLOSE_SUB, 0);
        _exec(o);

        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.CLOSED));
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(alice.mainOf()), 100e6);
    }

    function test_CloseSub_RequiresOwnershipAndNoPositions() public {
        bytes32 sub = _openSub(MarginMode.CROSS);

        AccountIntent memory foreign = _intent(AccountOpKind.CLOSE_SUB);
        foreign.signer = bob;
        foreign.account = sub; // alice's sub, signed by bob
        vm.expectRevert(abi.encodeWithSelector(IAccountExecutor.Unauthorized.selector, bob, sub));
        _exec(_signAs(bobPk, foreign), NO_PERMIT);

        positions.setCount(sub, 1);
        AccountIntent memory o = _intent(AccountOpKind.CLOSE_SUB);
        o.account = sub;
        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.AccountHasPositions.selector, alice, sub.getSubId(), uint256(1))
        );
        _exec(o);
    }
}
