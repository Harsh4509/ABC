// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerDebtTest is AccountManagerTestBase {
    using AccountLib for address;

    // ── applyLoss ──

    function test_ApplyLossOnANegativeBalanceTakesItFurtherNegative() public {
        bytes32 sub1 = _subInDebt(alice, 10, 40); // -30
        bytes32 sub2 = _subInDebt(alice, 0, 5); // -5

        vm.prank(liquidationExecutor);
        manager.applyLoss(sub1, 7);
        assertEq(manager.balanceOf(sub1), -37);
        assertEq(manager.balanceOf(sub2), -5);
        assertEq(manager.balanceOf(lp.mainOf()), 52); // 10 cash + 42 owed by the subs
        _assertLedgerAndEscrow(10);
    }

    // ── applyProfit ──

    function test_ApplyProfitIntoANegativeBalanceIsPaidInFull() public {
        _depositLP(100);
        bytes32 sub = _subInDebt(alice, 10, 40); // LP 140, sub -30

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(lp.mainOf(), sub, TransferKind.PNL, 50);
        vm.prank(tradeExecutor);
        manager.applyProfit(sub, 50);

        assertEq(manager.balanceOf(sub), 20);
        assertEq(manager.balanceOf(lp.mainOf()), 90);
        _assertLedgerAndEscrow(110);
    }

    function test_ApplyProfitBelowTheDebtLeavesTheBalanceNegative() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // LP 40, sub -30

        vm.prank(liquidationExecutor);
        manager.applyProfit(sub, 10);

        assertEq(manager.balanceOf(sub), -20);
        assertEq(manager.balanceOf(lp.mainOf()), 30);
        _assertLedgerAndEscrow(10);
    }

    // ── moveFor ──

    function test_MoveForIntoANegativeBalanceCreditsItInFull() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // LP 40, sub -30
        _deposit(alice, 100);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(alice.mainOf(), sub, TransferKind.MARGIN, 50);
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), sub, 50);

        assertEq(manager.balanceOf(alice.mainOf()), 50);
        assertEq(manager.balanceOf(sub), 20);
        assertEq(manager.balanceOf(lp.mainOf()), 40); // already credited with the loss
        _assertLedgerAndEscrow(110);
    }

    function test_MoveForOutOfANegativeBalanceReverts() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // -30

        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, sub, uint256(1), int256(-30))
        );
        vm.prank(tradeExecutor);
        manager.moveFor(sub, alice.mainOf(), 1);
        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, sub, uint256(0), int256(-30))
        );
        vm.prank(tradeExecutor);
        manager.moveFor(sub, alice.mainOf(), 0);
    }

    // ── seizeToLP ──

    function test_SeizeToLPFromANegativeBalanceReverts() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // -30

        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, sub, uint256(1), int256(-30))
        );
        vm.prank(liquidationExecutor);
        manager.seizeToLP(sub, 1);
    }

    // ── closeSubaccount ──

    function test_CloseSubaccountRevertsWhileNegative() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // -30, no positions

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountInDebt.selector, sub, uint256(30)));
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);

        _deposit(alice, 30);
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), sub, 30);
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);
        assertEq(uint8(manager.subStatusOf(sub)), uint8(SubStatus.CLOSED));
    }

    // ── writeOffDebtIfFlat ──

    function test_WriteOffDebtIfFlatMovesTheNegativeBalanceOntoTheLP() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // LP 40, sub -30

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(lp.mainOf(), sub, TransferKind.BAD_DEBT, 30);
        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub);

        assertEq(manager.balanceOf(sub), 0);
        assertEq(manager.balanceOf(lp.mainOf()), 10);
        _assertLedgerAndEscrow(10);
    }

    function test_WriteOffDebtIfFlatCanTakeTheLPNegative() public {
        bytes32 sub = _subInDebt(alice, 0, 30); // LP 30, sub -30
        _openMain(bob);
        vm.prank(tradeExecutor);
        manager.applyProfit(bob.mainOf(), 50); // LP -20

        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub);

        assertEq(manager.balanceOf(sub), 0);
        assertEq(manager.balanceOf(lp.mainOf()), -50);
        assertEq(manager.balanceOf(bob.mainOf()), 50);
        _assertLedgerAndEscrow(0);
    }

    function test_WriteOffDebtIfFlatIsANoOpWhilePositionsRemain() public {
        bytes32 sub = _subInDebt(alice, 10, 40); // -30
        positions.setCount(sub, 1);

        vm.recordLogs();
        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub);

        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(manager.balanceOf(sub), -30);
    }

    function test_WriteOffDebtIfFlatIsANoOpWithoutDebt() public {
        bytes32 sub = alice.toAccount(_openSub(alice));

        vm.recordLogs();
        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_WriteOffDebtIfFlatRequiresLiquidationExecutor() public {
        bytes32 sub = _subInDebt(alice, 10, 40);

        vm.expectRevert(IAccountManager.NotLiquidationExecutor.selector);
        vm.prank(tradeExecutor);
        manager.writeOffDebtIfFlat(sub);
        vm.expectRevert(IAccountManager.NotLiquidationExecutor.selector);
        vm.prank(alice);
        manager.writeOffDebtIfFlat(sub);
    }

    function test_AccountOfReturnsANegativeBalance() public {
        bytes32 sub = _subInDebt(alice, 10, 25);

        (SubStatus status, int256 balance) = manager.accountOf(sub);
        assertEq(uint8(status), uint8(SubStatus.OPEN));
        assertEq(balance, -15);
        assertEq(balance, manager.balanceOf(sub));
    }

    // ── helpers ──

    /// @dev Opens a sub for `master`, funds it with `cash` and books a `loss`; the excess takes it negative.
    function _subInDebt(address master, uint256 cash, uint256 loss) internal returns (bytes32 sub) {
        uint96 subId = _openSub(master);
        sub = master.toAccount(subId);
        _deposit(master, cash);
        _allocate(master, subId, cash);
        vm.prank(liquidationExecutor);
        manager.applyLoss(sub, loss);
    }
}
