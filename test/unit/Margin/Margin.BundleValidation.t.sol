// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMargin, MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Margin.state bundle rules: strict ordering, completeness, inert extras.
contract MarginBundleValidationTest is MarginTestBase {
    function setUp() public override {
        super.setUp();
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
    }

    function test_RevertWhen_Descending() public {
        vm.expectRevert(IMargin.UnsortedBundle.selector);
        margin.state(sub, quotes2(px(ETH, 2990e18), px(BTC, 58_900e18)));
    }

    function test_RevertWhen_DuplicateMarket() public {
        vm.expectRevert(IMargin.UnsortedBundle.selector);
        margin.state(sub, quotes3(px(BTC, 58_900e18), px(BTC, 58_900e18), px(ETH, 2990e18)));
    }

    function test_RevertWhen_MarkMissingForOpenPosition() public {
        vm.expectRevert(IMargin.MissingMark.selector);
        margin.state(sub, quotes1(px(BTC, 58_900e18))); // ETH mark absent
    }

    function test_RevertWhen_EmptyPricesWithOpenPositions() public {
        MarketQuote[] memory p = new MarketQuote[](0);
        vm.expectRevert(IMargin.MissingMark.selector);
        margin.state(sub, p);
    }

    /// Extra prices are inert — required so the SAME bundle re-validates at the post-check
    /// after a leg was fully closed earlier in the call.
    function test_ExtraPriceForUnheldMarket_IsInert() public view {
        MarginSnapshot memory snap = margin.state(sub, quotes2(px(BTC, 58_900e18), px(ETH, 2990e18)));
        int256 eq2 = snap.equity;
        uint256 imr2 = snap.imr;
        MarginSnapshot memory snap2 = margin.state(sub, quotes3(px(BTC, 58_900e18), px(ETH, 2990e18), px(CL, 68e18)));
        int256 eq3 = snap2.equity;
        uint256 imr3 = snap2.imr;
        assertEq(eq2, eq3);
        assertEq(imr2, imr3);
    }

    /// Even an UNCONFIGURED market's quote is inert without a position — the
    /// imrFraction poison check only runs for live legs.
    function test_ExtraPriceForUnknownMarket_IsInert() public view {
        int256 eq = margin.state(sub, quotes3(px(BTC, 58_900e18), px(ETH, 2990e18), px(99, 1e18))).equity;
        assertEq(eq, 800e18);
    }

    function test_ExactCoverage_Passes() public view {
        int256 eq = margin.state(sub, quotes2(px(BTC, 58_900e18), px(ETH, 2990e18))).equity;
        assertEq(eq, 800e18);
    }
}
