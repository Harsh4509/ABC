// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";

contract AccountManagerAdminTest is AccountManagerTestBase {
    using AccountLib for address;

    function test_AdminSettersUpdateConfigAndEmit() public {
        address newTrade = makeAddr("newTrade");
        address newAccount = makeAddr("newAccount");
        address newLiquidation = makeAddr("newLiquidation");
        address newLP = makeAddr("newLP");
        address newPositionManager = makeAddr("newPositionManager");
        address newRiskAdmin = makeAddr("newRiskAdmin");

        vm.startPrank(owner);
        vm.expectEmit(true, false, false, true, address(manager));
        emit TradeExecutorSet(newTrade);
        manager.setTradeExecutor(newTrade);
        vm.expectEmit(true, false, false, true, address(manager));
        emit AccountExecutorSet(newAccount);
        manager.setAccountExecutor(newAccount);
        vm.expectEmit(true, false, false, true, address(manager));
        emit LiquidationExecutorSet(newLiquidation);
        manager.setLiquidationExecutor(newLiquidation);
        vm.expectEmit(true, false, false, true, address(manager));
        emit LPSet(newLP);
        manager.setLP(newLP);
        vm.expectEmit(true, false, false, true, address(manager));
        emit PositionManagerSet(newPositionManager);
        manager.setPositionManager(newPositionManager);
        vm.expectEmit(true, false, false, true, address(manager));
        emit RiskAdminSet(newRiskAdmin);
        manager.setRiskAdmin(newRiskAdmin);
        vm.stopPrank();

        assertEq(manager.tradeExecutor(), newTrade);
        assertEq(manager.accountExecutor(), newAccount);
        assertEq(manager.liquidationExecutor(), newLiquidation);
        assertEq(manager.lp(), newLP);
        assertEq(manager.positionManager(), newPositionManager);
        assertEq(manager.riskAdmin(), newRiskAdmin);
        assertEq(uint8(manager.subStatusOf(newLP.mainOf())), uint8(SubStatus.OPEN));
    }

    function test_AdminSettersRejectNonAdmin() public {
        bytes memory accessError = _ownableError(alice);
        vm.startPrank(alice);
        vm.expectRevert(accessError);
        manager.setTradeExecutor(alice);
        vm.expectRevert(accessError);
        manager.setAccountExecutor(alice);
        vm.expectRevert(accessError);
        manager.setLiquidationExecutor(alice);
        vm.expectRevert(accessError);
        manager.setLP(alice);
        vm.expectRevert(accessError);
        manager.setPositionManager(alice);
        vm.expectRevert(accessError);
        manager.setRiskAdmin(alice);
        vm.stopPrank();
    }

    function test_AddressSettersRejectZeroAddress() public {
        vm.startPrank(owner);
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        manager.setTradeExecutor(address(0));
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        manager.setAccountExecutor(address(0));
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        manager.setLiquidationExecutor(address(0));
        vm.expectRevert(IAccountManager.ZeroAddress.selector);
        manager.setPositionManager(address(0));
        vm.expectRevert(IRoleBase.ZeroRoleAddress.selector);
        manager.setRiskAdmin(address(0));
        vm.stopPrank();
    }

    function test_SetLPRotatesItsEntireLedgerBalanceWithoutChangingAccounting() public {
        _depositLP(40e6);
        address newLP = makeAddr("newLP");

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(lp.mainOf(), newLP.mainOf(), TransferKind.LP_ROTATION, 40e6);
        vm.prank(owner);
        manager.setLP(newLP);

        assertEq(manager.balanceOf(lp.mainOf()), 0);
        assertEq(manager.balanceOf(newLP.mainOf()), 40e6);
        assertEq(manager.lpAccount(), newLP.mainOf());
        assertEq(uint8(manager.subStatusOf(newLP.mainOf())), uint8(SubStatus.OPEN));
        _assertLedgerAndEscrow(40e6);
    }

    function test_SetLPRotatesANegativeBalance() public {
        _openMain(alice);
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 25); // LP −25
        address newLP = makeAddr("newLP");

        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(newLP.mainOf(), lp.mainOf(), TransferKind.LP_ROTATION, 25);
        vm.prank(owner);
        manager.setLP(newLP);

        assertEq(manager.balanceOf(lp.mainOf()), 0);
        assertEq(manager.balanceOf(newLP.mainOf()), -25);
        _assertLedgerAndEscrow(0);
    }

    function test_CannotClearTheLPWhileItIsNegative() public {
        _openMain(alice);
        vm.prank(tradeExecutor);
        manager.applyProfit(alice.mainOf(), 3);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotEmpty.selector, lp, uint96(0), int256(-3)));
        vm.prank(owner);
        manager.setLP(address(0));
    }

    function test_CannotClearTheLPWhileItHasBalance() public {
        _depositLP(1);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotEmpty.selector, lp, uint96(0), 1));
        vm.prank(owner);
        manager.setLP(address(0));
    }

    function test_CannotOpenASubaccountForTheLP() public {
        vm.expectRevert(IAccountManager.CannotOpenSubaccountForLP.selector);
        _openSub(lp);
        assertEq(manager.nextSubId(lp), 1, "the LP holds only its main");
    }

    function test_CannotMakeAMasterWithASubaccountTheLP() public {
        _openMain(alice); // opens alice's first subaccount with the main
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.LPHasSubaccounts.selector, alice));
        vm.prank(owner);
        manager.setLP(alice);
    }

    function test_CannotMakeAMasterWhoseSubaccountsAreClosedTheLP() public {
        _openMain(alice);
        vm.prank(accountExecutor);
        manager.closeSubaccount(_firstSub(alice));
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.LPHasSubaccounts.selector, alice));
        vm.prank(owner);
        manager.setLP(alice);
    }

    function test_FormerLPMayOpenSubaccounts() public {
        vm.prank(owner);
        manager.setLP(makeAddr("newLP"));
        _openSub(lp);
        assertEq(uint8(manager.subStatusOf(_firstSub(lp))), uint8(SubStatus.OPEN));
    }

    function test_SetLPToSameAddressIsNoOpForLedger() public {
        _depositLP(7);
        vm.prank(owner);
        manager.setLP(lp);
        assertEq(manager.balanceOf(lp.mainOf()), 7);
        _assertLedgerAndEscrow(7);
    }

    function test_RiskAdminCanPauseAndUnpauseDeposits() public {
        vm.expectEmit(false, false, false, true, address(manager));
        emit DepositsPausedSet(true);
        vm.prank(riskAdmin);
        manager.setDepositsPaused(true);
        assertTrue(manager.depositsPaused());

        vm.prank(riskAdmin);
        manager.setDepositsPaused(false);
        assertFalse(manager.depositsPaused());
    }

    function test_SetDepositsPausedRejectsNonRiskAdmin() public {
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        vm.prank(alice);
        manager.setDepositsPaused(true);
    }
}
