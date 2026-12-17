// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPricingBase} from "src/interfaces/IPricingBase.sol";

import {LPEquityTestBase} from "../../base/LPEquityTestBase.sol";

/// @notice LPEquity.pushMarks: rounds certify that every listed market has a fresh mark.
contract LPEquityPushMarksTest is LPEquityTestBase {
    function test_pushMarks_whenCallerNotKeeper_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        lpEquity.pushMarks(_bundle2(MARK, 0, 365e18, 0));
    }

    function test_pushMarks_whenBundleNotGenuineOrFresh_shouldRevert() public {
        MarketQuote[] memory quotes = _mktQuotes2(MARK, 0, 365e18, 0);
        uint64 now_ = uint64(vm.getBlockTimestamp());

        vm.startPrank(keeper);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        lpEquity.pushMarks(_signQuotesWith(OTHER_PK, quotes, now_));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.FutureBundle.selector, now_ + 1));
        lpEquity.pushMarks(_signQuotesAt(quotes, now_ + 1));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, MAX_BUNDLE_AGE + 1));
        lpEquity.pushMarks(_signQuotesAt(quotes, now_ - MAX_BUNDLE_AGE - 1));
        vm.stopPrank();
    }

    function test_pushMarks_whenBundleEmpty_shouldRevert() public {
        MarketQuote[] memory quotes = new MarketQuote[](0);
        vm.prank(keeper);
        vm.expectRevert(ILPEquity.EmptyBundle.selector);
        lpEquity.pushMarks(_signQuotes(quotes));
    }

    function test_pushMarks_whenMarketUnknown_shouldRevert() public {
        MarketQuote[] memory quotes = new MarketQuote[](1);
        quotes[0] = MarketQuote({marketId: 9, mark: MARK, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        lpEquity.pushMarks(_signQuotes(quotes));
    }

    function test_pushMarks_whenFirstBundle_shouldOpenRoundApplyMarksAndCount() public {
        uint64 ts = uint64(vm.getBlockTimestamp());

        vm.prank(keeper);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundStarted(1, ts);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MarkApplied(MKT, MARK, 1e18, ts);
        vm.expectEmit(true, true, false, true);
        emit ILPEquity.MarksPushed(1, 1, ts, 1);
        lpEquity.pushMarks(_bundleFor(MKT, MARK, 0));

        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.id, 1);
        assertEq(r.oldest, ts);
        assertEq(r.newest, ts);
        assertEq(r.covered, 1);
        assertFalse(r.complete);
        assertEq(lpEquity.roundSeen(MKT), 1);
        assertEq(lpEquity.roundSeen(MKT2), 0);
        assertEq(lpEquity.completeAt(), 0);
        assertEq(lpEquity.opSeq(), 1);
        assertEq(marketRegistry.stateOf(MKT).markValue, uint256(MARK) * 1e18);
    }

    function test_pushMarks_whenEveryListedMarketCounted_shouldCompleteAtTheOldestBundle() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundleFor(MKT, MARK, 0));

        // the second market lands ten seconds later, inside the window
        vm.warp(ts + 10);
        vm.prank(keeper);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundCompleted(1, ts, 2);
        lpEquity.pushMarks(_bundleFor(MKT2, 365e18, 0));

        ILPEquity.Round memory r = lpEquity.currentRound();
        assertTrue(r.complete);
        assertEq(r.oldest, ts);
        assertEq(r.newest, ts + 10);
        assertEq(r.covered, 2);
        assertEq(lpEquity.completeAt(), ts);
    }

    function test_pushMarks_whenMarketRepeatedInRound_shouldCountItOnce() public {
        _push(_bundleFor(MKT, MARK, 0));
        _push(_bundleFor(MKT, MARK + 1, 0));
        assertEq(lpEquity.currentRound().covered, 1);
        assertFalse(lpEquity.currentRound().complete);
    }

    function test_pushMarks_whenStoredMarkFresher_shouldStillCountTheMarket() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        // a trade marks MKT at ts; a push from an older bundle is skipped by the registry
        _openFundedAs(SUB, 10e18, 3000e6);
        vm.warp(ts + 5);
        MarketQuote[] memory quotes = _mktQuotes2(1000e18, 0, 365e18, 0);
        _push(_signQuotesAt(quotes, ts - 1));

        assertEq(marketRegistry.stateOf(MKT).markValue, uint256(MARK) * 1e18); // kept the trade's mark
        assertEq(marketRegistry.stateOf(MKT).markAt, ts);
        assertTrue(lpEquity.currentRound().complete);
        assertEq(lpEquity.completeAt(), ts - 1);
    }

    function test_pushMarks_whenBundlePastTheWindow_shouldAbandonAndOpenANewRound() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundleFor(MKT, MARK, 0));

        vm.warp(ts + WINDOW + 1);
        vm.prank(keeper);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundAbandoned(1, 1);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundStarted(2, ts + WINDOW + 1);
        lpEquity.pushMarks(_bundleFor(MKT2, 365e18, 0));

        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.id, 2);
        assertEq(r.covered, 1);
        assertFalse(r.complete);
        assertEq(lpEquity.roundSeen(MKT), 1); // counted in the abandoned round only
        assertEq(lpEquity.roundSeen(MKT2), 2);
    }

    function test_pushMarks_whenBundleAtTheWindowEdge_shouldJoinTheRound() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundleFor(MKT, MARK, 0));
        vm.warp(ts + WINDOW);
        _push(_bundleFor(MKT2, 365e18, 0));
        assertEq(lpEquity.currentRound().id, 1);
        assertTrue(lpEquity.currentRound().complete);
    }

    function test_pushMarks_whenOlderBundleJoinsTheRound_shouldLowerTheFloor() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        vm.warp(ts + 20);
        _push(_signQuotesAt(_mktQuotes2(MARK, 0, 365e18, 0), ts + 20));
        // the next round opens at ts + 20; an older bundle inside the window is welcome
        _push(_bundleFor(MKT, MARK, 0)); // ts + 20, completed round ⇒ round 2
        assertEq(lpEquity.currentRound().id, 2);
        _push(_signQuotesAt(_mktQuotes2(MARK, 0, 365e18, 0), ts));
        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.oldest, ts);
        assertEq(r.newest, ts + 20);
        assertTrue(r.complete);
        assertEq(lpEquity.completeAt(), ts);
    }

    function test_pushMarks_whenOlderBundleStretchesPastTheWindow_shouldAbandon() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        vm.warp(ts + WINDOW + 1);
        _push(_bundleFor(MKT, MARK, 0));
        _push(_signQuotesAt(_mktQuotes2(MARK, 0, 365e18, 0), ts)); // older than the window allows
        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.id, 2);
        assertEq(r.oldest, ts);
        assertEq(r.newest, ts);
    }

    function test_pushMarks_whenRoundComplete_shouldOpenTheNextOnTheNextBundle() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        _push(_bundle2(MARK, 0, 365e18, 0));
        assertTrue(lpEquity.currentRound().complete);

        vm.warp(ts + 5);
        _push(_bundleFor(MKT, MARK, 0));
        ILPEquity.Round memory r = lpEquity.currentRound();
        assertEq(r.id, 2);
        assertEq(r.covered, 1);
        assertFalse(r.complete);
        assertEq(lpEquity.completeAt(), 0); // the open round carries no certification
    }

    function test_pushMarks_whenMarketListedMidRound_shouldRaiseTheTarget() public {
        _push(_bundleFor(MKT, MARK, 0));
        uint16 mkt3 = _listMarket();
        _push(_bundleFor(MKT2, 365e18, 0));
        assertFalse(lpEquity.currentRound().complete);
        _push(_bundleFor(mkt3, 50e18, 0));
        assertTrue(lpEquity.currentRound().complete);
        assertEq(lpEquity.currentRound().covered, 3);
    }

    function test_pushMarks_whenMarketDelisted_shouldCompleteWithoutIt() public {
        marketRegistry.setStatus(MKT2, IMarketRegistry.MarketStatus.DELISTED);
        _push(_bundleFor(MKT, MARK, 0));
        assertTrue(lpEquity.currentRound().complete);
    }

    function test_pushMarks_whenCountedMarketsDelisted_shouldNotCompleteUntilANewRound() public {
        uint64 ts = uint64(vm.getBlockTimestamp());
        uint16 mkt3 = _listMarket();
        _push(_bundleFor(MKT, MARK, 0));
        _push(_bundleFor(MKT2, 365e18, 0));
        assertEq(lpEquity.currentRound().covered, 2);
        assertFalse(lpEquity.currentRound().complete);

        // both counted markets leave the listing: one listed market against two counted
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.DELISTED);
        marketRegistry.setStatus(MKT2, IMarketRegistry.MarketStatus.DELISTED);
        assertEq(marketRegistry.listedCount(), 1);

        // the count overshoots the listing, so the round cannot complete inside its window
        _push(_bundleFor(mkt3, 50e18, 0));
        assertEq(lpEquity.currentRound().covered, 3);
        assertFalse(lpEquity.currentRound().complete);
        assertEq(lpEquity.completeAt(), 0);

        // past the window the round is abandoned and the next one completes on the listing
        vm.warp(ts + WINDOW + 1);
        vm.prank(keeper);
        vm.expectEmit(true, false, false, true);
        emit ILPEquity.RoundAbandoned(1, 3);
        lpEquity.pushMarks(_bundleFor(mkt3, 50e18, 0));
        assertEq(lpEquity.currentRound().id, 2);
        assertEq(lpEquity.currentRound().covered, 1);
        assertTrue(lpEquity.currentRound().complete);
    }
}
