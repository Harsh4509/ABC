// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IMargin, MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Margin.state: equity / IMR / MMR / BMR math on open-session books.
contract MarginStateTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    function test_RevertWhen_UnknownSubaccount() public {
        bytes32 ghost = acct(alice, 77); // never opened
        MarketQuote[] memory p = new MarketQuote[](0);
        vm.expectRevert(IMargin.InactiveSubaccount.selector);
        margin.state(ghost, p);
    }

    function test_RevertWhen_ClosedSubaccount() public {
        vm.prank(accountExecutor);
        am.closeSubaccount(sub);
        MarketQuote[] memory p = new MarketQuote[](0);
        vm.expectRevert(IMargin.InactiveSubaccount.selector);
        margin.state(sub, p);
        vm.expectRevert(IMargin.InactiveSubaccount.selector);
        margin.classify(sub, p);
    }

    function test_EmptyBook_ReturnsCollateralAndZeroThresholds() public {
        fund(sub, 1234e6);
        MarketQuote[] memory p = new MarketQuote[](0);
        MarginSnapshot memory snap = margin.state(sub, p);
        int256 eq = snap.equity;
        uint256 imr = snap.imr;
        uint256 mmr = snap.mmrOpen;
        uint256 bmr = snap.bmrOpen;
        assertEq(eq, 1234e18);
        assertEq(imr, 0);
        assertEq(mmr, 0);
        assertEq(bmr, 0);
    }

    function test_LongProfit() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 51_000e18))).equity;
        assertEq(eq, 2000e18); // 1000 + 1×1000
    }

    function test_LongLoss() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 49_500e18))).equity;
        assertEq(eq, 500e18);
    }

    function test_ShortProfit() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, -1e18, 50_000e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 49_000e18))).equity;
        assertEq(eq, 2000e18); // short gains when price falls
    }

    function test_ShortLoss() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, -1e18, 50_000e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 51_000e18))).equity;
        assertEq(eq, 0);
    }

    /// Liquidations §2.3 pre-state, exact values.
    function test_MultiMarket_SpecFixture() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarginSnapshot memory snap2 = margin.state(sub, quotes2(px(BTC, 58_900e18), px(ETH, 2990e18)));
        int256 eq = snap2.equity;
        uint256 imr = snap2.imr;
        uint256 mmr = snap2.mmrOpen;
        uint256 bmr = snap2.bmrOpen;
        assertEq(eq, 800e18); // 2000 − 1100 − 100
        assertEq(imr, 2_011_600_000e12); // 2.4%×58,900 + 2%×29,900
        assertEq(mmr, 1_005_800_000e12); // ×0.5 — doc's 1,005.8
        assertEq(bmr, 352_030_000e12); // ×0.175 — doc's ≈352
    }

    function test_ThresholdOrdering() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarginSnapshot memory snap3 = margin.state(sub, quotes2(px(BTC, 58_900e18), px(ETH, 2990e18)));
        uint256 imr = snap3.imr;
        uint256 mmr = snap3.mmrOpen;
        uint256 bmr = snap3.bmrOpen;
        assertLe(bmr, mmr);
        assertLe(mmr, imr);
    }

    function test_NegativeEquity() public {
        fund(sub, 1500e6);
        setPos(sub, CL, 200e18, 78e18);
        MarginSnapshot memory snap4 = margin.state(sub, quotes1(px(CL, 68e18)));
        int256 eq = snap4.equity;
        uint256 bmr = snap4.bmrOpen;
        assertEq(eq, -500e18); // 1500 − 2000 — §2.6-B
        assertEq(bmr, 71_400_000e12); // 0.525% × 13,600
    }

    function test_RevertWhen_UnknownMarket() public {
        fund(sub, 1000e6);
        setPos(sub, 99, 1e18, 100e18); // imrFraction(99) == 0 — config poison
        vm.expectRevert(abi.encodeWithSelector(IMargin.UnknownMarket.selector, uint16(99)));
        margin.state(sub, quotes1(px(99, 100e18)));
    }

    function test_PendingCashflow_CreditIncreasesEquity() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        pm.setPending(sub, BTC, 50e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 50_000e18))).equity;
        assertEq(eq, 1050e18);
    }

    function test_PendingCashflow_DebitDecreasesEquity() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1e18, 50_000e18);
        pm.setPending(sub, BTC, -50e18);
        int256 eq = margin.state(sub, quotes1(px(BTC, 50_000e18))).equity;
        assertEq(eq, 950e18);
    }

    /// An accrual-driven breach is detectable on-chain — the reason the hook exists.
    function test_PendingCashflow_AloneCanBreachMmr() public {
        fund(sub, 1300e6);
        setPos(sub, BTC, 1e18, 50_000e18); // flat UPnL, imr 1200, mmr 600
        pm.setPending(sub, BTC, -750e18);
        MarginSnapshot memory snap5 = margin.state(sub, quotes1(px(BTC, 50_000e18)));
        int256 eq = snap5.equity;
        uint256 mmr = snap5.mmrOpen;
        assertEq(eq, 550e18);
        assertLt(eq, mmr.toInt256());
    }

    // ── rounding, protocol-favor (1-wei cases) ──
    function test_Rounding_NotionalAndThresholdsCeil() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1, 50_000); // 1 wei of units at a dust price
        MarginSnapshot memory snap6 = margin.state(sub, quotes1(px(BTC, 50_000)));
        uint256 imr = snap6.imr;
        uint256 mmr = snap6.mmrOpen;
        uint256 bmr = snap6.bmrOpen;
        // notional = ceil(1 × 50,000 / 1e18) = 1 cash wei; imr = ceil(1 × 2.4e16/1e18) = 1; ceil chain
        assertEq(imr, 1);
        assertEq(mmr, 1);
        assertEq(bmr, 1);
    }

    function test_Rounding_ProfitFloorsLossCeils() public {
        fund(sub, 1000e6);
        setPos(sub, BTC, 1, 50_000e18);
        // sub-wei profit (1 unit-wei × 1 price-wei / 1e18) → floors to 0
        int256 eqProfit = margin.state(sub, quotes1(px(BTC, 50_000e18 + 1))).equity;
        assertEq(eqProfit, 1000e18);
        // sub-wei loss → ceils (in magnitude) to 1 cash wei
        int256 eqLoss = margin.state(sub, quotes1(px(BTC, 50_000e18 - 1))).equity;
        assertEq(eqLoss, 1000e18 - 1);
    }

    function test_HugeValues_NoOverflow() public {
        fund(sub, 1e3 * 1e6);
        // max size at an absurd $1e12 mark — notional ~1.7e50 cash wei, far inside int256.
        // (Joint maxima int128.max × uint192.max would exceed uint256 in the 1e18 bridge and
        // revert protectively in mulDiv — unreachable for any real book.)
        setPos(sub, BTC, type(int128).max, 1);
        MarketQuote[] memory p = quotes1(px(BTC, 1e30));
        margin.state(sub, p); // must not revert
    }
}
