// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Test.sol";

import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";

import {LPEquityTestBase} from "../../base/LPEquityTestBase.sol";

/// @notice LPEquity round and freshness edges: the window and max age are inclusive bounds,
///         a complete round is replaced by the next bundle whether or not it fits the window,
///         the very first round abandons nothing, and a zero withdrawal is refused before
///         anything else is read.
contract LPEquityEdgesTest is LPEquityTestBase {
    function _pushAt(uint16 id, uint64 ts) internal {
        _push(_signQuotesAt(_quotesFor(id), ts));
    }

    function _pushBoth() internal {
        _push(_bundle2(MARK, 0, MARK, 0));
    }

    function _quotesFor(uint16 id) internal pure returns (MarketQuote[] memory q) {
        q = new MarketQuote[](1);
        q[0] = MarketQuote({marketId: id, mark: MARK, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    /* ------------------------------ rounds ------------------------------ */

    function test_pushMarks_whenFirstRound_shouldAbandonNothing() public {
        vm.recordLogs();
        _pushAt(MKT, uint64(vm.getBlockTimestamp()));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(_emitted(logs, ILPEquity.RoundAbandoned.selector), "the first round abandoned round 0");
        assertTrue(_emitted(logs, ILPEquity.RoundStarted.selector));
        assertEq(lpEquity.currentRound().id, 1);
    }

    function test_pushMarks_whenCompleteRoundAndNextBundleOutsideWindow_shouldStartANewRound() public {
        _pushBoth();
        assertTrue(lpEquity.currentRound().complete);
        vm.warp(vm.getBlockTimestamp() + WINDOW + 1);
        vm.recordLogs();
        _pushAt(MKT, uint64(vm.getBlockTimestamp()));
        assertFalse(
            _emitted(vm.getRecordedLogs(), ILPEquity.RoundAbandoned.selector), "a complete round is not abandoned"
        );
        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.id, 2);
        assertEq(r.covered, 1);
        assertFalse(r.complete);
        assertEq(r.oldest, uint64(vm.getBlockTimestamp()));
        assertEq(r.newest, uint64(vm.getBlockTimestamp()));
    }

    /// @dev A bundle exactly WINDOW after the round's oldest stays in the round; one more second
    ///      abandons it.
    function test_pushMarks_windowIsInclusive() public {
        uint64 t0 = uint64(vm.getBlockTimestamp());
        _pushAt(MKT, t0);
        vm.warp(t0 + WINDOW);
        _pushAt(MKT, t0 + WINDOW);
        assertEq(lpEquity.currentRound().id, 1, "a bundle at the window edge stays in the round");
        assertEq(lpEquity.currentRound().newest, t0 + WINDOW);

        vm.warp(t0 + WINDOW + 1);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundAbandoned(1, 1);
        _pushAt(MKT, t0 + WINDOW + 1);
        assertEq(lpEquity.currentRound().id, 2);
    }

    /// @dev The window also bounds a bundle older than the round's oldest.
    function test_pushMarks_windowIsInclusiveBackwardsToo() public {
        uint64 t0 = uint64(vm.getBlockTimestamp());
        vm.warp(t0 + WINDOW + 1);
        _pushAt(MKT, t0 + WINDOW);
        _pushAt(MKT2, t0); // exactly WINDOW older: completes the round
        assertTrue(lpEquity.currentRound().complete);
        assertEq(lpEquity.currentRound().oldest, t0);
        assertEq(lpEquity.completeAt(), t0);
    }

    /* ---------------------------- withdrawals --------------------------- */

    /// @dev A round exactly MAX_AGE old still certifies; one second more does not. The view and
    ///      the withdrawal agree on both sides of the edge.
    function test_withdraw_maxAgeIsInclusive() public {
        uint64 t0 = uint64(vm.getBlockTimestamp());
        _pushBoth();
        vm.warp(t0 + MAX_AGE);
        assertGt(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        lpEquity.withdraw(1e6);

        vm.warp(t0 + MAX_AGE + 1);
        assertEq(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, t0));
        lpEquity.withdraw(1e6);
    }

    /// @dev A zero withdrawal is refused as such even when no round certifies the book.
    function test_withdraw_whenZero_shouldRevertBeforeTheFreshnessCheck() public {
        vm.prank(lp);
        vm.expectRevert(ILPEquity.ZeroAmount.selector);
        lpEquity.withdraw(0);
    }

    /// @dev Without a complete round nothing is withdrawable, whatever the max age.
    function test_withdrawable_whenNoCompleteRound_shouldBeZeroEvenWithAHugeMaxAge() public {
        lpEquity.setMaxAge(type(uint64).max);
        _pushAt(MKT, uint64(vm.getBlockTimestamp())); // one of two markets
        assertEq(lpEquity.completeAt(), 0);
        assertEq(lpEquity.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.NoFreshRound.selector, uint64(0)));
        lpEquity.withdraw(1e6);
    }
}
