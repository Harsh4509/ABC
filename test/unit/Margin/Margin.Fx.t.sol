// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IMargin, MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";
import {CashLib} from "src/libraries/CashLib.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Margin on markets quoted in another currency. The rule, for every market:
///         pnl = units × (mark − entry) × fx and notional = units × mark × fx, with fx the
///         bundle's current USD-per-quote fx. The examples are the acceptance table of the
///         CFD PnL spec: V = 100,000 USD on USD/JPY and on the Nikkei, USDJPY 150 at entry.
contract MarginFxTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    uint16 internal constant NIK = 5; // Nikkei in JPY, imr 2%
    uint16 internal constant USDJPY = 6; // units are USD, price is JPY per USD, imr 2%

    uint256 internal constant V = 100_000e18;
    uint128 internal constant NIK_ENTRY = 38_000e18;
    // n = V × 150 / 38,000 = 394.7368… index units
    int128 internal constant NIK_UNITS = 394_736_842_105_263_157_894;
    int256 internal constant CASH = 50_000e18;
    int256 internal constant CENT = 0.01e18;

    function setUp() public override {
        super.setUp();
        addMarket(NIK, 0.02e18);
        addMarket(USDJPY, 0.02e18);
        fund(sub, 50_000e6);
    }

    /// @dev USD per one JPY at `usdjpy` yen per dollar.
    function _fx(uint256 usdjpy) internal pure returns (uint192) {
        return uint192(1e36 / usdjpy);
    }

    function _pnl(MarketQuote memory p) internal view returns (int256) {
        return margin.state(sub, quotes1(p)).equity - CASH;
    }

    /* ============================================================ */
    /* ================= acceptance table, long =================== */
    /* ============================================================ */

    function test_UsdJpyLong_150to165_shouldGain9090_91() public {
        setPos(sub, USDJPY, int128(int256(V)), 150e18);
        assertApproxEqAbs(_pnl(pxFx(USDJPY, 165e18, _fx(165e18))), 9090.91e18, uint256(CENT));
    }

    function test_UsdJpyLong_150to135_shouldLose11111_11() public {
        setPos(sub, USDJPY, int128(int256(V)), 150e18);
        assertApproxEqAbs(_pnl(pxFx(USDJPY, 135e18, _fx(135e18))), -11_111.11e18, uint256(CENT));
    }

    function test_NikkeiLong_up10pct_yenAt165_shouldGain9090_91() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        assertApproxEqAbs(_pnl(pxFx(NIK, 41_800e18, _fx(165e18))), 9090.91e18, uint256(CENT));
    }

    function test_NikkeiLong_up10pct_yenAt135_shouldGain11111_11() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        assertApproxEqAbs(_pnl(pxFx(NIK, 41_800e18, _fx(135e18))), 11_111.11e18, uint256(CENT));
    }

    function test_NikkeiLong_flat_shouldBeZeroAtAnyFx() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        assertEq(_pnl(pxFx(NIK, NIK_ENTRY, _fx(165e18))), 0);
        assertEq(_pnl(pxFx(NIK, NIK_ENTRY, _fx(135e18))), 0);
        assertEq(_pnl(pxFx(NIK, NIK_ENTRY, _fx(150e18))), 0);
    }

    /* ============================================================ */
    /* ================= acceptance table, short ================== */
    /* ============================================================ */

    function test_UsdJpyShort_shouldMirrorTheLong() public {
        setPos(sub, USDJPY, -int128(int256(V)), 150e18);
        assertApproxEqAbs(_pnl(pxFx(USDJPY, 165e18, _fx(165e18))), -9090.91e18, uint256(CENT));
        assertApproxEqAbs(_pnl(pxFx(USDJPY, 135e18, _fx(135e18))), 11_111.11e18, uint256(CENT));
    }

    function test_NikkeiShort_shouldMirrorTheLong() public {
        setPos(sub, NIK, -NIK_UNITS, NIK_ENTRY);
        assertApproxEqAbs(_pnl(pxFx(NIK, 41_800e18, _fx(165e18))), -9090.91e18, uint256(CENT));
        assertApproxEqAbs(_pnl(pxFx(NIK, 41_800e18, _fx(135e18))), -11_111.11e18, uint256(CENT));
    }

    /* ============================================================ */
    /* ========================= the rule ========================= */
    /* ============================================================ */

    /// The value is the yen PnL at the CURRENT fx. The entry fx appears nowhere: the same
    /// position gives the same number whatever USDJPY was when it opened.
    function test_Value_shouldEqualQuotePnlOverCurrentFx() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        int256 pnlJpy = CashLib.cash(NIK_UNITS, 3800e18); // 1,500,000 yen
        assertApproxEqAbs(pnlJpy, 1_500_000e18, 1e6);
        assertEq(_pnl(pxFx(NIK, 41_800e18, _fx(165e18))), CashLib.toUsd(pnlJpy, _fx(165e18)));
    }

    /// An fx move alone, with the index flat away from entry, moves the value.
    function test_FxMove_shouldRevalueAnOpenGain() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        int256 at150 = _pnl(pxFx(NIK, 41_800e18, _fx(150e18)));
        int256 at165 = _pnl(pxFx(NIK, 41_800e18, _fx(165e18)));
        assertApproxEqAbs(at150, 10_000e18, uint256(CENT));
        assertLt(at165, at150); // a weaker yen shrinks a yen gain
    }

    /// USD/JPY notional is the USD units whatever the fx: units × mark × (1 / mark).
    function test_UsdJpyNotional_shouldStayVAtAnyFx() public {
        setPos(sub, USDJPY, int128(int256(V)), 150e18);
        uint256[3] memory levels = [uint256(135e18), 150e18, 165e18];
        for (uint256 i; i < 3; ++i) {
            uint256 imr = margin.state(sub, quotes1(pxFx(USDJPY, uint192(levels[i]), _fx(levels[i])))).imr;
            assertApproxEqRel(imr, 2000e18, 1e6); // 2% of 100,000, within fx truncation
        }
    }

    /// Nikkei notional is index units × index × fx, so every threshold moves with the fx.
    function test_NikkeiThresholds_shouldBeUsdAtTheCurrentFx() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        MarginSnapshot memory at150 = margin.state(sub, quotes1(pxFx(NIK, NIK_ENTRY, _fx(150e18))));
        MarginSnapshot memory at135 = margin.state(sub, quotes1(pxFx(NIK, NIK_ENTRY, _fx(135e18))));
        assertApproxEqRel(at150.imr, 2000e18, 1e6); // 2% × 100,000
        assertApproxEqRel(at150.mmrOpen, 1000e18, 1e6);
        assertApproxEqRel(at135.imr, 2222.22e18, 1e13); // 2% × 111,111.11
        assertApproxEqRel(at135.mmrOpen, 1111.11e18, 1e13);
    }

    /// A market quoted in USD signs fx = 1e18 and is the same number as before fx existed.
    function test_UsdQuotedMarket_shouldBeUnchanged() public {
        setPos(sub, BTC, 1e18, 50_000e18);
        MarginSnapshot memory s = margin.state(sub, quotes1(px(BTC, 51_000e18)));
        assertEq(s.equity, CASH + 1000e18);
        assertEq(s.imr, 1224e18); // 2.4% × 51,000
    }

    /// Rounding stays protocol-favor through the conversion: a gain floors, a loss ceils in
    /// magnitude, a requirement ceils.
    function test_Rounding_shouldFavorTheProtocol() public {
        setPos(sub, NIK, 1, 1); // one wei of a unit at one wei of a yen
        // (3 − 1) × 1 wei / 1e18 = 2e-18 yen, floors to 0; the notional ceils to 1 wei twice
        MarginSnapshot memory gain = margin.state(sub, quotes1(pxFx(NIK, 3, 0.5e18)));
        assertEq(gain.equity, CASH);
        assertEq(gain.imr, 1);

        setPos(sub, NIK, -1, 1);
        MarginSnapshot memory loss = margin.state(sub, quotes1(pxFx(NIK, 3, 0.5e18)));
        assertEq(loss.equity, CASH - 1); // owed rounds up to one wei of USD
    }

    /* ============================================================ */
    /* ======================= closed market ====================== */
    /* ============================================================ */

    /// A closed leg keeps its frozen mark and takes the live fx: equity, the reserve and the
    /// closed gains all move with fx while nothing can trade.
    function test_ClosedLeg_shouldTrackTheFxAtAFrozenMark() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        MarginSnapshot memory at150 = margin.state(sub, quotes1(pxFxC(NIK, 41_800e18, _fx(150e18))));
        MarginSnapshot memory at135 = margin.state(sub, quotes1(pxFxC(NIK, 41_800e18, _fx(135e18))));

        assertApproxEqAbs(at150.equity - CASH, 10_000e18, uint256(CENT));
        assertApproxEqAbs(at135.equity - CASH, 11_111.11e18, uint256(CENT));
        // the whole gain is closed gain: it funds no new risk and no withdrawal
        assertEq(at150.closedGains.toInt256(), at150.equity - CASH);
        assertEq(at135.closedGains.toInt256(), at135.equity - CASH);
        // the MMR term sits in the reserve, in USD at the live fx, and gates nothing
        assertApproxEqRel(at150.reserve, 1100e18, 1e6); // 1% × 110,000
        assertApproxEqRel(at135.reserve, 1222.22e18, 1e13); // 1% × 122,222.22
        assertEq(at135.mmrOpen, 0);
        assertEq(at135.bmrOpen, 0);
        assertEq(at135.spendable, CASH - at135.imr.toInt256());
    }

    /// An fx move on a closed losing leg takes equity down in full and can push the account's
    /// open leg into liquidation, while the closed leg's MMR stays reserved.
    function test_ClosedLegFxLoss_shouldMakeTheOpenLegLiquidatable() public {
        setPos(sub, NIK, NIK_UNITS * 10, NIK_ENTRY); // 1,000,000 USD of Nikkei at 150
        setPos(sub, BTC, 1e18, 50_000e18);
        // the index closed 1,330 points down: 3,947.368 units × 1,330 = −5,250,000 yen
        uint192 frozen = 36_670e18;

        MarketQuote[] memory at150 = quotes2(px(BTC, 50_000e18), pxFxC(NIK, frozen, _fx(150e18)));
        MarketQuote[] memory at125 = quotes2(px(BTC, 50_000e18), pxFxC(NIK, frozen, _fx(125e18)));
        MarginSnapshot memory before = margin.state(sub, at150);
        MarginSnapshot memory afterMove = margin.state(sub, at125);

        assertApproxEqAbs(before.equity - CASH, -35_000e18, uint256(CENT)); // −5,250,000 / 150
        assertApproxEqAbs(afterMove.equity - CASH, -42_000e18, uint256(CENT)); // −5,250,000 / 125
        assertGt(afterMove.reserve, before.reserve);
        assertEq(uint8(before.state), uint8(MarginState.RESTRICTED));
        assertGe(uint8(afterMove.state), uint8(MarginState.LIQUIDATABLE)); // free equity went negative
        assertEq(afterMove.mmrOpen, 600e18); // only the open BTC leg gates: 1.2% × 50,000
    }

    /* ============================================================ */
    /* ========================== zero fx ========================= */
    /* ============================================================ */

    function test_RevertWhen_HeldMarketHasZeroFx() public {
        setPos(sub, NIK, NIK_UNITS, NIK_ENTRY);
        MarketQuote[] memory p = quotes1(pxFx(NIK, NIK_ENTRY, 0));
        bytes memory err = abi.encodeWithSelector(IMargin.ZeroFx.selector, NIK);
        vm.expectRevert(err);
        margin.state(sub, p);
        vm.expectRevert(err);
        margin.classify(sub, p);
        vm.expectRevert(err);
        margin.withdrawable(sub, p);
    }

    /* ============================================================ */
    /* ============================ fuzz ========================== */
    /* ============================================================ */

    function _fuzzPos(uint256 magSeed, bool isLong, uint256 entrySeed) internal returns (int128 size, uint128 entry) {
        uint256 mag = bound(magSeed, 1, 1e30);
        entry = bound(entrySeed, 1, 1e30).toUint128();
        size = isLong ? mag.toInt256().toInt128() : -mag.toInt256().toInt128();
        setPos(sub, NIK, size, entry);
    }

    /// The leg's value is the reference formula with one floor per step, both signs.
    function testFuzz_Equity_shouldMatchTheReference(
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed,
        uint256 fxSeed
    ) public {
        (int128 size, uint128 entry) = _fuzzPos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, 1e30).toUint192();
        uint192 fx = bound(fxSeed, 1e10, 1e24).toUint192();

        int256 quote = CashLib.cash(size, int256(uint256(mark)) - int256(uint256(entry)));
        int256 expected = CashLib.toUsd(quote, fx);
        MarginSnapshot memory s = margin.state(sub, quotes1(pxFx(NIK, mark, fx)));
        assertEq(s.equity - CASH, expected);

        // never better for the trader than the exact value
        uint256 diff = mark > entry ? mark - entry : entry - mark;
        uint256 exact = Math.mulDiv(Math.mulDiv(uint256(int256(size < 0 ? -size : size)), diff, 1e18), fx, 1e18);
        bool gains = (size > 0) == (mark > entry) && diff != 0;
        if (gains) assertLe(expected, exact.toInt256());
        else assertLe(expected, -exact.toInt256());
    }

    /// A long and a short of equal size never sum above zero: rounding does not pay the pair.
    /// The loser's quote-currency loss ceils by at most one wei before the conversion, so the
    /// pair is short by at most fx / 1e18 wei of USD plus one wei per conversion.
    function testFuzz_LongPlusShort_shouldNotExceedZero(
        uint256 magSeed,
        uint256 entrySeed,
        uint256 markSeed,
        uint256 fxSeed
    ) public {
        (int128 size, uint128 entry) = _fuzzPos(magSeed, true, entrySeed);
        uint192 mark = bound(markSeed, 1, 1e30).toUint192();
        uint192 fx = bound(fxSeed, 1e10, 1e24).toUint192();
        int256 long_ = margin.state(sub, quotes1(pxFx(NIK, mark, fx))).equity - CASH;
        setPos(sub, NIK, -size, entry);
        int256 short_ = margin.state(sub, quotes1(pxFx(NIK, mark, fx))).equity - CASH;
        assertLe(long_ + short_, 0);
        assertGe(long_ + short_, -(int256(uint256(fx)) / 1e18 + 2));
    }

    /// The widest signed inputs do not overflow: uint192 mark and fx, int128 size.
    function test_ExtremeInputs_shouldNotOverflowBelowTheCashRange() public {
        setPos(sub, NIK, type(int128).max, 1);
        // 1.7e38 units × 1e30 × 1e24 / 1e36 = 1.7e56 USD wei: far inside int256
        MarginSnapshot memory s = margin.state(sub, quotes1(pxFx(NIK, 1e30, 1e24)));
        assertGt(s.equity, 0);
        assertGt(s.imr, 0);
    }
}
