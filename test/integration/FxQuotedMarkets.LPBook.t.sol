// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketQuote} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL} from "src/interfaces/ITradeExecutor.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {FxStackTestBase} from "../base/FxStackTestBase.sol";

/// @notice The LP's book value on markets quoted in another currency. The registry keeps each market's
///         unrealized price PnL in the quote currency next to the fx it was last valued at, and
///         the book value is minus the sum of their USD values, minus the accrual gains. A mark move, an fx move
///         and a position touch each revalue it, so it stays the mirror of what Margin reports
///         for the traders at the same marks and fx.
contract FxQuotedMarketsLPBookTest is FxStackTestBase {
    bytes32 internal SUB3;

    function setUp() public override {
        super.setUp();
        SUB3 = _openSub(alice);
    }

    /// @dev The market's stored mark and fx as an open quote.
    function _stored(uint16 id) internal view returns (MarketQuote memory) {
        IMarketRegistry.MarketState memory s = _marketState(id);
        return _open(id, uint192(uint256(s.markValue) / s.splitFactor), s.fx);
    }

    function _book() internal view returns (int256) {
        return CashLib.floorDiv(marketRegistry.bookValue(), int256(marketRegistry.BOOK_SCALE()));
    }

    /// @dev Sums what Margin reports for the three accounts at the stored marks and fx and checks
    ///      the book value offsets it. Margin rounds each leg against the trader up to three
    ///      times (quote-currency value, conversion, accrual) and the book read floors once.
    function _assertBookMirrorsTraders(uint256 legs) internal view {
        MarketQuote[] memory quotes = _p2(_stored(NIK), _stored(UJ));
        int256 traders;
        bytes32[3] memory subs = [SUB, SUB2, SUB3];
        for (uint256 i; i < 3; ++i) {
            if (positionManager.countOf(subs[i]) == 0) continue;
            traders += _openValue(subs[i], quotes);
        }
        int256 gap = traders + _book();
        assertLe(gap, 0, "book overstates the LP");
        assertGe(gap, -int256(3 * legs + 1), "book understates the LP beyond rounding");
    }

    function test_bookValue_shouldMirrorTheTradersAcrossMarkAndFxMoves() public {
        // a Nikkei long and a smaller short, and a USD/JPY long; each trade marks its market
        _fundSubAs(SUB, 20_000e6);
        _fundSubAs(SUB2, 10_000e6);
        _fundSubAs(SUB3, 10_000e6);
        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        _tradeOn(SUB2, NIK, -150e18, _b1(_nik(NIK_ENTRY, 150e18)));
        _tradeOn(SUB3, UJ, 50_000e18, _b1(_uj(150e18)));
        assertEq(marketRegistry.bookValue(), 0); // everyone sits at their entry
        _assertBookMirrorsTraders(3);

        // the index moves, the fx stays
        _pushMarks(_b2(_nik(39_500e18, 150e18), _uj(150e18)));
        _assertBookMirrorsTraders(3);

        // the fx moves, the index stays: both markets reprice in USD
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushMarks(_b2(_nik(39_500e18, 158e18), _uj(158e18)));
        _assertBookMirrorsTraders(3);

        // both move, and the accrual entries land between two pushes
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushDividend(NIK, 2e18, -2e18);
        _pushFunding(NIK, -0.0001e18, _usdPrice(39_500e18, _fx(158e18)));
        _pushMarks(_b2(_nik(36_900e18, 141e18), _uj(141e18)));
        _assertBookMirrorsTraders(3);

        // a partial reduce at yet another fx, then a push
        vm.warp(vm.getBlockTimestamp() + 1);
        _tradeOn(SUB, NIK, -100e18, _b1(_nik(37_200e18, 144e18)));
        _assertBookMirrorsTraders(3);

        // everything closes at different prices and fx: an empty book is worth exactly
        // nothing, and no market keeps a residue of the conversions on the way
        vm.warp(vm.getBlockTimestamp() + 1);
        _tradeOn(SUB, NIK, CLOSE_ALL, _b1(_nik(37_500e18, 147e18)));
        _tradeOn(SUB2, NIK, CLOSE_ALL, _b1(_nik(37_600e18, 149e18)));
        _tradeOn(SUB3, UJ, CLOSE_ALL, _b1(_uj(152e18)));
        assertEq(marketRegistry.bookValue(), 0);
        assertEq(_marketState(NIK).unrealizedPnl, 0);
        assertEq(_marketState(UJ).unrealizedPnl, 0);
    }

    /// A push that carries the same mark and a new fx leaves the market's quote-currency
    /// unrealized PnL alone and moves bookValue by that PnL times the change of the fx.
    function test_pushMarks_whenOnlyTheFxMoves_shouldMoveBookValue() public {
        _fundSubAs(SUB, 20_000e6);
        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        _pushMarks(_b1(_nik(41_800e18, 150e18)));

        IMarketRegistry.MarketState memory before = _marketState(NIK);
        assertGt(before.unrealizedPnl, 0); // the long is up 1,500,000 yen: the LP owes it
        assertEq(marketRegistry.bookValue(), CashLib.toUsd(-before.unrealizedPnl, before.fx));
        assertApproxEqAbs(_book(), -10_000e18, 0.01e18);

        vm.warp(vm.getBlockTimestamp() + 1);
        _pushMarks(_b1(_nik(41_800e18, 135e18)));
        IMarketRegistry.MarketState memory afterPush = _marketState(NIK);
        assertEq(afterPush.markValue, before.markValue);
        assertEq(afterPush.unrealizedPnl, before.unrealizedPnl);
        assertEq(afterPush.fx, _fx(135e18));
        assertEq(marketRegistry.bookValue(), CashLib.toUsd(-before.unrealizedPnl, _fx(135e18)));
        assertApproxEqAbs(_book(), -11_111.11e18, 0.01e18);
    }

    /// The mark and the fx are one signed quote with one timestamp: a bundle older than the
    /// stored mark changes neither.
    function test_pushMarks_whenBundleOlderThanStored_shouldKeepMarkAndFx() public {
        _fundSubAs(SUB, 20_000e6);
        vm.warp(vm.getBlockTimestamp() + 10);
        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        IMarketRegistry.MarketState memory before = _marketState(NIK);
        int256 bookBefore = marketRegistry.bookValue();

        _pushMarks(_signQuotesAt(_p1(_nik(45_000e18, 120e18)), uint64(vm.getBlockTimestamp()) - 5));
        IMarketRegistry.MarketState memory afterPush = _marketState(NIK);
        assertEq(afterPush.markValue, before.markValue);
        assertEq(afterPush.fx, before.fx);
        assertEq(afterPush.markAt, before.markAt);
        assertEq(marketRegistry.bookValue(), bookBefore);
    }

    /// A closed market keeps reaching the LP's equity through the fx. Inside a complete round
    /// the frozen mark with a fresh fx moves the equity and what the LP can withdraw.
    function test_lpEquity_whenClosedMarketsFxMoves_shouldMoveEquityAndWithdrawable() public {
        _fundSubAs(SUB, 20_000e6);
        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        int256 lpBalance = ScaleLib.toSignedWad(am.balanceOf(am.lpAccount()));

        // the session closed 10% up; one bundle covers the four listed markets
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushMarks(_roundBundle(41_800e18, 150e18));
        assertTrue(lpEquity.currentRound().complete);
        assertApproxEqAbs(lpEquity.equity(), lpBalance - 10_000e18, 0.01e18);
        assertEq(lpEquity.withdrawable(), ScaleLib.toUnitsFloor(uint256(lpEquity.equity())));

        // the yen strengthens while the index is shut: the LP owes the long more dollars
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushMarks(_roundBundle(41_800e18, 135e18));
        assertTrue(lpEquity.currentRound().complete);
        assertApproxEqAbs(lpEquity.equity(), lpBalance - 11_111.11e18, 0.01e18);
        uint256 cap = lpEquity.withdrawable();
        assertEq(cap, ScaleLib.toUnitsFloor(uint256(lpEquity.equity())));

        // the gate holds at the new number: one unit above it is refused, the cap itself pays
        vm.startPrank(lp);
        vm.expectRevert();
        lpEquity.withdraw(cap + 1);
        lpEquity.withdraw(cap);
        vm.stopPrank();
        assertEq(token.balanceOf(lp), cap);
    }

    /// @dev One quote per listed market: the two USD markets, the Nikkei closed at `frozen` with
    ///      the live fx, and USD/JPY at that fx.
    function _roundBundle(uint192 frozen, uint256 usdjpy) internal view returns (PriceBundle memory) {
        MarketQuote[] memory p = new MarketQuote[](4);
        p[0] = _usd(MKT, MARK);
        p[1] = _usd(MKT2, MARK);
        p[2] = _closed(NIK, frozen, _fx(usdjpy));
        p[3] = _uj(usdjpy);
        return _signQuotes(p);
    }
}
