// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerExecutorTest is AccountManagerTestBase {
    using AccountLib for address;

    function test_MoveForPreservesTotalAndRequiresActiveAccounts() public {
        _deposit(alice, 10);
        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(alice.mainOf(), sub, TransferKind.MARGIN, 4);
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), sub, 4);
        assertEq(manager.balanceOf(alice.mainOf()), 6);
        assertEq(manager.balanceOf(sub), 4);
        _assertLedgerAndEscrow(10);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, uint96(99)));
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), alice.toAccount(99), 1);
    }

    function test_MoveForRequiresTradeExecutor() public {
        _deposit(alice, 1);
        bytes32 sub = alice.toAccount(_openSub(alice));
        vm.expectRevert(IAccountManager.NotTradeExecutor.selector);
        vm.prank(accountExecutor);
        manager.moveFor(alice.mainOf(), sub, 1);
        vm.expectRevert(IAccountManager.NotTradeExecutor.selector);
        vm.prank(alice);
        manager.moveFor(alice.mainOf(), sub, 1);
    }

    function test_MoveForRejectsCrossMasterAndOverdraw() public {
        _deposit(alice, 5);
        _deposit(bob, 5);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.CrossMasterMove.selector, alice.mainOf(), bob.mainOf()));
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), bob.mainOf(), 1);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.CrossMasterMove.selector, alice.mainOf(), lp.mainOf()));
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), lp.mainOf(), 1);

        bytes32 sub = alice.toAccount(_openSub(alice));
        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, alice.mainOf(), uint256(6), uint256(5))
        );
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), sub, 6);
        _assertLedgerAndEscrow(10);
    }

    function test_SeizeToLPMovesToLPAndRequiresLiquidationExecutor() public {
        _deposit(alice, 10);
        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);
        _allocate(alice, subId, 6);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(sub, lp.mainOf(), TransferKind.SEIZURE, 4);
        vm.prank(liquidationExecutor);
        manager.seizeToLP(sub, 4);
        assertEq(manager.balanceOf(sub), 2);
        assertEq(manager.balanceOf(lp.mainOf()), 4);
        _assertLedgerAndEscrow(10);

        vm.expectRevert(IAccountManager.NotLiquidationExecutor.selector);
        vm.prank(tradeExecutor);
        manager.seizeToLP(sub, 1);

        vm.expectRevert(
            abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, sub, uint256(3), uint256(2))
        );
        vm.prank(liquidationExecutor);
        manager.seizeToLP(sub, 3);
    }

    function test_ApplyProfitMovesLPCollateralAndPreservesNetAccounting() public {
        _depositLP(20);
        _openMain(alice);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(lp.mainOf(), alice.mainOf(), TransferKind.PNL, 7);
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 7);
        vm.prank(liquidationExecutor);
        manager.applyProfit(alice.mainOf(), 3);

        assertEq(manager.balanceOf(alice.mainOf()), 10);
        assertEq(manager.balanceOf(lp.mainOf()), 10);
        _assertLedgerAndEscrow(20);
    }

    function test_ApplyProfitRequiresTradeOrLiquidationExecutorAndActiveAccounts() public {
        _depositLP(5);
        _openMain(alice);
        vm.expectRevert(IAccountManager.NotTradeOrLiquidationExecutor.selector);
        vm.prank(accountExecutor);
        manager.applyProfit(alice.mainOf(), 1);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, bob, uint96(0)));
        vm.prank(tradeExecutor);
        manager.applyProfit(bob.mainOf(), 1);
    }

    function test_ApplyProfitTakesTheLPNegativeWhenItsBalanceIsShort() public {
        _depositLP(5);
        _openMain(alice);

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(lp.mainOf(), alice.mainOf(), TransferKind.PNL, 6);
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 6);

        assertEq(manager.balanceOf(alice.mainOf()), 6);
        assertEq(manager.balanceOf(lp.mainOf()), -1);
        _assertLedgerAndEscrow(5);
    }

    function testFuzz_ApplyLossMovesTheFullLossAndReportsTheShortfall(uint128 balanceRaw, uint128 lossRaw) public {
        uint256 balance = bound(uint256(balanceRaw), 0, _tokens(1_000_000));
        // the ledger is int128: the resulting debt must fit it
        uint256 loss = bound(uint256(lossRaw), 0, uint256(uint128(type(int128).max)));
        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);
        _deposit(alice, balance);
        _allocate(alice, subId, balance);

        if (loss != 0) {
            vm.expectEmit(true, true, true, true, address(manager));
            emit LedgerTransfer(sub, lp.mainOf(), TransferKind.PNL, loss);
        }
        vm.prank(tradeExecutor);
        manager.applyLoss(sub, loss);
        assertEq(manager.balanceOf(sub), int256(balance) - int256(loss));
        assertEq(manager.balanceOf(lp.mainOf()), int256(loss));
        _assertLedgerAndEscrow(balance);
    }

    function test_ApplyLossRequiresTradeOrLiquidationExecutorActiveSourceAndActiveLP() public {
        vm.expectRevert(IAccountManager.NotTradeOrLiquidationExecutor.selector);
        vm.prank(accountExecutor);
        manager.applyLoss(alice.mainOf(), 0);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, uint96(0)));
        vm.prank(liquidationExecutor);
        manager.applyLoss(alice.mainOf(), 0);

        vm.prank(owner);
        manager.setLP(address(0));
        _openMain(alice);
        vm.expectRevert(IAccountManager.LPNotSet.selector);
        vm.prank(tradeExecutor);
        manager.applyLoss(alice.mainOf(), 0);
    }

    function test_SettlementRevertsWhenNoLPIsSet() public {
        bytes32 sub = alice.toAccount(_openSub(alice));
        vm.prank(liquidationExecutor);
        manager.applyLoss(sub, 30); // sub −30, LP 30
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 30); // LP back to 0
        vm.prank(owner);
        manager.setLP(address(0));

        vm.expectRevert(IAccountManager.LPNotSet.selector);
        vm.prank(tradeExecutor);
        manager.applyProfit(sub, 1);
        vm.expectRevert(IAccountManager.LPNotSet.selector);
        vm.prank(liquidationExecutor);
        manager.seizeToLP(sub, 0);
        vm.expectRevert(IAccountManager.LPNotSet.selector);
        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub);
    }

    function test_LossAndCommissionRevertOnClosedAccount() public {
        uint96 subId = _openSub(alice);
        bytes32 sub = alice.toAccount(subId);
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, subId));
        vm.prank(liquidationExecutor);
        manager.applyLoss(sub, 5);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, subId));
        vm.prank(tradeExecutor);
        manager.chargeCommission(sub, 3, _sharesTo(treasury));
    }
}
