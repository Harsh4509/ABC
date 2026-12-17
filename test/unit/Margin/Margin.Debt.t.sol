// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Margin counts a negative balance, owed to the LP: equity = balance + Σ UPnL.
contract MarginDebtTest is MarginTestBase {
    function test_State_EmptyBookWithDebt_NegativeEquity() public {
        fund(sub, 1000e6);
        _bookLoss(sub, 1500e6); // balance −500
        MarginSnapshot memory snap = margin.state(sub, new MarketQuote[](0));
        int256 eq = snap.equity;
        uint256 imr = snap.imr;
        assertEq(eq, -500e18);
        assertEq(imr, 0);
    }

    function test_State_DebtNetsAgainstUnrealizedProfit() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1e18, 40_000e18); // mark 50,000 → +10,000
        _bookLoss(sub, 1500e6); // balance −500
        int256 eq = margin.state(sub, quotes1(px(BTC, 50_000e18))).equity;
        assertEq(eq, 9500e18); // −500 + 10,000
    }

    /// One BTC leg at +10,000 on a zero balance: IMR 1,200, MMR 600, BMR 210. Booking debt walks
    /// the account down through every state boundary, repaying walks it back up.
    function test_Classify_DebtMovesStateAcrossEveryBoundary() public {
        setPos(sub, BTC, 1e18, 40_000e18);
        MarketQuote[] memory p = quotes1(px(BTC, 50_000e18));

        _bookLoss(sub, 8800e6); // equity 1,200 == IMR
        _assertState(p, MarginState.HEALTHY, 1200e18);
        _bookLoss(sub, 1e6); // 1,199 < IMR
        _assertState(p, MarginState.RESTRICTED, 1199e18);
        _bookLoss(sub, 599e6); // 600 == MMR
        _assertState(p, MarginState.RESTRICTED, 600e18);
        _bookLoss(sub, 1e6); // 599 < MMR
        _assertState(p, MarginState.LIQUIDATABLE, 599e18);
        _bookLoss(sub, 389e6); // 210 == BMR
        _assertState(p, MarginState.LIQUIDATABLE, 210e18);
        _bookLoss(sub, 1e6); // 209 < BMR
        _assertState(p, MarginState.BACKSTOP, 209e18);

        _repay(sub, 991e6); // back to 1,200
        _assertState(p, MarginState.HEALTHY, 1200e18);
        assertEq(am.balanceOf(sub), -8800e6);
    }

    function test_Withdrawable_ZeroWhileInDebt() public {
        setPos(sub, BTC, 1e18, 40_000e18); // +10,000
        _bookLoss(sub, 1000e6);
        MarketQuote[] memory p = quotes1(px(BTC, 50_000e18));
        // equity 9,000 − IMR 1,200 leaves headroom, but there is no balance to release
        MarginSnapshot memory snap2 = margin.state(sub, p);
        int256 eq = snap2.equity;
        uint256 imr = snap2.imr;
        assertGt(eq - int256(imr), 0);
        assertEq(margin.withdrawable(sub, p), 0);
    }

    // ── helpers ──

    function _bookLoss(bytes32 account, uint256 units) internal {
        vm.prank(address(liquidationExecutor));
        am.applyLoss(account, units);
    }

    function _repay(bytes32 account, uint256 units) internal {
        vm.prank(address(tradeExecutor));
        am.applyProfit(account, units);
    }

    function _assertState(MarketQuote[] memory p, MarginState expected, int256 expectedEquity) internal view {
        int256 eq = margin.state(sub, p).equity;
        assertEq(eq, expectedEquity);
        assertEq(uint8(margin.classify(sub, p)), uint8(expected));
    }
}
