// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {LPEquityTestBase} from "../../base/LPEquityTestBase.sol";

/// @notice LPEquity equity view and withdrawal gate: the LP is paid only on a fresh complete
///         round, up to the equity.
contract LPEquityWithdrawTest is LPEquityTestBase {
    function test_equity_whenBookEmpty_shouldBeTheLPBalance() public view {
        assertEq(lpEquity.equity(), 1_000_000e18);
    }

    function test_equity_whenMarksMove_shouldFollowTheBook() public {
        // alice long 10 at 2,000, filled without a commission: the LP balance is untouched
        _openFundedAs(SUB, 10e18, 3000e6);
        int256 balanceWad = ScaleLib.toSignedWad(am.balanceOf(am.lpAccount()));
        assertEq(lpEquity.equity(), balanceWad);

        // 2,100: the LP is 1,000 under water on the position
        _push(_bundle2(2100e18, 0, 365e18, 0));
        assertEq(lpEquity.equity(), balanceWad - 1000e18);
        // 1,900: 1,000 ahead
        _push(_bundle2(1900e18, 0, 365e18, 0));
        assertEq(lpEquity.equity(), balanceWad + 1000e18);
        assertEq(lpEquity.equity(), balanceWad + CashLib.floorDiv(marketRegistry.bookValue(), 1e36));
    }

    function test_withdraw_whenCallerNotLP_shouldRevert() public {
        _push(_bundle2(MARK, 0, 365e18, 0));
        vm.prank(rando);
        vm.expectRevert(ILPEquity.NotLP.selector);
        lpEquity.withdraw(1e6);
    }

    function test_withdraw_whenNoCompleteRound_shouldRevert() public {
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, uint64(0)));
        lpEquity.withdraw(1e6);
        assertEq(lpEquity.withdrawable(), 0);

        _push(_bundleFor(MKT, MARK, 0)); // open, not complete
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, uint64(0)));
        lpEquity.withdraw(1e6);
    }

    function test_withdraw_whenCompleteRoundTooOld_shouldRevert() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundle2(MARK, 0, 365e18, 0));

        vm.warp(ts + MAX_AGE);
        assertEq(lpEquity.withdrawable(), 1_000_000e6); // at the edge it still counts
        vm.warp(ts + MAX_AGE + 1);
        assertEq(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, ts));
        lpEquity.withdraw(1e6);
    }

    function test_withdraw_whenAbandonedAfterCompletion_shouldStillUseTheLastCompleteRound() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundle2(MARK, 0, 365e18, 0));
        vm.warp(ts + 5);
        _push(_bundleFor(MKT, MARK, 0)); // round 2 open: nothing certified until it completes
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, uint64(0)));
        lpEquity.withdraw(1e6);
    }

    function test_withdraw_whenZeroAmount_shouldRevert() public {
        _push(_bundle2(MARK, 0, 365e18, 0));
        vm.prank(lp);
        vm.expectRevert(ILPEquity.ZeroAmount.selector);
        lpEquity.withdraw(0);
    }

    function test_withdraw_whenFreshRound_shouldPayTheLPUpToTheEquity() public {
        _push(_bundle2(MARK, 0, 365e18, 0));
        uint256 tokensBefore = token.balanceOf(lp);

        vm.prank(lp);
        vm.expectEmit(false, false, false, true);
        emit ILPEquity.LPWithdrawn(400_000e6, 1_000_000e18);
        lpEquity.withdraw(400_000e6);

        assertEq(token.balanceOf(lp), tokensBefore + 400_000e6);
        assertEq(am.balanceOf(am.lpAccount()), 600_000e6);
        assertEq(lpEquity.equity(), 600_000e18);
        assertEq(lpEquity.withdrawable(), 600_000e6);

        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.ExceedsWithdrawable.selector, 600_000e6 + 1, 600_000e6));
        lpEquity.withdraw(600_000e6 + 1);
    }

    function test_withdraw_whenHalted_shouldRevertUntilUnhalted() public {
        _push(_bundle2(MARK, 0, 365e18, 0));
        lpEquity.halt();

        // a fresh complete round pays nothing while the door is halted
        assertEq(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert(IKeeperBase.Halted.selector);
        lpEquity.withdraw(1e6);

        // lifting the halt restores the full equity
        lpEquity.unhalt();
        assertEq(lpEquity.withdrawable(), 1_000_000e6);
        vm.prank(lp);
        lpEquity.withdraw(1e6);
        assertEq(am.balanceOf(am.lpAccount()), 1_000_000e6 - 1e6);
    }

    function test_withdraw_whenEquityBelowBalance_shouldCapAtTheFlooredEquity() public {
        // alice long 10 at 2,000, marked at 2,100.5: the LP owes 1,005 it has not paid yet
        _openFundedAs(SUB, 10e18, 3000e6);
        _push(_bundle2(2100.5e18, 0, 365e18, 0));
        int256 balance = am.balanceOf(am.lpAccount());
        uint256 cap = uint256(balance) - 1005e6;
        assertEq(lpEquity.withdrawable(), cap);

        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.ExceedsWithdrawable.selector, cap + 1, cap));
        lpEquity.withdraw(cap + 1);
        vm.prank(lp);
        lpEquity.withdraw(cap);
        assertEq(lpEquity.withdrawable(), 0);
        assertEq(lpEquity.equity(), 0);
    }

    function test_withdraw_whenEquityAboveBalance_shouldCapAtTheEquityAndTakeTheAccountNegative() public {
        // the LP is ahead on an open position: the book owes it what the ledger has not settled
        _openFundedAs(SUB, 10e18, 3000e6);
        _push(_bundle2(1900e18, 0, 365e18, 0));
        int256 balance = am.balanceOf(am.lpAccount());
        int256 equity_ = lpEquity.equity();
        assertGt(equity_, ScaleLib.toSignedWad(balance));
        uint256 cap = ScaleLib.toUnitsFloor(uint256(equity_));
        assertGt(cap, uint256(balance));
        assertEq(lpEquity.withdrawable(), cap);

        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.ExceedsWithdrawable.selector, cap + 1, cap));
        lpEquity.withdraw(cap + 1);
        vm.prank(lp);
        lpEquity.withdraw(cap);

        assertEq(am.balanceOf(am.lpAccount()), balance - int256(cap));
        assertLt(am.balanceOf(am.lpAccount()), 0);
        assertEq(lpEquity.withdrawable(), 0);
    }

    function test_withdraw_whenEquityNegative_shouldAllowNothing() public {
        // a small LP against a large trader gain
        _openFundedAs(SUB, 10e18, 3000e6);
        int256 balance = am.balanceOf(am.lpAccount());
        _push(_bundle2(MARK + uint192(uint256(balance) * 1e12 / 10) + 1e18, 0, 365e18, 0));
        assertLt(lpEquity.equity(), 0);
        assertEq(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.ExceedsWithdrawable.selector, 1, 0));
        lpEquity.withdraw(1);
    }

    function test_withdraw_whenTradeLandsBetweenBatches_shouldStayConsistent() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _openFundedAs(SUB, 10e18, 3000e6);
        int256 balanceWad = ScaleLib.toSignedWad(am.balanceOf(am.lpAccount()));

        // batch 1 marks MKT at 2,100; alice closes 4 at 2,150 between the batches
        _push(_bundleFor(MKT, 2100e18, 0));
        vm.warp(ts + 10);
        TradeIntent memory o = _intentAs(SUB, -4e18, 0);
        _exec(_signAs(TRADER_PK, o), _bundle(2150e18, 2150e18), 4e18);
        // batch 2 covers MKT2 and completes the round at its oldest bundle, ts
        _push(_bundleFor(MKT2, 365e18, 0));
        assertEq(lpEquity.completeAt(), ts);

        // the closed 4 realized 150 each under the entry; the remaining 6 are marked at
        // 2,150, 900 against the LP, with nothing pending since the trade re-anchored them
        // at the current indices
        int256 balanceAfter = am.balanceOf(am.lpAccount());
        assertEq(balanceAfter, int256(ScaleLib.toUnitsFloor(uint256(balanceWad))) - 600e6);
        assertEq(lpEquity.equity(), ScaleLib.toSignedWad(balanceAfter) - 900e18);
        assertEq(lpEquity.withdrawable(), uint256(balanceAfter - 900e6));
    }
}
