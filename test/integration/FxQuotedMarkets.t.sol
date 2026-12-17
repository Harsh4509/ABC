// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IMargin, MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FxStackTestBase} from "../base/FxStackTestBase.sol";
import {Reduction} from "../helpers/BundleLib.sol";

/// @notice Markets quoted in another currency, on the full stack with real signatures. One rule
///         for every market: pnl = units × (price − entry) × fx and notional = units × price × fx,
///         fx being the USD value of one quote-currency unit signed in the bundle that prices
///         the action. The tables are the acceptance rows of the CFD PnL spec and the worked
///         example of the instrument-return spec: 100,000 USD at Nikkei 38,000, USDJPY 150.
contract FxQuotedMarketsTest is FxStackTestBase {
    struct Row {
        uint192 nikkei;
        uint256 usdjpy;
        int256 pnl; // collateral token units, for a long
    }

    /// @dev The worked example: the CFD column is the yen PnL (±1,500,000) over the exit fx.
    function _rows() internal pure returns (Row[5] memory r) {
        r[0] = Row(41_800e18, 165e18, 9090.91e6); // Nikkei +10%, yen weakens
        r[1] = Row(41_800e18, 135e18, 11_111.11e6); // Nikkei +10%, yen strengthens
        r[2] = Row(38_000e18, 165e18, 0); // Nikkei flat, yen weakens
        r[3] = Row(34_200e18, 135e18, -11_111.11e6); // Nikkei −10%, yen strengthens
        r[4] = Row(34_200e18, 165e18, -9090.91e6); // Nikkei −10%, yen weakens
    }

    function _openNikkei(bytes32 account, int256 size, int256 collateral) internal {
        _fundSubAs(account, collateral);
        _tradeOn(account, NIK, size, _b1(_nik(NIK_ENTRY, 150e18)));
    }

    function _openUsdJpy(bytes32 account, int256 size, int256 collateral) internal {
        _fundSubAs(account, collateral);
        _tradeOn(account, UJ, size, _b1(_uj(150e18)));
    }

    /// @dev Closes the whole position against `p` and returns the ledger move, after checking
    ///      the close realized the open value Margin reported at the same prices.
    function _closeAndMeasure(bytes32 account, uint16 id, MarketQuote[] memory p) internal returns (int256 realized) {
        int256 openValue = _openValue(account, p);
        int256 before = am.balanceOf(account);
        _tradeOn(account, id, CLOSE_ALL, _signQuotes(p));
        realized = am.balanceOf(account) - before;
        // the ledger is token units: a gain floors and a loss ceils by less than one unit
        assertLe(_wad(realized), openValue);
        assertGt(_wad(realized), openValue - 1e12);
    }

    /* ============================================================ */
    /* ===================== the spec tables ====================== */
    /* ============================================================ */

    function test_nikkeiLong_shouldPayTheWorkedExampleToTheCent() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);
        Row[5] memory rows = _rows();
        for (uint256 i; i < 5; ++i) {
            uint256 snapshot = vm.snapshotState();
            int256 realized = _closeAndMeasure(SUB, NIK, _p1(_nik(rows[i].nikkei, rows[i].usdjpy)));
            assertApproxEqAbs(realized, rows[i].pnl, CENT);
            assertEq(_positionSizeOn(SUB, NIK), 0);
            vm.revertToState(snapshot);
        }
    }

    function test_nikkeiShort_shouldPayTheNegativeOfTheLong() public {
        _openNikkei(SUB, -NIK_UNITS, 20_000e6);
        Row[5] memory rows = _rows();
        for (uint256 i; i < 5; ++i) {
            uint256 snapshot = vm.snapshotState();
            int256 realized = _closeAndMeasure(SUB, NIK, _p1(_nik(rows[i].nikkei, rows[i].usdjpy)));
            assertApproxEqAbs(realized, -rows[i].pnl, CENT);
            vm.revertToState(snapshot);
        }
    }

    /// With the fx unchanged the payout is the old quanto number: N × r.
    function test_nikkei_whenFxUnchanged_shouldEqualTheQuantoPayout() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);
        assertApproxEqAbs(_closeAndMeasure(SUB, NIK, _p1(_nik(41_800e18, 150e18))), 10_000e6, CENT);
    }

    function test_usdJpyLong_shouldPayTheAcceptanceRows() public {
        _openUsdJpy(SUB, UJ_UNITS, 20_000e6);
        uint256 snapshot = vm.snapshotState();
        assertApproxEqAbs(_closeAndMeasure(SUB, UJ, _p1(_uj(165e18))), 9090.91e6, CENT);
        vm.revertToState(snapshot);
        assertApproxEqAbs(_closeAndMeasure(SUB, UJ, _p1(_uj(135e18))), -11_111.11e6, CENT);
    }

    function test_usdJpyShort_shouldPayTheNegativeOfTheLong() public {
        _openUsdJpy(SUB, -UJ_UNITS, 20_000e6);
        uint256 snapshot = vm.snapshotState();
        assertApproxEqAbs(_closeAndMeasure(SUB, UJ, _p1(_uj(165e18))), -9090.91e6, CENT);
        vm.revertToState(snapshot);
        assertApproxEqAbs(_closeAndMeasure(SUB, UJ, _p1(_uj(135e18))), 11_111.11e6, CENT);
    }

    /// USD/JPY notional is the USD units at any fx: the requirement does not move with it.
    function test_usdJpy_notionalShouldStayTheUsdUnits() public {
        _openUsdJpy(SUB, UJ_UNITS, 20_000e6);
        uint256[3] memory levels = [uint256(135e18), 150e18, 165e18];
        for (uint256 i; i < 3; ++i) {
            MarginSnapshot memory s = _state(SUB, _p1(_uj(levels[i])));
            assertApproxEqRel(s.imr, 10_000e18, 1e6); // 10% of 100,000
            assertApproxEqRel(s.mmrOpen, 2000e18, 1e6);
        }
    }

    /* ============================================================ */
    /* ============ increase, reduce and flip across fx =========== */
    /* ============================================================ */

    function test_position_whenIncreasedReducedAndFlippedAcrossFx_shouldRealizeAtTheFxOfEachFill() public {
        _fundSubAs(SUB, 30_000e6);
        _tradeOn(SUB, NIK, 100e18, _b1(_nik(38_000e18, 150e18)));

        // the entry re-averages in yen; the fx of the second fill does not enter it
        _tradeOn(SUB, NIK, 100e18, _b1(_nik(40_000e18, 160e18)));
        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, NIK);
        assertEq(pos.size, 200e18);
        assertEq(pos.entryPrice, 39_000e18);

        // a reduce realizes its slice at the fx of its own bundle: 50 × 2,000 yen / 140
        int256 before = am.balanceOf(SUB);
        _tradeOn(SUB, NIK, -50e18, _b1(_nik(41_000e18, 140e18)));
        assertApproxEqAbs(am.balanceOf(SUB) - before, 714.285714e6, 2);

        // a flip closes the remaining 150 at 39,500 and 145, then opens 100 short at that price
        before = am.balanceOf(SUB);
        _tradeOn(SUB, NIK, -250e18, _b1(_nik(39_500e18, 145e18)));
        assertApproxEqAbs(am.balanceOf(SUB) - before, 517.241379e6, 2); // 150 × 500 / 145
        (pos,) = positionManager.positionOf(SUB, NIK);
        assertEq(pos.size, -100e18);
        assertEq(pos.entryPrice, 39_500e18);

        // the fresh short carries no value at its own entry, at any fx
        assertEq(_openValue(SUB, _p1(_nik(39_500e18, 120e18))), 0);
    }

    /* ============================================================ */
    /* ===================== open interest cap ==================== */
    /* ============================================================ */

    /// The cap is USD notional. Valued in yen, 394 units would be 15 million against a cap of
    /// 100,000 and nothing could ever open.
    function test_oiCap_shouldBindOnUsdNotional() public {
        marketRegistry.setOiCaps(NIK, 100_000e18, 100_000e18);
        _fundSubAs(SUB, 30_000e6);

        // 394 units × 38,000 / 150 = 99,813 USD: inside
        _tradeOn(SUB, NIK, 394e18, _b1(_nik(NIK_ENTRY, 150e18)));
        // one more unit takes the side to 100,066 USD
        assertEq(
            _tryTradeOn(SUB, NIK, 1e18, _b1(_nik(NIK_ENTRY, 150e18))), IMarketRegistry.OpenInterestCapExceeded.selector
        );

        // a stronger yen lifts the same units to 110,904 USD: no add fits, a reduce still does
        assertEq(
            _tryTradeOn(SUB, NIK, 0.1e18, _b1(_nik(NIK_ENTRY, 135e18))),
            IMarketRegistry.OpenInterestCapExceeded.selector
        );
        _tradeOn(SUB, NIK, -10e18, _b1(_nik(NIK_ENTRY, 135e18)));
        assertEq(_positionSizeOn(SUB, NIK), 384e18);
    }

    /* ============================================================ */
    /* ========================= accruals ========================= */
    /* ============================================================ */

    /// A dividend is pushed in USD per unit, converted at the ex-date fx by whoever builds the
    /// push: 300 Nikkei points at 150 are 2 USD per unit, 789.47 USD on 394.7368 units. Once
    /// booked it is USD cash: a later fx move does not touch it.
    function test_dividend_shouldSettleTheUsdAmountBookedWhateverTheFxDoesAfter() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);
        _openNikkei(SUB2, -NIK_UNITS, 20_000e6);

        _pushDividend(NIK, 2e18, -2e18);
        assertApproxEqAbs(positionManager.pendingCashflow(SUB, NIK), 789.47e18, 0.01e18);
        assertApproxEqAbs(positionManager.pendingCashflow(SUB2, NIK), -789.47e18, 0.01e18);

        // both close flat on the index with the yen at 165: only the dividend moves the ledgers
        assertApproxEqAbs(_closeAndMeasure(SUB, NIK, _p1(_nik(NIK_ENTRY, 165e18))), 789.47e6, CENT);
        assertApproxEqAbs(_closeAndMeasure(SUB2, NIK, _p1(_nik(NIK_ENTRY, 165e18))), -789.47e6, CENT);
    }

    /// The per-unit caps are fractions of the stored mark in USD: 38,000 yen at 150 is 253.33
    /// USD, so the dividend cap is 12.67 and the roll cap 2.53. An amount sized in yen by
    /// mistake is two orders of magnitude above either and is refused.
    function test_perUnitCaps_shouldBeFractionsOfTheUsdMark() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);

        IMarketRegistry.DividendUpdate[] memory div = new IMarketRegistry.DividendUpdate[](1);
        div[0] = IMarketRegistry.DividendUpdate(NIK, 300e18, -300e18); // 300 points, not converted
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, NIK));
        marketRegistry.pushDividend(div);
        div[0] = IMarketRegistry.DividendUpdate(NIK, 12.67e18, -12.67e18); // one cent over the cap
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, NIK));
        marketRegistry.pushDividend(div);
        _pushDividend(NIK, 12.66e18, -12.66e18);

        IMarketRegistry.RollUpdate[] memory roll = new IMarketRegistry.RollUpdate[](1);
        roll[0] = IMarketRegistry.RollUpdate(NIK, 380e18); // 1% of the index in yen
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, NIK));
        marketRegistry.pushRoll(roll);
        _pushRoll(NIK, 2.53e18);

        // the bound follows the stored fx: a push at 165 lowers the USD mark to 230.30
        _pushMarks(_signQuotes(_p1(_nik(NIK_ENTRY, 165e18))));
        div[0] = IMarketRegistry.DividendUpdate(NIK, 12e18, -12e18); // above 5% × 230.30 = 11.52
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, NIK));
        marketRegistry.pushDividend(div);
    }

    /// Financing is a rate on the USD value of a unit, which the operator passes as mark × fx.
    /// 5% a year on Nikkei 38,000: 13.70 USD a day at 150, 12.45 at 165.
    function test_funding_whenPushedWithTheUsdMark_shouldChargeTheSpecAmounts() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);
        int256 dailyRate = -int256(0.05e18) / 365; // negative debits longs

        _pushFunding(NIK, dailyRate, _usdPrice(NIK_ENTRY, _fx(150e18)));
        assertApproxEqAbs(positionManager.pendingCashflow(SUB, NIK), -13.7e18, 0.01e18);

        _pushFunding(NIK, dailyRate, _usdPrice(NIK_ENTRY, _fx(165e18)));
        assertApproxEqAbs(positionManager.pendingCashflow(SUB, NIK), -13.7e18 - 12.45e18, 0.01e18);

        // booked in USD: the next fx move changes the leg's price value, not what it owes
        assertApproxEqAbs(_closeAndMeasure(SUB, NIK, _p1(_nik(NIK_ENTRY, 120e18))), -26.15e6, CENT);
    }

    /// On USD/JPY a unit is one dollar: mark × fx = 1 at any rate, so the charge per unit is the
    /// rate alone.
    function test_funding_onUsdJpy_shouldNotDependOnTheFx() public {
        _openUsdJpy(SUB, UJ_UNITS, 20_000e6);
        _pushFunding(UJ, -0.0001e18, _usdPrice(150e18, _fx(150e18)));
        _pushFunding(UJ, -0.0001e18, _usdPrice(165e18, _fx(165e18)));
        // 0.01% of 100,000 USD, twice
        assertApproxEqAbs(positionManager.pendingCashflow(SUB, UJ), -20e18, 1e6);
    }

    /* ============================================================ */
    /* ======================== commissions ======================= */
    /* ============================================================ */

    /// The commission base is the USD notional of the fill: units × exec × fx at the bundle's
    /// fx. Left in yen the open below would be charged 7,500 dollars instead of 50.
    function test_commission_shouldChargeTheUsdNotionalAtTheFxOfEachFill() public {
        address treasury = makeAddr("treasury");
        _openSub(treasury);
        bytes32 treasuryMain = bytes32(uint256(uint160(treasury)) << 96);
        _fundSubAs(SUB, 20_000e6);

        // 394.7368 × 38,000 / 150 = 100,000 USD, 5 bps of it is 50
        TradeIntent memory open = _intent(NIK_UNITS);
        open.marketId = NIK;
        open.maxCommissionRate = 0.0005e18;
        _execCharging(
            _signAs(TRADER_PK, open),
            _b1(_nik(NIK_ENTRY, 150e18)),
            uint256(NIK_UNITS),
            _commissionTo(0.0005e18, treasury)
        );
        assertApproxEqAbs(am.balanceOf(treasuryMain), 50e6, 1);

        // the same units and price with the yen at 165: 90,909.09 USD, 5 bps of it is 45.45
        TradeIntent memory close = _intent(-NIK_UNITS);
        close.marketId = NIK;
        close.maxCommissionRate = 0.0005e18;
        _execCharging(
            _signAs(TRADER_PK, close),
            _b1(_nik(NIK_ENTRY, 165e18)),
            uint256(NIK_UNITS),
            _commissionTo(0.0005e18, treasury)
        );
        assertApproxEqAbs(am.balanceOf(treasuryMain), 50e6 + 45.454545e6, 1);
    }

    /// A liquidation's commission is charged on the same USD notional as its penalty.
    function test_liquidate_shouldChargeTheCommissionOnUsdNotional() public {
        address treasury = makeAddr("treasury");
        _openSub(treasury);
        _openNikkei(SUB, NIK_UNITS, 10_500e6);
        PriceBundle memory b = _b1(_nik(34_700e18, 150e18));

        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: NIK, fillDelta: -200e18});
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, _withPlan(b, plan), _commissionTo(0.0005e18, treasury));

        // 200 × 34,700 / 150 = 46,266.67 USD closed, 5 bps of it is 23.13
        assertApproxEqAbs(am.balanceOf(bytes32(uint256(uint160(treasury)) << 96)), 23.133333e6, 1);
    }

    /* ============================================================ */
    /* ======================== liquidation ======================= */
    /* ============================================================ */

    /// The penalty base is the USD notional closed: units × exec × fx. Left in yen it would be
    /// 6.94 million and the raw penalty 150 times too large.
    function test_liquidate_shouldChargeThePenaltyOnUsdNotional() public {
        _openNikkei(SUB, NIK_UNITS, 10_500e6);
        // Nikkei 34,700: −8,684 leaves 1,816 against an MMR of 2% × 91,316 = 1,826
        PriceBundle memory b = _b1(_nik(34_700e18, 150e18));
        assertEq(uint8(margin.classify(SUB, b.quotes)), uint8(MarginState.LIQUIDATABLE));

        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: NIK, fillDelta: -200e18});
        int256 before = am.balanceOf(SUB);
        vm.recordLogs();
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, _withPlan(b, plan), _noCommission());

        (uint256 notionalClosed, uint256 penalty, bool restored) = _liquidatedEvent();
        assertApproxEqAbs(notionalClosed, 46_266.67e18, 0.01e18); // 200 × 34,700 / 150
        assertApproxEqAbs(penalty, 138.8e18, 0.01e18); // 0.3% of it, inside the cap
        assertTrue(restored);
        // the ledger moved by the realized loss of the slice, 200 × −3,300 / 150, and the penalty
        assertApproxEqAbs(am.balanceOf(SUB) - before, -4400e6 - 138.8e6, CENT);
        assertEq(_positionSizeOn(SUB, NIK), NIK_UNITS - 200e18);
    }

    function _liquidatedEvent() internal view returns (uint256 notionalClosed, uint256 penalty, bool restored) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != ILiquidationExecutor.Liquidated.selector) continue;
            (,,,,, notionalClosed, penalty, restored) =
                abi.decode(logs[i].data, (int256, uint256, int256, uint256, uint256, uint256, uint256, bool));
            return (notionalClosed, penalty, restored);
        }
        revert("no Liquidated event");
    }

    /* ============================================================ */
    /* ======================= closed market ====================== */
    /* ============================================================ */

    /// @dev SUB holds the spec's Nikkei long and 5 units of the USD market at 2,000.
    function _nikkeiAndUsdBook(int256 collateral) internal {
        _fundSubAs(SUB, collateral);
        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        _tradeOn(SUB, MKT, 5e18, _b2(_usd(MKT, MARK), _nik(NIK_ENTRY, 150e18)));
    }

    function _frozen(uint192 nikkei, uint256 usdjpy) internal view returns (MarketQuote[] memory) {
        return _p2(_usd(MKT, MARK), _closed(NIK, nikkei, _fx(usdjpy)));
    }

    /// A closed leg keeps its last-close mark and takes the live fx: its value, its reserve
    /// and its closed gains all follow the yen while the index does not move.
    function test_closedLeg_shouldCarryALiveUsdValueAtAFrozenMark() public {
        _nikkeiAndUsdBook(15_000e6);
        // the index closed 2% up: 394.7368 × 760 = 300,000 yen
        MarginSnapshot memory at150 = _state(SUB, _frozen(38_760e18, 150e18));
        MarginSnapshot memory at135 = _state(SUB, _frozen(38_760e18, 135e18));

        assertApproxEqAbs(at150.equity, 15_000e18 + 2000e18, 0.01e18);
        assertApproxEqAbs(at135.equity, 15_000e18 + 2222.22e18, 0.01e18);
        assertApproxEqAbs(at150.closedGains, 2000e18, 0.01e18);
        assertApproxEqAbs(at135.closedGains, 2222.22e18, 0.01e18);
        assertApproxEqAbs(at150.reserve, 2040e18, 0.01e18); // 2% × 102,000
        assertApproxEqAbs(at135.reserve, 2266.67e18, 0.01e18); // 2% × 113,333.33
        // the open USD leg alone gates liquidations, at either fx
        assertEq(at150.mmrOpen, 200e18);
        assertEq(at135.mmrOpen, 200e18);
    }

    /// Every door refuses to fill or settle the closed leg, at any fx.
    function test_closedLeg_shouldNotTradeOrForceClose() public {
        _nikkeiAndUsdBook(15_000e6);
        PriceBundle memory b = _signQuotes(_frozen(38_760e18, 135e18));

        assertEq(_tryTradeOn(SUB, NIK, -1e18, b), IExecutorBase.MarketClosed.selector);
        assertEq(_tryTradeOn(SUB, NIK, 1e18, b), IExecutorBase.MarketClosed.selector);

        marketRegistry.setStatus(NIK, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, NIK));
        liquidationExecutor.forceClose(SUB, NIK, b, 1);
        assertEq(_positionSizeOn(SUB, NIK), NIK_UNITS);
    }

    /// A gain on the closed leg, whether from its last close or from the fx, funds no new
    /// risk and no withdrawal. The same numbers on an open session do.
    function test_closedLegGain_shouldFundNoRiskAddAndNoWithdrawal() public {
        _nikkeiAndUsdBook(11_300e6);
        // closed 2% up with the yen at 135: +2,222 of equity, all of it closed gain.
        // IMR 1,000 + 11,333; spendable = 13,522 − 2,222 − 12,333 < 0
        PriceBundle memory frozen = _signQuotes(_frozen(38_760e18, 135e18));
        assertLt(_state(SUB, frozen.quotes).spendable, 0);
        assertEq(_tryFundWith(SUB, -500e6, frozen), ITradeExecutor.InsufficientMargin.selector);
        assertEq(_tryTradeOn(SUB, MKT, 1e18, frozen), ITradeExecutor.InsufficientMargin.selector);

        // the open session at the same prices counts the gain
        PriceBundle memory live = _b2(_usd(MKT, MARK), _nik(38_760e18, 135e18));
        assertGt(_state(SUB, live.quotes).spendable, 500e18);
        assertEq(_tryFundWith(SUB, -500e6, live), bytes4(0));
    }

    /// An fx move against the closed leg takes equity down in full. The account's open leg
    /// becomes liquidatable on the yen alone; the liquidation cuts the open leg and leaves the
    /// closed leg and its reserve as they were.
    function test_closedLegFxLoss_shouldLiquidateTheOpenLegOnly() public {
        _nikkeiAndUsdBook(12_500e6);
        // the index closed 10% down: −1,500,000 yen, 13,500,000 yen of notional.
        // free = 12,500 − (1,500,000 + 2% × 13,500,000) / usdjpy
        MarketQuote[] memory at150 = _frozen(34_200e18, 150e18);
        MarketQuote[] memory at143 = _frozen(34_200e18, 143e18);
        assertEq(uint8(_state(SUB, at150).state), uint8(MarginState.RESTRICTED)); // free 700 vs MMR 200
        MarginSnapshot memory before = _state(SUB, at143);
        assertEq(uint8(before.state), uint8(MarginState.LIQUIDATABLE)); // free 122 vs MMR 200
        PriceBundle memory b = _signQuotes(at143);

        // the closed leg cannot be the one that is cut
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: NIK, fillDelta: -100e18});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, NIK));
        liquidationExecutor.liquidate(SUB, _withPlan(b, plan), _noCommission());

        // the open leg is: all 5 units at 2,000, flat PnL, penalty 0.3% × 10,000
        plan[0] = Reduction({marketId: MKT, fillDelta: -5e18});
        int256 balanceBefore = am.balanceOf(SUB);
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, _withPlan(b, plan), _noCommission());

        assertEq(am.balanceOf(SUB) - balanceBefore, -30e6);
        assertEq(_positionSizeOn(SUB, MKT), 0);
        assertEq(_positionSizeOn(SUB, NIK), NIK_UNITS);
        MarginSnapshot memory afterCut = _state(SUB, at143);
        assertEq(afterCut.reserve, before.reserve);
        assertEq(afterCut.mmrOpen, 0);
    }

    /// An account holding only closed legs can fall below its MMR and below zero on the fx
    /// alone. Nothing acts on it until the session reopens; then it settles at the new fx.
    function test_closedOnlyAccount_shouldRideThroughUntilTheReopen() public {
        _openNikkei(SUB, NIK_UNITS, 10_500e6);
        // closed 10% down with the yen at 135: −11,111 against 10,500
        PriceBundle memory frozen = _signQuotes(_p1(_closed(NIK, 34_200e18, _fx(135e18))));
        MarginSnapshot memory s = _state(SUB, frozen.quotes);
        assertLt(s.equity, 0);
        assertEq(s.mmrOpen, 0);

        assertEq(_tryTradeOn(SUB, NIK, -1e18, frozen), IExecutorBase.MarketClosed.selector);
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: NIK, fillDelta: -100e18});
        vm.startPrank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.UseBackstop.selector, s.freeEquity, 0));
        liquidationExecutor.liquidate(SUB, _withPlan(frozen, plan), _noCommission());
        vm.expectRevert(ILiquidationExecutor.NothingToBackstop.selector);
        liquidationExecutor.backstopLiquidate(SUB, frozen);
        vm.stopPrank();
        assertEq(_positionSizeOn(SUB, NIK), NIK_UNITS);

        // the session reopens at the same index and a weaker yen: the backstop closes the leg at
        // the mark and the fx of that bundle, 1,500,000 yen / 140 = 10,714 against 10,500
        PriceBundle memory reopened = _b1(_nik(34_200e18, 140e18));
        uint256 lpBefore = uint256(am.balanceOf(am.lpAccount()));
        vm.prank(keeper);
        liquidationExecutor.backstopLiquidate(SUB, reopened);
        assertEq(_positionSizeOn(SUB, NIK), 0);
        assertEq(am.balanceOf(SUB), 0);
        // the LP took the whole collateral; the 214 beyond it is bad debt
        assertEq(uint256(am.balanceOf(am.lpAccount())) - lpBefore, 10_500e6);
    }

    /// A forced close on a wound-down market settles an open leg at the mark and the fx of its
    /// own bundle, never the fx the position opened at: the worked example's first row, and
    /// exactly the open value Margin reported at that bundle.
    function test_forceClose_shouldSettleAtTheFxOfItsBundle() public {
        _openNikkei(SUB, NIK_UNITS, 20_000e6);
        marketRegistry.setStatus(NIK, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        PriceBundle memory b = _b1(_nik(41_800e18, 165e18));
        int256 openValue = _openValue(SUB, b.quotes);
        int256 before = am.balanceOf(SUB);

        vm.recordLogs();
        vm.prank(keeper);
        liquidationExecutor.forceClose(SUB, NIK, b, 0);

        int256 realized = am.balanceOf(SUB) - before;
        assertEq(_positionSizeOn(SUB, NIK), 0);
        assertApproxEqAbs(realized, 9090.91e6, CENT);
        assertLe(_wad(realized), openValue);
        assertGt(_wad(realized), openValue - 1e12);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IPositionManager.PositionUpdated.selector) continue;
            (,, uint256 price, uint256 fx,,) =
                abi.decode(logs[i].data, (int256, int128, uint256, uint256, int256, int256));
            assertEq(price, 41_800e18);
            assertEq(fx, _fx(165e18));
            seen = true;
        }
        assertTrue(seen, "PositionUpdated not emitted");
    }

    /* ============================================================ */
    /* ========================== zero fx ========================= */
    /* ============================================================ */

    function test_zeroFx_shouldRevertAtEveryDoor() public {
        // a trade into a flat market: the registry refuses the mark
        _fundSubAs(SUB, 20_000e6);
        assertEq(_tryTradeOn(SUB, NIK, 1e18, _b1(_open(NIK, NIK_ENTRY, 0))), IMarketRegistry.ZeroFx.selector);

        _tradeOn(SUB, NIK, NIK_UNITS, _b1(_nik(NIK_ENTRY, 150e18)));
        PriceBundle memory zero = _b1(_open(NIK, NIK_ENTRY, 0));
        bytes memory err = abi.encodeWithSelector(IMargin.ZeroFx.selector, NIK);

        // a trade on a held market and a withdrawal: the margin read refuses it
        assertEq(_tryTradeOn(SUB, NIK, -1e18, zero), IMargin.ZeroFx.selector);
        assertEq(_tryFundWith(SUB, -1e6, zero), IMargin.ZeroFx.selector);

        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: NIK, fillDelta: -1e18});
        vm.startPrank(keeper);
        vm.expectRevert(err);
        liquidationExecutor.liquidate(SUB, _withPlan(zero, plan), _noCommission());
        vm.expectRevert(err);
        liquidationExecutor.backstopLiquidate(SUB, zero);
        vm.expectRevert(err);
        lpEquity.pushMarks(zero);
        vm.stopPrank();

        marketRegistry.setStatus(NIK, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        vm.prank(keeper);
        vm.expectRevert(err);
        liquidationExecutor.forceClose(SUB, NIK, zero, 0);
    }
}
