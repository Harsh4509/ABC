// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";
import {BundleLib, Reduction} from "../helpers/BundleLib.sol";

/// @notice A loss beyond a cross subaccount's cash, realized by a keeper door while another
///         leg of the same subaccount holds unrealized profit, is netted against that profit:
///         the trader leaves with their equity and the LP is not charged for a hedge that
///         never moved. BTC, ETH and AAPL: IMR 2%, MMR 1%, BMR 0.5%, penalty 1%, no accruals.
contract HedgeDebtTest is FullStackTestBase {
    uint16 internal BTC;
    uint16 internal ETH;
    uint16 internal AAPL;

    function setUp() public override {
        super.setUp();
        BTC = _listRiskMarket();
        ETH = _listRiskMarket();
        AAPL = _listRiskMarket();
    }

    function test_forceClose_whenHedgeLoserExceedsCash_shouldNetAgainstWinner() public {
        bytes32 acct = _openSub(alice);
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = _lpBalance();

        // 10,000 in; long 1 BTC @ 100,000 and short 25 ETH @ 4,000
        _trade(acct, BTC, 1e18, 10_000e6, _book(100_000e18, 4000e18));
        _trade(acct, ETH, -25e18, 0, _book(100_000e18, 4000e18));
        // BTC +50,000, ETH −50,000: equity 10,000; 3,900 out leaves 6,100 ≥ IMR 6,000
        _trade(acct, 0, 0, -3900e6, _book(150_000e18, 6000e18));

        // ETH winds down and is force-closed: loss 50,000 vs cash 6,100
        marketRegistry.setStatus(ETH, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        vm.prank(keeper);
        PriceBundle memory book = _book(150_000e18, 6000e18);
        liquidationExecutor.forceClose(acct, ETH, book, BundleLib.indexOf(book, ETH));
        assertEq(am.balanceOf(acct), -(50_000e6 - 6100e6));

        // the trader closes BTC (+50,000) and takes out what is left
        _trade(acct, BTC, -1e18, 0, _book(150_000e18, 6000e18));
        _trade(acct, 0, 0, -am.balanceOf(acct), _book(150_000e18, 6000e18));
        assertEq(am.balanceOf(acct), 0);

        // the hedge never moved: the trader leaves with the 10,000 put in, the LP is flat
        assertEq(am.balanceOf(MAIN), mainBefore);
        assertEq(_lpBalance(), lpBefore);
    }

    /// Same book liquidated with a single-leg plan on the losing ETH leg.
    function test_liquidate_whenSingleLegPlanOnHedgeLoser_shouldNetAgainstWinner() public {
        bytes32 acct = _openSub(alice);
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = _lpBalance();

        _trade(acct, BTC, 1e18, 10_000e6, _book(100_000e18, 4000e18));
        _trade(acct, ETH, -25e18, 0, _book(100_000e18, 4000e18));
        _trade(acct, 0, 0, -3900e6, _book(150_000e18, 6000e18));

        // ETH 6,130: equity 6,100 + 50,000 − 53,250 = 2,850 vs MMR 3,032.5, BMR 1,516.25
        // ⇒ LIQUIDATABLE; the keeper closes ETH only: loss 53,250 vs cash 6,100
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: ETH, fillDelta: 25e18}); // the short is reduced by buying
        vm.prank(keeper);
        liquidationExecutor.liquidate(acct, _withPlan(_book(150_000e18, 6130e18), plan), _noCommission());

        // 53,250 loss − 6,100 cash + 1,350 penalty (1,532.5 capped so free equity stays at BTC's MMR 1,500)
        assertEq(am.balanceOf(acct), -(53_250e6 - 6100e6 + 1350e6));

        _trade(acct, BTC, -1e18, 0, _book(150_000e18, 6130e18));
        _trade(acct, 0, 0, -am.balanceOf(acct), _book(150_000e18, 6130e18));

        // the trader keeps its equity at liquidation (2,850) less the penalty: raw 1% × 153,250
        // = 1,532.5 capped at 1,350 so free equity stays at BTC's MMR 1,500
        // ⇒ 3,900 + 1,500 back of the 10,000 put in
        assertEq(am.balanceOf(MAIN), mainBefore - 4600e6);
        assertEq(_lpBalance(), lpBefore + 4600e6);
        assertEq(am.balanceOf(acct), 0);
    }

    /// A frozen AAPL winner rides through a Friday backstop of an open BTC loser.
    function test_backstop_whenFrozenWinnerRidesThrough_shouldNetAgainstItAtReopen() public {
        bytes32 acct = _openSub(alice);
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = _lpBalance();

        // 6,000 in; long 1 BTC @ 100,000 and long 1,000 AAPL @ 200: IMR 2,000 + 4,000
        _trade(acct, BTC, 1e18, 6000e6, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 200e18)));
        _trade(acct, AAPL, 1000e18, 0, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 200e18)));
        // AAPL 225 (+25,000): 1,000 out leaves equity 30,000 ≥ IMR 6,500
        _trade(acct, 0, 0, -1000e6, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 225e18)));

        // Friday: AAPL frozen at 225, BTC 72,150 (−27,850): equity 5,000 + 25,000 − 27,850
        // = 2,150, reserve 2,250 ⇒ free −100 < BMR 360.75: BACKSTOP; loss 27,850 vs cash 5,000
        vm.prank(keeper);
        liquidationExecutor.backstopLiquidate(acct, _bundleOf(_px(BTC, 72_150e18), _pxClosed(AAPL, 225e18)));
        // no penalty or seizure on a zero balance; AAPL still open, so nothing is written off
        assertEq(am.balanceOf(acct), -(27_850e6 - 5000e6));

        // Monday: AAPL reopens at 225. Still owing 22,850, equity 2,150 < MMR 2,250
        // ⇒ LIQUIDATABLE: the trader cannot close the winner
        TradeIntent memory closeWinner = _intentAs(acct, CLOSE_ALL, 0);
        closeWinner.marketId = AAPL;
        PriceBundle memory closeBundle = _withFill(_bundleOf(_px(AAPL, 225e18)), closeWinner, 1000e18);
        vm.expectRevert(
            abi.encodeWithSelector(ITradeExecutor.OpNotAllowedInState.selector, uint8(MarginState.LIQUIDATABLE))
        );
        _execSigned(_signAs(TRADER_PK, closeWinner), closeBundle);

        // the keeper liquidates AAPL: +25,000 repays 22,850; penalty min(1% × 225,000, 2,150)
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: AAPL, fillDelta: -1000e18});
        vm.prank(keeper);
        liquidationExecutor.liquidate(acct, _withPlan(_bundleOf(_px(AAPL, 225e18)), plan), _noCommission());

        // the trader keeps only the 1,000 taken out before the crash; the LP keeps 5,000
        assertEq(am.balanceOf(acct), 0);
        assertEq(am.balanceOf(MAIN), mainBefore - 5000e6);
        assertEq(_lpBalance(), lpBefore + 5000e6);
    }

    /// While the only leg left is frozen, insolvency is measured on restricted equity
    /// (equity − MMR_closed), never on the real balance, and nothing is seized or written off.
    function test_backstop_whenOnlyFrozenLegRemains_shouldMeasureInsolvencyOnRestrictedEquity() public {
        bytes32 acct = _openSub(alice);

        // same book as above: 5,000 cash, long 1 BTC @ 100,000, long 1,000 AAPL @ 200 (+25,000 at 225)
        _trade(acct, BTC, 1e18, 6000e6, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 200e18)));
        _trade(acct, AAPL, 1000e18, 0, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 200e18)));
        _trade(acct, 0, 0, -1000e6, _bundleOf(_px(BTC, 100_000e18), _px(AAPL, 225e18)));
        vm.prank(keeper);
        liquidationExecutor.backstopLiquidate(acct, _bundleOf(_px(BTC, 72_150e18), _pxClosed(AAPL, 225e18)));

        // real balance −22,850; the frozen AAPL leg carries +25,000
        assertEq(am.balanceOf(acct), -22_850e6);
        assertEq(positionManager.countOf(acct), 1);

        // restricted equity = equity − MMR_closed = 2,150 − 2,250 = −100 ⇒ insolvent (BACKSTOP).
        // real balance − MMR_closed would be −25,100: a different number the contracts never use.
        PriceBundle memory frozen = _bundleOf(_pxClosed(AAPL, 225e18));
        MarginSnapshot memory snap = margin.state(acct, frozen.quotes);
        assertEq(snap.equity, 2150e18);
        assertEq(snap.reserve, 2250e18);
        assertEq(snap.freeEquity, -100e18);
        assertEq(uint8(snap.state), uint8(MarginState.BACKSTOP));

        // nothing can act on it until the session reopens: no seizure, no write-off
        vm.prank(keeper);
        vm.expectRevert(ILiquidationExecutor.NothingToBackstop.selector);
        liquidationExecutor.backstopLiquidate(acct, frozen);
        assertEq(am.balanceOf(acct), -22_850e6);
    }

    /* ============================================================ */
    /* ====================== Test Fixtures ======================= */
    /* ============================================================ */

    function _listRiskMarket() internal returns (uint16) {
        return marketRegistry.listMarket(
            IMarketRegistry.MarketConfig({
                imrFraction: 0.02e18,
                mmrFactor: 0.5e18, // MMR 1%
                bmrFactor: 0.25e18, // BMR 0.5%
                liqPenaltyRate: 0.01e18,
                maxCommission: 0,
                maxOINotionalLong: 1_000_000e18,
                maxOINotionalShort: 1_000_000e18,
                accrualCaps: IMarketRegistry.AccrualCaps({
                    maxFundingRate: 0.01e18,
                    maxFundingMarkup: 0.001e18,
                    maxBorrowRate: 0.01e18,
                    maxRollPerUnit: 0.01e18,
                    maxDivPerUnit: 0.05e18
                }),
                stepSize: 0,
                minSize: 0,
                name: "RISK/USD"
            })
        );
    }

    function _lpBalance() internal view returns (int256) {
        return am.balanceOf(am.lpAccount());
    }

    /// @dev Funds `account` with `collateral` against `b` when nonzero, then signs and executes
    ///      a market order of `size` on `marketId` when nonzero.
    function _trade(bytes32 account, uint16 marketId, int256 size, int256 collateral, PriceBundle memory b) internal {
        if (collateral != 0) _execFunding(_signFundingAs(TRADER_PK, _fundingIntentAs(account, collateral)), b);
        if (size == 0) return;
        TradeIntent memory o = _intentAs(account, size, 0);
        o.marketId = marketId;
        _exec(_signAs(TRADER_PK, o), b, SignedMath.abs(size));
    }

    /// @dev An open-session price that also fills at the mark.
    function _px(uint16 id, uint192 price) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: id, mark: price, exec: price, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    /// @dev A closed-session price: frozen last-close mark, no fill.
    function _pxClosed(uint16 id, uint192 price) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: id, mark: price, exec: 0, fx: 1e18, fillDelta: 0, session: Session.CLOSED});
    }

    function _bundleOf(MarketQuote memory a) internal view returns (PriceBundle memory) {
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = a;
        return _signQuotes(p);
    }

    function _bundleOf(MarketQuote memory a, MarketQuote memory b) internal view returns (PriceBundle memory) {
        MarketQuote[] memory p = new MarketQuote[](2);
        p[0] = a;
        p[1] = b;
        return _signQuotes(p);
    }

    function _book(uint192 btc, uint192 eth) internal view returns (PriceBundle memory) {
        return _bundleOf(_px(BTC, btc), _px(ETH, eth));
    }
}
