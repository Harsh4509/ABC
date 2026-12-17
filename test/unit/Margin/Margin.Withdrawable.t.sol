// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice withdrawable = clamp0(min(equity − closedGains − IMR, collateral)) — the conservative
///         variant: unrealized profit can cover IMR but can never itself be withdrawn, and a
///         closing or closed leg's profit does not even cover IMR.
contract MarginWithdrawableTest is MarginTestBase {
    function test_NoPositions_FullBalance() public {
        fund(sub, 777e6);
        MarketQuote[] memory p = new MarketQuote[](0);
        assertEq(margin.withdrawable(sub, p), 777e6);
    }

    function test_EquityMinusImrBinds() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        // loss 500 → equity 1500; imr at MARK = 2.4% × 49,500 = 1,188 → 312 < collateral 2000
        assertEq(margin.withdrawable(sub, quotes1(px(BTC, 49_500e18))), 312e6);
    }

    function test_CollateralCapBinds_UpnlNotWithdrawable() public {
        fund(sub, 100e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        // profit 5000 → equity 5100; eq − imr = 3900, but only 100 of realized cash exists
        assertEq(margin.withdrawable(sub, quotes1(px(BTC, 55_000e18))), 100e6);
    }

    function test_UpnlCoversImr_FullCollateralWithdrawable() public {
        // the doc's example-E shape: enough unrealized profit to cover IMR frees all real cash
        fund(sub, 1200e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        // profit 2,500 → equity 3,700; imr at mark = 2.4% × 52,500 = 1,260
        // eq − imr = 2,440 > collateral → the full 1,200 of realized cash is withdrawable
        assertEq(margin.withdrawable(sub, quotes1(px(BTC, 52_500e18))), 1200e6);
    }

    function test_Restricted_Zero() public {
        fund(sub, 900e6);
        setPos(sub, BTC, 1e18, 50_000e18); // eq 900 < imr 1200
        assertEq(margin.withdrawable(sub, quotes1(px(BTC, 50_000e18))), 0);
    }

    function test_NegativeEquity_Zero() public {
        fund(sub, 100e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        assertEq(margin.withdrawable(sub, quotes1(px(BTC, 45_000e18))), 0);
    }

    /// A frozen leg's profit still counts in equity (it defends the book) but is not spendable:
    /// the same risk-add rule the trade door applies.
    function test_FrozenLeg_GainNotSpendable() public {
        fund(sub, 10_000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        // frozen at 210: eq 11,000 − closedGains 1,000 − imr 630 = 9,370 < balance 10,000
        assertEq(margin.withdrawable(sub, quotes1(pxC(AAPL, 210e18))), 9370e6);
        // the same book with the session open: eq 11,000 − imr 630 = 10,370 > balance
        assertEq(margin.withdrawable(sub, quotes1(px(AAPL, 210e18))), 10_000e6);
    }

    function test_ClosingLeg_GainNotSpendable() public {
        fund(sub, 10_000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        assertEq(margin.withdrawable(sub, quotes1(pxClosing(AAPL, 210e18, 0))), 9370e6);
    }

    function test_FrozenLeg_LossCountsInFull() public {
        fund(sub, 10_000e6);
        setPos(sub, AAPL, 100e18, 200e18);
        // frozen at 190: eq 9,000 − imr 570 = 8,430; nothing is set aside on a loser
        assertEq(margin.withdrawable(sub, quotes1(pxC(AAPL, 190e18))), 8430e6);
    }

    function test_FrozenLeg_GainOnlyHeadroom_Zero() public {
        fund(sub, 600e6);
        setPos(sub, AAPL, 100e18, 200e18);
        // frozen at 210: eq 1,600 ≥ imr 630 is HEALTHY, but eq − closedGains = 600 < 630
        assertEq(margin.withdrawable(sub, quotes1(pxC(AAPL, 210e18))), 0);
    }
}
