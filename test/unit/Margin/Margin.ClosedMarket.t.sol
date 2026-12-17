// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {MarginSnapshot, MarginState} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice The closed-market model (Liquidations §2.4): full frozen UPnL — profit AND loss —
///         counts in equity, the closed leg's MMR is held aside as the reserve, gates run on
///         free = equity − reserve vs the open-leg thresholds. Plus the split view-rescale.
contract MarginClosedMarketTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    function test_FrozenLossCounts() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        int256 eq = margin.state(sub, quotes1(pxC(AAPL, 195e18))).equity;
        assertEq(eq, 1500e18); // −500 frozen loss drags equity
    }

    function test_FrozenProfitCounts() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        int256 eq = margin.state(sub, quotes1(pxC(AAPL, 210e18))).equity;
        assertEq(eq, 3000e18); // +1000 frozen profit counts — no surprise liquidation at the bell
    }

    /// The closed leg's MMR moves to the reserve; the open-leg thresholds exclude it.
    function test_ClosedLeg_ReserveHoldsItsMmr() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory snap = margin.state(sub, quotes1(pxC(AAPL, 195e18)));
        uint256 imr = snap.imr;
        uint256 mmrOpen = snap.mmrOpen;
        uint256 bmrOpen = snap.bmrOpen;
        uint256 reserve = snap.reserve;
        assertEq(imr, 585e18); // 3% × 19,500 — FULL book, base of the spending gate
        assertEq(reserve, 292_500e15); // 1.5% × 19,500 — held aside
        assertEq(mmrOpen, 0); // no open legs
        assertEq(bmrOpen, 0);
    }

    /// Mixed book: open BTC thresholds gate, closed AAPL maintenance reserves (§2.4 example).
    function test_MixedBook_SpecFixture() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory snap2 = margin.state(sub, quotes2(px(BTC, 59_200e18), pxC(AAPL, 195e18)));
        int256 eq = snap2.equity;
        uint256 mmrOpen = snap2.mmrOpen;
        uint256 bmrOpen = snap2.bmrOpen;
        uint256 reserve = snap2.reserve;
        assertEq(eq, 700e18); // 2000 − 800 − 500, full frozen UPnL
        assertEq(reserve, 292_500e15); // AAPL 1.5% × 19,500
        assertEq(mmrOpen, 710_400e15); // BTC 1.2% × 59,200
        assertEq(bmrOpen, 248_640e15); // BTC 0.42% × 59,200
        // free = 407.5 < MMR_open 710.4 → LIQUIDATABLE (above BMR_open 248.64)
        assertEq(
            uint8(margin.classify(sub, quotes2(px(BTC, 59_200e18), pxC(AAPL, 195e18)))), uint8(MarginState.LIQUIDATABLE)
        );
    }

    /// §2.4: frozen profit DEFENDS the book — the superseded min(UPnL, 0) rule would have
    /// liquidated this account; the reserve model does not.
    function test_FrozenProfitDefends_NotLiquidatable() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18); // mark 58,700 → −1,300
        setPos(sub, AAPL, 100e18, 200e18); // frozen at 210 → +1,000 counts
        MarginSnapshot memory snap3 = margin.state(sub, quotes2(px(BTC, 58_700e18), pxC(AAPL, 210e18)));
        int256 eq = snap3.equity;
        uint256 mmrOpen = snap3.mmrOpen;
        uint256 reserve = snap3.reserve;
        assertEq(eq, 1700e18); // 2000 − 1300 + 1000
        // reserve = AAPL MMR at its FROZEN mark: 1.5% × 21,000 = 315 (doc prose reuses 292.5 —
        // an arithmetic slip; DESIGN.md §7)
        assertEq(reserve, 315e18);
        int256 free = eq - reserve.toInt256(); // 1700 − 315 = 1,385
        assertEq(free, 1385e18);
        assertGe(free, mmrOpen.toInt256()); // 1,407.5 ≥ 704.4 → not liquidatable
        assertEq(
            uint8(margin.classify(sub, quotes2(px(BTC, 58_700e18), pxC(AAPL, 210e18)))),
            uint8(MarginState.RESTRICTED) // eq 1700 < full IMR (2.4%×58,700 + 630 = 2,038.8)
        );
    }

    function test_SameMarkOpenSession_SameEquity_NoReserve() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory snap4 = margin.state(sub, quotes1(px(AAPL, 210e18)));
        int256 eqOpen = snap4.equity;
        uint256 mmrOpen = snap4.mmrOpen;
        uint256 rsvOpen = snap4.reserve;
        MarginSnapshot memory snap5 = margin.state(sub, quotes1(pxC(AAPL, 210e18)));
        int256 eqClosed = snap5.equity;
        uint256 mmrOpenC = snap5.mmrOpen;
        uint256 rsvClosed = snap5.reserve;
        assertEq(eqOpen, eqClosed); // full UPnL either way — equity is session-independent
        assertEq(rsvOpen, 0);
        assertEq(mmrOpenC, 0); // closing the session moves the SAME maintenance...
        assertEq(rsvClosed, mmrOpen); // ...from the open thresholds into the reserve
    }

    /// Pending accrual cash is a REAL settleable debt/credit: it enters unclamped on closed
    /// sessions too (DESIGN.md §5, flagged decision).
    function test_PendingCashflow_UnclampedOnClosedLeg() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        pm.setPending(sub, AAPL, 25e18);
        int256 eq = margin.state(sub, quotes1(pxC(AAPL, 210e18))).equity;
        assertEq(eq, 3025e18); // frozen profit + accrual credit
        pm.setPending(sub, AAPL, -25e18);
        eq = margin.state(sub, quotes1(pxC(AAPL, 210e18))).equity;
        assertEq(eq, 2975e18);
    }

    // ── split view-rescale: valuation invariant across a split ──
    function test_SplitRescale_ValuationInvariant() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 300e18);
        MarginSnapshot memory snap6 = margin.state(sub, quotes1(px(AAPL, 300e18)));
        int256 eqBefore = snap6.equity;
        uint256 imrBefore = snap6.imr;

        pm.setSplit(AAPL, 2e18); // 1:1 split → 200 units @ 150, mark halves too
        MarginSnapshot memory snap7 = margin.state(sub, quotes1(px(AAPL, 150e18)));
        int256 eqAfter = snap7.equity;
        uint256 imrAfter = snap7.imr;

        assertEq(eqBefore, eqAfter); // zero-PnL by construction
        assertEq(imrBefore, imrAfter); // same notional → same requirement
    }

    function test_SplitRescale_UpnlTracksPostSplitMark() public {
        fund(sub, 2000e6);
        setPos(sub, AAPL, 100e18, 300e18);
        pm.setSplit(AAPL, 2e18); // current-scale: 200 units @ 150
        int256 eq = margin.state(sub, quotes1(px(AAPL, 160e18))).equity;
        assertEq(eq, 4000e18); // 2000 + 200×(160−150)
    }
}
