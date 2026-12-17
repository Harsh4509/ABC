// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {AccountIntent, AccountOpKind, IAccountExecutor} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {TimelockBatcher} from "../../helpers/TimelockBatcher.sol";

/// @notice AccountExecutor withdrawal payouts through the approvers' and resolvers' timelocks.
contract AccountExecutorPayoutTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    function test_Payout_TheApproversScheduleAndAnyoneRunsItAfterTheDelay() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        bytes32 op = _schedule(timelock, approverSafe, id);

        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                op,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        _run(timelock, id);

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectEmit(true, true, false, true, address(am));
        emit IAccountManager.WithdrawalPaid(id, alice, 40e6);
        _run(timelock, id);

        assertEq(token.balanceOf(alice), 1_000_000e6 - 60e6);
        assertEq(uint8(am.withdrawalOf(id).status), uint8(WithdrawalStatus.PAID));
        assertEq(am.pendingWithdrawals(), 0);
        assertEq(am.totalDeposits(), 60e6);
        // deposit and request took 1-2; a payout is not a keeper operation
        assertEq(accountExecutor.opSeq(), 2);
    }

    function test_Payout_OnlyAWithdrawalPayerPays() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);

        // the approvers' Safe included: it can only reach the door through the timelock
        address[5] memory others = [approverSafe, keeper, owner, alice, rejecter];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(IAccountExecutor.NotWithdrawalPayer.selector);
            vm.prank(others[i]);
            accountExecutor.executeWithdrawal(id);
        }

        // nor can anyone but the approvers' Safe schedule on the timelock
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, keeper, timelock.PROPOSER_ROLE()
            )
        );
        vm.prank(keeper);
        timelock.schedule(address(accountExecutor), 0, _payout(id), bytes32(0), id, WITHDRAWAL_DELAY);
    }

    /// @dev Each payout is its own operation, so one rejection leaves the others alone.
    function test_Payout_AnyRejecterCancelsOnePayoutAlone() public {
        _deposit(100e6);
        bytes32 rejected = _requestWithdrawal(30e6);
        bytes32 cleared = _requestWithdrawal(30e6);
        bytes32 op = _schedule(timelock, approverSafe, rejected);
        _schedule(timelock, approverSafe, cleared);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, keeper, timelock.CANCELLER_ROLE()
            )
        );
        _cancel(timelock, keeper, op);

        _cancel(timelock, partnerRejecter, op);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);

        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                op,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        _run(timelock, rejected);
        _run(timelock, cleared);

        assertEq(token.balanceOf(alice), 1_000_000e6 - 100e6 + 30e6);
        assertEq(uint8(am.withdrawalOf(rejected).status), uint8(WithdrawalStatus.PENDING), "still escrowed");
        assertEq(am.pendingWithdrawals(), 30e6);
    }

    /// @dev The window closes when the payout runs, not when the delay ends.
    function test_Payout_ARejecterCancelsUntilThePayoutRuns() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        bytes32 op = _schedule(timelock, approverSafe, id);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY + 1 days);
        assertTrue(timelock.isOperationReady(op));

        _cancel(timelock, rejecter, op);
        assertFalse(timelock.isOperation(op));
        assertEq(token.balanceOf(alice), 1_000_000e6 - 100e6);
    }

    function test_Payout_TheHaltStopsPayoutsThatAreReady() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        bytes32 op = _schedule(timelock, approverSafe, id);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);

        vm.prank(securityAdmin);
        accountExecutor.halt();
        vm.expectRevert(IKeeperBase.Halted.selector);
        _run(timelock, id);
        assertTrue(timelock.isOperationReady(op), "the payout waits in the timelock");

        vm.prank(securityAdmin);
        accountExecutor.unhalt();
        _run(timelock, id);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 60e6);
    }

    function test_Payout_AnIdPaysOnce() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        _schedule(timelock, approverSafe, id);
        // the same payout scheduled again under another salt is a separate operation
        vm.prank(approverSafe);
        timelock.schedule(address(accountExecutor), 0, _payout(id), bytes32(0), bytes32(0), WITHDRAWAL_DELAY);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);

        _run(timelock, id);
        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InvalidWithdrawalStatus.selector, id, WithdrawalStatus.PAID)
        );
        vm.prank(bob);
        timelock.execute(address(accountExecutor), 0, _payout(id), bytes32(0), bytes32(0));

        bytes32 unknown = keccak256("unknown");
        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InvalidWithdrawalStatus.selector, unknown, WithdrawalStatus.NONE)
        );
        vm.prank(address(timelock));
        accountExecutor.executeWithdrawal(unknown);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 60e6);
    }

    /// @dev A false rejection is overturned by scheduling the same id on the resolve timelock,
    ///      where the rejecter who flagged it has no say.
    function test_Payout_TheResolveTimelockOverturnsAFalseRejection() public {
        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        _cancel(timelock, rejecter, _schedule(timelock, approverSafe, id));

        bytes32 op = _schedule(resolveTimelock, resolverSafe, id);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, rejecter, resolveTimelock.CANCELLER_ROLE()
            )
        );
        _cancel(resolveTimelock, rejecter, op);

        vm.warp(vm.getBlockTimestamp() + RESOLVE_DELAY);
        _run(resolveTimelock, id);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 60e6, "paid in full to the master");
        assertEq(am.balanceOf(lp.mainOf()), 0, "the LP gets nothing");
    }

    /// @dev Ready payouts from separate operations can run in one transaction; one that cannot pay
    ///      reverts it, so an executor simulates first.
    function test_Payout_ReadyPayoutsRunTogether() public {
        _deposit(100e6);
        bytes32[] memory ids = new bytes32[](2);
        bytes[] memory data = new bytes[](2);
        for (uint256 i; i < 2; ++i) {
            ids[i] = _requestWithdrawal(30e6);
            data[i] = _payout(ids[i]);
            _schedule(timelock, approverSafe, ids[i]);
        }
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);

        new TimelockBatcher().executeAll(timelock, address(accountExecutor), data, ids);
        assertEq(token.balanceOf(alice), 1_000_000e6 - 40e6);
    }

    function test_Payout_WithdrawalPayersAreOwnerManaged() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, approverSafe));
        vm.prank(approverSafe);
        accountExecutor.setWithdrawalPayer(alice, true);

        vm.expectEmit(true, false, false, true, address(accountExecutor));
        emit IAccountExecutor.WithdrawalPayerSet(address(timelock), false);
        vm.prank(owner);
        accountExecutor.setWithdrawalPayer(address(timelock), false);
        assertFalse(accountExecutor.withdrawalPayers(address(timelock)));
        assertTrue(accountExecutor.withdrawalPayers(address(resolveTimelock)), "removing one leaves the others");

        _deposit(100e6);
        bytes32 id = _requestWithdrawal(40e6);
        _schedule(timelock, approverSafe, id);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);
        vm.expectRevert(IAccountExecutor.NotWithdrawalPayer.selector);
        _run(timelock, id);
    }

    /// @dev Alice requests a withdrawal of `amount` from her main; returns the request id, which is
    ///      the digest of the signed intent.
    function _requestWithdrawal(uint256 amount) internal returns (bytes32 id) {
        AccountIntent memory o = _intent(AccountOpKind.WITHDRAW);
        o.amount = amount;
        id = _digest(o);
        _exec(o);
    }

    function _cancel(TimelockController tl, address canceller, bytes32 op) internal {
        vm.prank(canceller);
        tl.cancel(op);
    }
}
