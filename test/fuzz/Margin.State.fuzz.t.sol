// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {MarginTestBase} from "../base/MarginTestBase.sol";
import {RiskShapeLib} from "../helpers/RiskShapeLib.sol";

/// @notice Property tests for Margin.state / classify / withdrawable.
contract MarginStateFuzzTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    uint256 internal constant MAX_UNITS = 1e30; // ~1e12 whole units — far above any real book
    uint256 internal constant MAX_PRICE = 1e40; // ~$1e22
    uint256 internal constant MAX_ENTRY = type(uint128).max;

    /// Registers BTC with registry-valid parameters from one seed, equal-ratio shapes included.
    function _setRiskShape(uint256 riskSeed) internal returns (RiskShapeLib.Shape shape) {
        uint64 imr;
        uint64 mmrFactor;
        uint64 bmrFactor;
        (shape, imr, mmrFactor, bmrFactor) = RiskShapeLib.params(riskSeed);
        (uint64 mmr, uint64 bmr) = RiskShapeLib.fractions(imr, mmrFactor, bmrFactor);
        mr.setMarket(BTC, imr, mmr, bmr, PENALTY_RATE);
    }

    function _pos(uint256 magSeed, bool isLong, uint256 entrySeed) internal returns (int128 size, uint128 entry) {
        uint256 mag = bound(magSeed, 1, MAX_UNITS);
        entry = bound(entrySeed, 1, MAX_ENTRY).toUint128();
        size = isLong ? mag.toInt256().toInt128() : -mag.toInt256().toInt128();
        setPos(sub, BTC, size, entry);
    }

    /// BMR ≤ MMR ≤ IMR for ANY per-market fractions respecting the registry's invariant
    /// 0 < bmr ≤ mmr ≤ imr, and any book. The bounds include equality, which the fuzzer hits
    /// at the edges; testFuzz_ClassifyConsistent forces it.
    function testFuzz_ThresholdOrdering(
        uint256 imrF,
        uint256 mmrF,
        uint256 bmrF,
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed
    ) public {
        imrF = bound(imrF, 1, 1e18);
        mmrF = bound(mmrF, 1, imrF);
        bmrF = bound(bmrF, 1, mmrF);
        mr.setMarket(BTC, imrF.toUint64(), mmrF.toUint64(), bmrF.toUint64(), PENALTY_RATE);
        _pos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();

        MarginSnapshot memory snap = margin.state(sub, quotes1(px(BTC, mark)));
        uint256 imr = snap.imr;
        uint256 mmr = snap.mmrOpen;
        uint256 bmr = snap.bmrOpen;
        assertLe(bmr, mmr, "bmr > mmr");
        assertLe(mmr, imr, "mmr > imr");
    }

    /// equity is exactly linear in collateral: state(c + d) == state(c) + d.
    function testFuzz_EquityLinearInCollateral(
        uint256 c0,
        uint256 dc,
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed
    ) public {
        c0 = bound(c0, 0, 1e18);
        dc = bound(dc, 0, 1e18);
        _pos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();
        MarketQuote[] memory p = quotes1(px(BTC, mark));

        fund(sub, c0);
        MarginSnapshot memory before = margin.state(sub, p);
        fund(sub, dc);
        MarginSnapshot memory post = margin.state(sub, p);

        assertEq(post.equity, before.equity + ScaleLib.toWad(dc).toInt256(), "equity not linear in collateral");
        assertEq(post.imr, before.imr, "imr must not depend on collateral");
    }

    /// Long equity is non-decreasing in mark; short equity non-increasing (open session).
    function testFuzz_MarkMonotonicity(uint256 magSeed, bool isLong, uint256 entrySeed, uint256 mSeed1, uint256 mSeed2)
        public
    {
        fund(sub, 1);
        _pos(magSeed, isLong, entrySeed);
        uint192 mLo = bound(mSeed1, 1, MAX_PRICE).toUint192();
        uint192 mHi = bound(mSeed2, 1, MAX_PRICE).toUint192();
        if (mLo > mHi) (mLo, mHi) = (mHi, mLo);

        int256 eqLo = margin.state(sub, quotes1(px(BTC, mLo))).equity;
        int256 eqHi = margin.state(sub, quotes1(px(BTC, mHi))).equity;
        if (isLong) assertLe(eqLo, eqHi, "long equity must rise with mark");
        else assertGe(eqLo, eqHi, "short equity must fall with mark");
    }

    /// Closing a session changes NO valuation and moves the leg's exact MMR term from the
    /// open thresholds into the reserve — no account flips state at the bell (§1). Holds for
    /// every registry shape, including MMR = IMR where the whole IMR term moves.
    /// closedGains is the positive part of the leg's price gain on CLOSING and CLOSED, zero on
    /// OPEN, with the pending accrual left out whatever its sign; equity and IMR never depend
    /// on the session, and CLOSING gates exactly like OPEN.
    function testFuzz_ClosedGainsIsPositiveLegValue(
        uint256 riskSeed,
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed,
        int256 pendingSeed
    ) public {
        _setRiskShape(riskSeed);
        fund(sub, 1);
        _pos(magSeed, isLong, entrySeed);
        int256 pending = bound(pendingSeed, -1e40, 1e40);
        pm.setPending(sub, BTC, pending);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();

        MarginSnapshot memory open = margin.state(sub, quotes1(px(BTC, mark)));
        MarginSnapshot memory closing = margin.state(sub, quotes1(pxClosing(BTC, mark, 0)));
        MarginSnapshot memory closed = margin.state(sub, quotes1(pxC(BTC, mark)));

        int256 priceGain = open.equity - ScaleLib.toWad(1).toInt256() - pending;
        uint256 expected = priceGain > 0 ? priceGain.toUint256() : 0;
        assertEq(open.closedGains, 0, "open leg sets nothing aside");
        assertEq(closing.closedGains, expected, "closing gain is the positive price gain");
        assertEq(closed.closedGains, expected, "closed gain is the positive price gain");
        assertEq(closing.equity, open.equity, "equity is session-independent");
        assertEq(closed.equity, open.equity, "equity is session-independent");
        assertEq(closing.imr, open.imr, "IMR is session-independent");
        assertEq(closing.mmrOpen, open.mmrOpen, "closing gates like open");
        assertEq(closing.bmrOpen, open.bmrOpen, "closing gates like open");
        assertEq(closing.reserve, 0, "closing holds nothing aside");
    }

    function testFuzz_ClosedMovesMmrToReserve(
        uint256 riskSeed,
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed
    ) public {
        _setRiskShape(riskSeed);
        fund(sub, 1);
        _pos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();

        MarginSnapshot memory snap4 = margin.state(sub, quotes1(px(BTC, mark)));
        int256 eqOpen = snap4.equity;
        uint256 imrOpen = snap4.imr;
        uint256 mmrOpen = snap4.mmrOpen;
        uint256 rsvOpen = snap4.reserve;
        MarginSnapshot memory snap5 = margin.state(sub, quotes1(pxC(BTC, mark)));
        int256 eqClosed = snap5.equity;
        uint256 imrClosed = snap5.imr;
        uint256 mmrOpenC = snap5.mmrOpen;
        uint256 bmrOpenC = snap5.bmrOpen;
        uint256 rsvClosed = snap5.reserve;

        assertEq(eqClosed, eqOpen, "full frozen UPnL: equity is session-independent");
        assertEq(imrClosed, imrOpen, "closed legs contribute full frozen IMR");
        assertEq(rsvOpen, 0, "open book has no reserve");
        assertEq(mmrOpenC, 0, "closed leg gates nothing");
        assertEq(bmrOpenC, 0, "closed leg gates nothing");
        assertEq(rsvClosed, mmrOpen, "the SAME maintenance moves into the reserve");
    }

    /// classify() must agree with the raw state() inequalities for every registry shape, and an
    /// equal pair of ratios removes the state between them: MMR = IMR never reports RESTRICTED,
    /// BMR = MMR never reports LIQUIDATABLE.
    function testFuzz_ClassifyConsistent(
        uint256 riskSeed,
        uint256 c,
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed
    ) public {
        RiskShapeLib.Shape shape = _setRiskShape(riskSeed);
        fund(sub, bound(c, 0, 1e18));
        _pos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();
        MarketQuote[] memory p = quotes1(px(BTC, mark));

        MarginSnapshot memory snap6 = margin.state(sub, p);
        int256 eq = snap6.equity;
        uint256 imr = snap6.imr;
        uint256 mmr = snap6.mmrOpen;
        uint256 bmr = snap6.bmrOpen;
        MarginState st = margin.classify(sub, p);
        if (eq >= int256(imr)) assertEq(uint8(st), uint8(MarginState.HEALTHY));
        else if (eq >= int256(mmr)) assertEq(uint8(st), uint8(MarginState.RESTRICTED));
        else if (eq >= int256(bmr)) assertEq(uint8(st), uint8(MarginState.LIQUIDATABLE));
        else assertEq(uint8(st), uint8(MarginState.BACKSTOP));

        if (RiskShapeLib.mmrEqualsImr(shape)) {
            assertEq(mmr, imr, "MMR = IMR shape must give equal requirements");
            assertTrue(st != MarginState.RESTRICTED, "RESTRICTED with MMR = IMR");
        }
        if (RiskShapeLib.bmrEqualsMmr(shape)) {
            assertEq(bmr, mmr, "BMR = MMR shape must give equal requirements");
            assertTrue(st != MarginState.LIQUIDATABLE, "LIQUIDATABLE with BMR = MMR");
        }
    }

    /// Equal ratios collapse bands. Entry at mark makes equity exactly the collateral, which is
    /// placed anywhere from zero to 1.25 × IMR, so every band boundary is crossed: an MMR = IMR
    /// market goes from HEALTHY straight to LIQUIDATABLE or BACKSTOP, a BMR = MMR market from
    /// RESTRICTED straight to BACKSTOP.
    function testFuzz_CollapsedBands(
        uint256 riskSeed,
        uint256 unitsSeed,
        uint256 markSeed,
        uint256 equitySeed,
        bool isLong
    ) public {
        RiskShapeLib.Shape shape = _setRiskShape(riskSeed);
        uint192 mark = bound(markSeed, 1e18, 1e24).toUint192();
        uint256 units = bound(unitsSeed, 1e18, 1e24);
        setPos(sub, BTC, isLong ? units.toInt256().toInt128() : -units.toInt256().toInt128(), uint256(mark).toUint128());
        MarketQuote[] memory p = quotes1(px(BTC, mark));

        uint256 imr = margin.state(sub, p).imr;
        fund(sub, ScaleLib.toUnitsFloor(bound(equitySeed, 0, imr * 5 / 4)));
        MarginSnapshot memory snap7 = margin.state(sub, p);
        int256 eq = snap7.equity;
        uint256 mmr = snap7.mmrOpen;
        uint256 bmr = snap7.bmrOpen;
        MarginState st = margin.classify(sub, p);

        if (eq >= imr.toInt256()) assertEq(uint8(st), uint8(MarginState.HEALTHY), "above IMR");
        else if (eq >= mmr.toInt256()) assertEq(uint8(st), uint8(MarginState.RESTRICTED), "between MMR and IMR");
        else if (eq >= bmr.toInt256()) assertEq(uint8(st), uint8(MarginState.LIQUIDATABLE), "between BMR and MMR");
        else assertEq(uint8(st), uint8(MarginState.BACKSTOP), "below BMR");

        if (RiskShapeLib.mmrEqualsImr(shape)) assertTrue(st != MarginState.RESTRICTED, "RESTRICTED with MMR = IMR");
        if (RiskShapeLib.bmrEqualsMmr(shape)) {
            assertTrue(st != MarginState.LIQUIDATABLE, "LIQUIDATABLE with BMR = MMR");
        }
    }

    /// withdrawable ≤ balance, withdrawable ≤ max(0, equity − IMR).
    function testFuzz_WithdrawableBounds(uint256 c, uint256 magSeed, bool isLong, uint256 entrySeed, uint256 markSeed)
        public
    {
        uint256 collateral = bound(c, 0, 1e18);
        fund(sub, collateral);
        _pos(magSeed, isLong, entrySeed);
        uint192 mark = bound(markSeed, 1, MAX_PRICE).toUint192();
        MarketQuote[] memory p = quotes1(px(BTC, mark));

        uint256 w = margin.withdrawable(sub, p);
        MarginSnapshot memory snap8 = margin.state(sub, p);
        int256 eq = snap8.equity;
        uint256 imr = snap8.imr;
        assertLe(w, collateral, "withdrawable exceeds realized balance");
        int256 headroom = eq - imr.toInt256();
        if (headroom <= 0) assertEq(w, 0, "no headroom must mean zero withdrawable");
        else assertLe(ScaleLib.toWad(w), headroom.toUint256(), "withdrawable exceeds equity headroom");
    }
}
