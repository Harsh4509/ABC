// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginSnapshot} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice closedGains: the sum, leg by leg, of each CLOSING or CLOSED leg's positive price
///         gain. Nobody can realize that profit until the market reopens, so the risk-add and
///         withdrawal gates subtract it from equity. Losses stay in equity in full and never
///         offset another leg's gain. Pending accrual is never part of it: a realize settles it
///         in any session, so it is spendable like the balance, whatever its sign.
contract MarginClosedGainsTest is MarginTestBase {
    function setUp() public override {
        super.setUp();
        fund(sub, 2000e6);
    }

    function test_state_whenClosedLegInProfit_shouldExcludeTheGain() public {
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(pxC(AAPL, 210e18)));
        assertEq(s.equity, 3000e18); // the frozen +1,000 still counts in equity
        assertEq(s.closedGains, 1000e18); // but funds no new risk
    }

    function test_state_whenClosedLegInLoss_shouldExcludeNothing() public {
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(pxC(AAPL, 195e18)));
        assertEq(s.equity, 1500e18); // the frozen −500 drags equity in full
        assertEq(s.closedGains, 0);
    }

    function test_state_whenOpenLegInProfit_shouldExcludeNothing() public {
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(px(AAPL, 210e18)));
        assertEq(s.equity, 3000e18);
        assertEq(s.closedGains, 0);
    }

    /// A CLOSING leg is still tradable, so its MMR and BMR keep gating liquidations like an
    /// open leg's; only its gain is set aside.
    function test_state_whenClosingLegInProfit_shouldExcludeTheGainAndGateLikeOpen() public {
        setPos(sub, AAPL, 100e18, 200e18);
        MarginSnapshot memory closing = margin.state(sub, quotes1(pxClosing(AAPL, 210e18, 0)));
        MarginSnapshot memory open = margin.state(sub, quotes1(px(AAPL, 210e18)));
        assertEq(closing.equity, open.equity);
        assertEq(closing.imr, open.imr);
        assertEq(closing.mmrOpen, open.mmrOpen); // 1.5% × 21,000 = 315 still gates
        assertEq(closing.bmrOpen, open.bmrOpen);
        assertEq(closing.reserve, 0); // nothing held aside: the leg can still be reduced
        assertEq(closing.closedGains, 1000e18);
        assertEq(open.closedGains, 0);
    }

    /// Per leg, never netted: a closed loser does not unlock a closed winner's profit.
    function test_state_whenClosedWinnerAndCloser_shouldNotNetAcrossLegs() public {
        setPos(sub, AAPL, 100e18, 200e18); // frozen at 210 → +1,000
        setPos(sub, CL, 100e18, 70e18); // frozen at 62 → −800
        MarginSnapshot memory s = margin.state(sub, quotes2(pxC(AAPL, 210e18), pxC(CL, 62e18)));
        assertEq(s.equity, 2200e18); // 2,000 + 1,000 − 800
        assertEq(s.closedGains, 1000e18); // the −800 stays in equity; the +1,000 is set aside
        assertEq(s.equity - int256(s.closedGains), 1200e18); // what a risk add may spend
    }

    /// Pending accrual cash is not part of the frozen gain: a receivable is realizable while the
    /// market is closed, so it is spendable, and a payable counts against equity in full while
    /// the price gain stays set aside whole.
    function test_state_whenClosedLegHasPendingAccrual_shouldLeaveItOutOfTheGain() public {
        setPos(sub, AAPL, 100e18, 200e18);
        pm.setPending(sub, AAPL, 25e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(pxC(AAPL, 210e18)));
        assertEq(s.equity, 3025e18);
        assertEq(s.closedGains, 1000e18);
        assertEq(s.equity - int256(s.closedGains), 2025e18); // the receivable is spendable

        pm.setPending(sub, AAPL, -25e18);
        s = margin.state(sub, quotes1(pxC(AAPL, 210e18)));
        assertEq(s.equity, 2975e18);
        assertEq(s.closedGains, 1000e18);
        assertEq(s.equity - int256(s.closedGains), 1975e18); // the payable bites in full

        // a payable larger than the price gain: the gain stays frozen, the payable still counts
        pm.setPending(sub, AAPL, -1500e18);
        s = margin.state(sub, quotes1(pxC(AAPL, 210e18)));
        assertEq(s.equity, 1500e18);
        assertEq(s.closedGains, 1000e18);
        assertEq(s.equity - int256(s.closedGains), 500e18);
    }

    function test_state_whenClosedLegFlatOnPriceWithReceivable_shouldExcludeNothing() public {
        setPos(sub, AAPL, 100e18, 200e18);
        pm.setPending(sub, AAPL, 40e18); // e.g. a dividend credited while the stock is closed
        MarginSnapshot memory s = margin.state(sub, quotes1(pxC(AAPL, 200e18)));
        assertEq(s.equity, 2040e18);
        assertEq(s.closedGains, 0);
    }

    function test_state_whenOpenLegHasReceivable_shouldExcludeNothing() public {
        setPos(sub, AAPL, 100e18, 200e18);
        pm.setPending(sub, AAPL, 40e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(px(AAPL, 200e18)));
        assertEq(s.equity, 2040e18);
        assertEq(s.closedGains, 0);
    }
}
