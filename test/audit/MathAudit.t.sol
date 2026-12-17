// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {stdError} from "forge-std/StdError.sol";
import {Vm} from "forge-std/Vm.sol";

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {MarginTestBase} from "../base/MarginTestBase.sol";

/// @notice DeFi-math audit harness for Margin / Executor / CashLib.
///         Spec: docs/DESIGN.md — margin requirements CEIL, trader profit FLOOR,
///         trader loss CEIL-in-magnitude, penalties FLOOR. Cash is 1e18 (PositionManager scale).
///         Every reference value is recomputed independently with OZ Math.mulDiv (512-bit).
contract MathAuditTest is MarginTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;
    using SafeCast for int256;
    using SafeCast for uint256;

    uint256 internal constant CASH_DIV = 1e18;
    /// Price ceiling for adversarial fuzz: |int128| × price / 1e18 must fit uint256/int256.
    /// (Joint maxima int128.max × uint192.max exceed uint256 in the 1e18 bridge and revert
    /// protectively in mulDiv — pinned in test_1_lib_jointMaxima_revertsProtectively.)
    uint256 internal constant MAX_AUDIT_PRICE = 1e40;

    bytes32 internal constant LIQUIDATED_SIG =
        keccak256("Liquidated(uint64,bytes32,int256,uint256,int256,uint256,uint256,uint256,uint256,bool)");
    bytes32 internal constant BACKSTOP_SIG = keccak256("BackstopLiquidated(uint64,bytes32,int256)");

    // ───────────────────────────────────────────────────────────────────────────
    // 1 · Rounding-policy conformance at adversarial magnitudes
    // ───────────────────────────────────────────────────────────────────────────

    /// 1-wei units × 1-wei price diff: profit floors to 0, loss ceils to 1 cash wei.
    function test_1_lib_oneWeiRounding() public pure {
        assertEq(CashLib.cash(1, 1), 0, "1-wei profit must floor to 0");
        assertEq(CashLib.cash(1, -1), -1, "1-wei loss must ceil to -1");
        assertEq(CashLib.cash(-1, 1), -1, "short 1-wei loss must ceil to -1");
        assertEq(CashLib.cash(-1, -1), 0, "short 1-wei profit must floor to 0");
        assertEq(CashLib.notionalUp(1, 1, 1e18), 1, "notionalUp must ceil dust to 1");
        assertEq(CashLib.notionalDown(1, 1, 1e18), 0, "notionalDown must floor dust to 0");
        assertEq(CashLib.fracUp(1, 1), 1, "fracUp must ceil dust to 1");
        assertEq(CashLib.fracDown(1, 1), 0, "fracDown must floor dust to 0");
    }

    /// Extremes: |size| = int128 max/min, price up to the audit ceiling — no overflow, exact
    /// agreement with 512-bit references, and nothing negates int128 min unsafely.
    function test_1_lib_extremeMagnitudes() public pure {
        uint256 uMax = uint256(uint128(type(int128).max));
        uint256 pMax = MAX_AUDIT_PRICE;

        // notional at the audit maxima
        assertEq(CashLib.notionalUp(uMax, pMax, 1e18), Math.mulDiv(uMax, pMax, CASH_DIV, Math.Rounding.Ceil));
        assertEq(CashLib.notionalDown(uMax, pMax, 1e18), Math.mulDiv(uMax, pMax, CASH_DIV, Math.Rounding.Floor));

        // cash at the audit maxima, both signs
        int256 diff = pMax.toInt256();
        assertEq(
            CashLib.cash(int256(type(int128).max), diff),
            Math.mulDiv(uMax, pMax, CASH_DIV, Math.Rounding.Floor).toInt256(),
            "max profit floors"
        );
        assertEq(
            CashLib.cash(int256(type(int128).max), -diff),
            -Math.mulDiv(uMax, pMax, CASH_DIV, Math.Rounding.Ceil).toInt256(),
            "max loss ceils in magnitude"
        );

        // exactly type(int128).min — widened to int256 before negation, must not panic
        uint256 minMag = uint256(1) << 127;
        assertEq(
            CashLib.cash(int256(type(int128).min), 1),
            -Math.mulDiv(minMag, 1, CASH_DIV, Math.Rounding.Ceil).toInt256(),
            "int128.min loss ceils"
        );
        assertEq(
            CashLib.cash(int256(type(int128).min), -1),
            Math.mulDiv(minMag, 1, CASH_DIV, Math.Rounding.Floor).toInt256(),
            "int128.min profit floors"
        );
        assertEq(
            CashLib.cash(int256(type(int128).min), -int256(pMax)),
            Math.mulDiv(minMag, pMax, CASH_DIV, Math.Rounding.Floor).toInt256(),
            "int128.min x audit-max price"
        );
    }

    /// Joint maxima int128.max × uint192.max: the 1e18 bridge result exceeds uint256 and the
    /// library must revert (mulDiv overflow check), never truncate silently.
    function test_1_lib_jointMaxima_revertsProtectively() public {
        uint256 uMax = uint256(uint128(type(int128).max));
        uint256 pMax = uint256(type(uint192).max);
        vm.expectRevert();
        this.extNotionalUp(uMax, pMax);
    }

    function extNotionalUp(uint256 u, uint256 p) external pure returns (uint256) {
        return CashLib.notionalUp(u, p, 1e18);
    }

    /// Margin.state with size == type(int128).min and entry near uint128 max: no negation
    /// trap, equity/imr agree with independent references, ceil chain ordered.
    function test_1_state_int128MinSize_entryNearUint128Max() public {
        uint128 entry = type(uint128).max;
        uint192 mark = 1; // maximal favourable diff for a short
        setPos(sub, BTC, type(int128).min, entry);
        fund(sub, 123e6);

        MarketQuote[] memory ps = quotes1(px(BTC, mark));
        MarginSnapshot memory snap = margin.state(sub, ps);
        int256 eq = snap.equity;
        uint256 imr = snap.imr;
        uint256 mmr = snap.mmrOpen;
        uint256 bmr = snap.bmrOpen;

        uint256 mag = uint256(1) << 127;
        // short, price collapsed => profit, floors
        int256 upnlRef = Math.mulDiv(mag, uint256(entry) - uint256(mark), CASH_DIV, Math.Rounding.Floor).toInt256();
        assertEq(eq, int256(123e18) + upnlRef, "equity ref");

        uint256 imrRef =
            Math.mulDiv(Math.mulDiv(mag, mark, CASH_DIV, Math.Rounding.Ceil), 2.4e16, WAD, Math.Rounding.Ceil);
        assertEq(imr, imrRef, "imr ref (double ceil)");
        assertLe(bmr, mmr, "bmr <= mmr");
        assertLe(mmr, imr, "mmr <= imr");
    }

    /// State-level 1-wei position vs 1-wei adverse/favourable mark move.
    function test_1_state_oneWeiPosition_oneWeiDiff() public {
        setPos(sub, BTC, 1, 1e18);
        fund(sub, 1000); // 1000 token units = 1000e12 wad of equity

        int256 eqUp = margin.state(sub, quotes1(px(BTC, 1e18 + 1))).equity;
        assertEq(eqUp, ScaleLib.toWad(1000).toInt256(), "1-wei profit floored away");

        MarginSnapshot memory snap2 = margin.state(sub, quotes1(px(BTC, 1e18 - 1)));
        int256 eqDn = snap2.equity;
        uint256 imr = snap2.imr;
        uint256 mmr = snap2.mmrOpen;
        uint256 bmr = snap2.bmrOpen;
        assertEq(eqDn, ScaleLib.toWad(1000).toInt256() - 1, "1-wei loss ceiled to 1 cash wei");
        // dust notional still produces a >= 1 wei requirement through the ceil chain
        assertEq(imr, 1, "imr ceils dust to 1");
        assertEq(mmr, 1, "mmr ceils dust to 1");
        assertEq(bmr, 1, "bmr ceils dust to 1");
    }

    /// Price near uint192 max flowing through state() on a dust position: mark - entry as
    /// int256 must be exact (small |size| keeps the bridge inside uint256).
    function test_1_state_markNearUint192Max() public {
        uint192 mark = type(uint192).max;
        setPos(sub, BTC, 3, 1); // 3-wei long from entry 1
        MarginSnapshot memory snap3 = margin.state(sub, quotes1(px(BTC, mark)));
        int256 eq = snap3.equity;
        uint256 imr = snap3.imr;
        int256 upnlRef = Math.mulDiv(3, uint256(mark) - 1, CASH_DIV, Math.Rounding.Floor).toInt256();
        assertEq(eq, upnlRef, "profit floors at extreme price");
        assertEq(imr, Math.mulDiv(Math.mulDiv(3, mark, CASH_DIV, Math.Rounding.Ceil), 2.4e16, WAD, Math.Rounding.Ceil));
    }

    // ───────────────────────────────────────────────────────────────────────────
    // 3 · Penalty math: per-leg floors vs one big leg vs exact
    // ───────────────────────────────────────────────────────────────────────────

    /// Library-level fuzz: sum of per-leg double-floored penalties never exceeds the single
    /// big-leg penalty, which never exceeds the exact floor; total under-collection is
    /// bounded by 2 wei per leg (1 from notionalDown, 1 from fracDown).
    function testFuzz_3_penaltySplit(uint256 totalUnits, uint256 exec, uint256 rate, uint8 nLegsRaw) public pure {
        totalUnits = bound(totalUnits, 1, 1e30);
        exec = bound(exec, 1, 1e24);
        rate = bound(rate, 1, 1e17);
        uint256 n = bound(uint256(nLegsRaw), 1, 64);

        uint256 sumLegs;
        uint256 per = totalUnits / n;
        uint256 rem = totalUnits - per * (n - 1);
        for (uint256 i; i < n; ++i) {
            uint256 u = i == n - 1 ? rem : per;
            sumLegs += CashLib.fracDown(CashLib.notionalDown(u, exec, 1e18), rate);
        }
        uint256 big = CashLib.fracDown(CashLib.notionalDown(totalUnits, exec, 1e18), rate);
        uint256 exact = Math.mulDiv(totalUnits * exec, rate, 1e36); // single-floor reference

        assertLe(sumLegs, big, "splitting can only reduce the penalty");
        assertLe(big, exact, "double floor <= single floor");
        assertLe(exact - sumLegs, 2 * n, "under-collection bounded by 2 wei per leg");
    }

    /// Deterministic worst case: 50 dust legs each below the floor threshold pay ZERO while
    /// the single big leg pays 49 wei — discrepancy = nLegs - 1, i.e. bounded by #legs wei.
    function test_3_penaltySplit_worstCase_dustLegs() public pure {
        uint256 rate = 3e15; // 0.30%
        uint256 exec = 1e18; // $1
        uint256 legUnits = 333; // per-leg notional = 333 cash wei -> penalty floor(0.999) = 0
        uint256 n = 50;

        uint256 sumLegs;
        for (uint256 i; i < n; ++i) {
            sumLegs += CashLib.fracDown(CashLib.notionalDown(legUnits, exec, 1e18), rate);
        }
        uint256 big = CashLib.fracDown(CashLib.notionalDown(legUnits * n, exec, 1e18), rate);

        assertEq(sumLegs, 0, "every dust leg floors to zero");
        assertEq(big, 49, "single leg pays floor(49.95) = 49 wei");
        // max observed discrepancy: nLegs - 1 wei => economically negligible (1e-18 USD/leg)
        assertEq(big - sumLegs, n - 1);
    }

    /// End-to-end: a single 0.6-unit leg is charged the library floor of its penalty exactly.
    function test_3_penalty_endToEnd() public {
        // single leg (the §2.3 fixture)
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarketQuote[] memory ps = quotes2(pxE(BTC, 58_900e18, 58_870e18), px(ETH, 2990e18));

        vm.recordLogs();
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
        uint256 penSingle = _penaltyCharged(vm.getRecordedLogs());

        // independent reference. A market has one quote in a bundle, so its reduction is one leg and
        // cannot be split to lose a wei of penalty to per-leg flooring.
        uint256 refSingle = CashLib.fracDown(CashLib.notionalDown(0.6e18, 58_870e18, 1e18), PENALTY_RATE);

        // the ledger is token units: the charge is the wad reference floored to a whole unit
        assertEq(penSingle, ScaleLib.toWad(ScaleLib.toUnitsFloor(refSingle)), "single-leg penalty == unit floor");
    }

    function _penaltyCharged(Vm.Log[] memory logs) internal pure returns (uint256) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != LIQUIDATED_SIG) continue;
            (,,,,,, uint256 penaltyTotal,) =
                abi.decode(logs[i].data, (int256, uint256, int256, uint256, uint256, uint256, uint256, bool));
            return penaltyTotal;
        }
        revert("Liquidated event not found");
    }

    // ───────────────────────────────────────────────────────────────────────────
    // 4 · The units × price → cash bridge (÷ 1e18)
    // ───────────────────────────────────────────────────────────────────────────

    /// Exact multiples pass through the bridge unrounded; fractional residues round per policy.
    function test_4_bridge_exactVsFractional() public pure {
        // exact: 2 units x $1.50 diff = $3, cash 1e18
        assertEq(CashLib.cash(2e18, 1.5e18), 3e18);
        assertEq(CashLib.cash(2e18, -1.5e18), -3e18);
        assertEq(CashLib.notionalUp(2e18, 1.5e18, 1e18), 3e18);
        assertEq(CashLib.notionalDown(2e18, 1.5e18, 1e18), 3e18);

        // fractional: 3 unit-wei x $0.50 = 1.5 cash wei
        assertEq(CashLib.cash(3, 0.5e18), 1, "profit floors 1.5 to 1");
        assertEq(CashLib.cash(3, -0.5e18), -2, "loss ceils 1.5 to 2 in magnitude");
        assertEq(CashLib.notionalUp(3, 0.5e18, 1e18), 2);
        assertEq(CashLib.notionalDown(3, 0.5e18, 1e18), 1);
    }

    /// Fuzz a realize-then-recompute cycle: realize r of s units at the same diff, keep the
    /// rest as UPnL. The rounded sum must NEVER exceed the exact rational PnL (trader can
    /// never net a rounding gain) and must sit within 2 cash wei below it.
    function testFuzz_4_bridge_realizeThenRecompute_neverTraderFavor(
        uint256 s,
        uint256 r,
        uint256 entry,
        uint256 mark,
        bool longSide
    ) public pure {
        s = bound(s, 1, 1e24);
        r = bound(r, 1, s);
        entry = bound(entry, 1, 1e30);
        mark = bound(mark, 1, 1e30);

        int256 diff = mark.toInt256() - entry.toInt256();
        int256 sSigned = longSide ? s.toInt256() : -s.toInt256();
        int256 rSigned = longSide ? r.toInt256() : -r.toInt256();
        int256 restSigned = sSigned - rSigned;

        int256 realized = CashLib.cash(rSigned, diff);
        int256 remaining = CashLib.cash(restSigned, diff);
        int256 settled = realized + remaining;

        int256 exactNumer = sSigned * diff; // 1e18-scaled exact rational PnL numerator
        assertLe(settled * int256(CASH_DIV), exactNumer, "rounding must never net in trader favor");
        assertGe(settled * int256(CASH_DIV), exactNumer - 2 * int256(CASH_DIV), "slack <= 2 cash wei");
    }

    /// End-to-end: exec 1 wei worse than the exact multiple. The trader must pay the
    /// ceil-magnitude loss (1 extra cash wei); the penalty floors on the 1-wei-lower
    /// notional. Balances must match the independent references exactly.
    function test_4_bridge_endToEnd_oneWeiOffExec() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        uint192 exec = 58_870e18 - 1;
        MarketQuote[] memory ps = quotes2(pxE(BTC, 58_900e18, exec), px(ETH, 2990e18));

        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));

        uint256 lossRef = Math.mulDiv(0.6e18, 60_000e18 - uint256(exec), CASH_DIV, Math.Rounding.Ceil);
        uint256 penRef = CashLib.fracDown(CashLib.notionalDown(0.6e18, exec, 1e18), PENALTY_RATE);
        assertEq(lossRef, 678e18 + 1, "loss ceils 1 wei over the exact 678e18");
        assertEq(penRef, 105_966e15 - 1, "penalty floors 1 wei under the exact 105.966e18");
        // ledger units: the loss ceils to a whole unit, the penalty floors to one
        uint256 lossUnits = ScaleLib.toUnitsCeil(lossRef);
        uint256 penUnits = ScaleLib.toUnitsFloor(penRef);
        assertEq(am.balanceOf(sub), int256(2000e6 - lossUnits - penUnits), "trader pays ceil loss + floor penalty");
        assertEq(am.balanceOf(am.lpAccount()), int256(lossUnits + penUnits), "conservation");
    }

    // ───────────────────────────────────────────────────────────────────────────
    // 5 · Equity linearity & threshold ceil-chain under extreme fractions
    // ───────────────────────────────────────────────────────────────────────────

    /// Fuzz the ceil chain with per-market fractions exactly 1 wei apart anywhere in
    /// (0, 1e18): BMR <= MMR <= IMR must hold, and each value must equal its independent
    /// double-ceil reference.
    function testFuzz_5_ceilChainOrdering_extremeFractions(int256 size, uint256 mark, uint256 frac) public {
        size = bound(size, type(int128).min, type(int128).max);
        vm.assume(size != 0);
        mark = bound(mark, 1, MAX_AUDIT_PRICE);
        frac = bound(frac, 3, WAD - 1);

        mr.setMarket(BTC, frac.toUint64(), (frac - 1).toUint64(), (frac - 2).toUint64(), PENALTY_RATE); // 1 wei apart
        setPos(sub, BTC, size.toInt128(), 1e18);

        MarginSnapshot memory snap4 = margin.state(sub, quotes1(px(BTC, mark.toUint192())));
        uint256 imr = snap4.imr;
        uint256 mmr = snap4.mmrOpen;
        uint256 bmr = snap4.bmrOpen;

        uint256 notion = Math.mulDiv(_absI(size), mark, CASH_DIV, Math.Rounding.Ceil);
        assertEq(imr, Math.mulDiv(notion, frac, WAD, Math.Rounding.Ceil), "imr double-ceil ref");
        assertEq(mmr, Math.mulDiv(notion, frac - 1, WAD, Math.Rounding.Ceil), "mmr double-ceil ref");
        assertEq(bmr, Math.mulDiv(notion, frac - 2, WAD, Math.Rounding.Ceil), "bmr double-ceil ref");
        assertLe(bmr, mmr, "BMR <= MMR");
        assertLe(mmr, imr, "MMR <= IMR");
    }

    /// Minimal fractions (3, 2, 1 wei): the double ceil pins IMR = MMR = BMR = 1 on any dust
    /// notional; the ladder collapses but stays consistently pinned (HEALTHY at eq == imr,
    /// BACKSTOP below — RESTRICTED/LIQUIDATABLE unreachable when thresholds coincide).
    function test_5_collapse_minimalFractions() public {
        mr.setMarket(BTC, 3, 2, 1, PENALTY_RATE);
        setPos(sub, BTC, 1, 1e18); // 1-wei position at entry == mark
        MarketQuote[] memory ps = quotes1(px(BTC, 1e18));

        MarginSnapshot memory snap5 = margin.state(sub, ps);
        uint256 imr = snap5.imr;
        uint256 mmr = snap5.mmrOpen;
        uint256 bmr = snap5.bmrOpen;
        assertEq(imr, 1);
        assertEq(mmr, 1);
        assertEq(bmr, 1);

        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.BACKSTOP), "eq 0 < bmr 1");
        fund(sub, 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.HEALTHY), "eq 1 == imr pinned HEALTHY");
    }

    /// Distinct thresholds from 1-wei-apart fractions: walk equity up through every boundary
    /// and assert the pinned classification at each (eq == threshold takes the upper state).
    function test_5_boundaryWalk_fractionsOneWeiApart() public {
        mr.setMarket(BTC, (WAD - 1).toUint64(), (WAD - 2).toUint64(), (WAD - 3).toUint64(), PENALTY_RATE);
        setPos(sub, BTC, int128(uint128(1e30)), 4e18); // entry == mark -> upnl 0
        MarketQuote[] memory ps = quotes1(px(BTC, 4e18));

        MarginSnapshot memory snap6 = margin.state(sub, ps);
        uint256 imr = snap6.imr;
        uint256 mmr = snap6.mmrOpen;
        uint256 bmr = snap6.bmrOpen;
        assertLt(bmr, mmr, "distinct");
        assertLt(mmr, imr, "distinct");

        // the ledger is token units, so the walk steps in units; these thresholds are exact
        // unit multiples, so "one unit under" and "pinned" are both reachable
        assertEq(bmr % ScaleLib.SCALE, 0, "thresholds are unit multiples");
        fund(sub, ScaleLib.toUnitsFloor(bmr) - 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.BACKSTOP), "eq = bmr - 1 unit");
        fund(sub, 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.LIQUIDATABLE), "eq = bmr pinned");
        fund(sub, ScaleLib.toUnitsFloor(mmr - bmr) - 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.LIQUIDATABLE), "eq = mmr - 1 unit");
        fund(sub, 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.RESTRICTED), "eq = mmr pinned");
        fund(sub, ScaleLib.toUnitsFloor(imr - mmr) - 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.RESTRICTED), "eq = imr - 1 unit");
        fund(sub, 1);
        assertEq(uint8(margin.classify(sub, ps)), uint8(MarginState.HEALTHY), "eq = imr pinned");
    }

    /// Equity linearity in the penalty: eq1 emitted by liquidate is DERIVED (eqMid - charged);
    /// recomputing Margin.state on the post-call book must land on exactly the same number.
    function test_5_equityLinearity_derivedEq1MatchesRecompute() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarketQuote[] memory ps = quotes2(pxE(BTC, 58_900e18, 58_870e18 - 1), px(ETH, 2990e18 + 3));

        vm.recordLogs();
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
        (int256 eq1Emitted, uint256 mmr1Emitted) = _liquidatedAfterValues(vm.getRecordedLogs());

        MarginSnapshot memory snap7 = margin.state(sub, ps);
        int256 eqRecomputed = snap7.equity;
        uint256 mmrRecomputed = snap7.mmrOpen;
        assertEq(eqRecomputed, eq1Emitted, "derived eq1 == recomputed equity (penalty is linear)");
        assertEq(mmrRecomputed, mmr1Emitted, "mmr unchanged by the pure-collateral charge");
    }

    function _liquidatedAfterValues(Vm.Log[] memory logs) internal pure returns (int256 eq1, uint256 mmr1) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != LIQUIDATED_SIG) continue;
            (,, eq1, mmr1,,,,) =
                abi.decode(logs[i].data, (int256, uint256, int256, uint256, uint256, uint256, uint256, bool));
            return (eq1, mmr1);
        }
        revert("Liquidated event not found");
    }

    /// capPenalty pinning at 1-wei distances between the arms
    /// (raw, restored MMR floor, improved ratio floor, BMR floor).
    /// Args: (raw, freeBefore, mmrBefore, freeAfterCuts, mmrAfter, bmrAfter).
    function test_5_capPenalty_armPinning() public view {
        // free −5 < mmr 0: not restored; −5×10 = −50 ≤ 0×0: not improved ⇒ 0
        assertEq(margin.capPenalty(10, 0, 10, -5, 0, 0), 0, "negative free clamps to 0");
        // free 5 ≥ mmr 3: restored, floor 3 ⇒ headroom 2 < raw 10
        assertEq(margin.capPenalty(10, 0, 10, 5, 3, 1), 2, "restored: mmr floor wins");
        // same book, raw 2 == headroom 2
        assertEq(margin.capPenalty(2, 0, 10, 5, 3, 1), 2, "raw wins at exactly headroom");
        // same book, raw 3 > headroom 2
        assertEq(margin.capPenalty(3, 0, 10, 5, 3, 1), 2, "raw 1 wei above headroom");
        // free 7 ≥ mmr 7: restored, floor 7 ⇒ headroom 0
        assertEq(margin.capPenalty(10, 0, 10, 7, 7, 1), 0, "free == mmrOpenAfter -> 0");
        // free 6 < mmr 8; 6×10 = 60 > 5×8 = 40: improved, floor ⌊40/10⌋+1 = 5 ⇒ headroom 1
        // (penalty 2 → 4×10 = 40, not > 40)
        assertEq(margin.capPenalty(10, 5, 10, 6, 8, 1), 1, "improved: ratio floor strict by 1 wei");
        // free 6 < mmr 8; 6×7 = 42 > 5×8 = 40: improved, floor ⌊40/7⌋+1 = 6 ⇒ headroom 0
        // (penalty 1 → 5×7 = 35 ≤ 40)
        assertEq(margin.capPenalty(10, 5, 7, 6, 8, 1), 0, "improved: ratio floor rounds up past free");
        // free 9 < mmr 12; 9×10 = 90 > 1×12 = 12: improved, ratio floor ⌊12/10⌋+1 = 2 < bmr 5
        // ⇒ floor 5, headroom 4
        assertEq(margin.capPenalty(10, 1, 10, 9, 12, 5), 4, "improved: bmr floor wins");
        // free 4 < mmr 8; 4×10 = 40 == 5×8 = 40: not strictly improved ⇒ 0
        assertEq(margin.capPenalty(10, 5, 10, 4, 8, 1), 0, "equal ratio is not improved -> 0");
    }

    // ───────────────────────────────────────────────────────────────────────────
    // 6 · Backstop badDebt: net aggregation vs per-leg clamping
    // ───────────────────────────────────────────────────────────────────────────

    /// Book where per-leg clamping and net aggregation DISAGREE: balance 100, leg A -150,
    /// leg B +60. Per-leg (loss first) would report 50 bad debt and need a 60 LP buffer;
    /// the net model must settle -90 with NO buffer and report ZERO bad debt.
    function test_6_backstop_netAggregation_beatsPerLegClamping() public {
        fund(sub, 100e6);
        setPos(sub, BTC, 1e18, 60_000e18); // mark 59,850 -> -150e18 exact
        setPos(sub, ETH, 10e18, 3000e18); // mark 3,006  -> +60e18 exact
        MarketQuote[] memory ps = quotes2(px(BTC, 59_850e18), px(ETH, 3006e18));

        assertEq(am.balanceOf(am.lpAccount()), 0, "no LP buffer available");

        vm.recordLogs();
        backstop(sub, bundle(ps));
        (int256 eq0, uint256 residual, int256 badDebt) = _backstopValues(vm.getRecordedLogs());

        assertEq(eq0, 10e18, "gate equity 100 - 150 + 60");
        assertEq(badDebt, 0, "net -90 covered by balance 100 -> zero bad debt");
        assertEq(residual, 10e18, "residual swept");
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 100e6, "LP: 90 loss + 10 sweep");
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }

    /// Rounding self-consistency: each leg rounds per policy (loss ceil, profit floor) and
    /// the badDebt must equal the sum of the per-leg ROUNDED values minus the balance —
    /// i.e. the implementation is consistent with its own leg rounding, no double-count.
    function test_6_backstop_badDebt_matchesPerLegRoundedSum() public {
        fund(sub, 10e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 1, 3000e18); // 1 unit-wei — its PnL lives below the cash-wei line
        // BTC: diff -(1130e18 + 1) on 1 unit -> bridges EXACTLY to -(1130e18 + 1)
        // ETH: diff +0.5e18 on 1 unit-wei -> 0.5 cash wei, profit floors to 0
        MarketQuote[] memory ps = quotes2(px(BTC, 60_000e18 - 1130e18 - 1), px(ETH, 3000e18 + 0.5e18));

        int256 legBtc = CashLib.cash(1e18, -(1130e18 + 1));
        int256 legEth = CashLib.cash(1, 0.5e18);
        assertEq(legBtc, -(1130e18 + 1), "1e18-unit legs bridge exactly");
        assertEq(legEth, 0, "sub-wei profit floors to zero");

        vm.recordLogs();
        backstop(sub, bundle(ps));
        (, uint256 residual, int256 badDebt) = _backstopValues(vm.getRecordedLogs());

        int256 net = legBtc + legEth;
        // the ledger is token units: the 1-wei-over loss ceils to a whole extra unit
        int256 chargedWad = ScaleLib.toWad(ScaleLib.toUnitsCeil(uint256(-net))).toInt256();
        assertEq(badDebt, -(chargedWad - 10e18), "badDebt == -(ceil_units(|net|) - balance)");
        assertEq(badDebt, -(1120e18 + int256(ScaleLib.SCALE)));
        assertEq(residual, 0, "everything consumed by the loss");
        assertEq(am.balanceOf(sub), 0, "the negative balance is written off");
        assertEq(am.balanceOf(am.lpAccount()), 10e6, "LP: full loss in, bad debt written off");
    }

    /// Net-profit backstop (tiny collateral under a big notional): settlement realizes the
    /// profit at mark, then sweeps balance + profit. badDebt 0; the empty LP goes negative
    /// transiently and nets positive.
    function test_6_backstop_netProfit_sweepsEverything() public {
        fund(sub, 1e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        MarketQuote[] memory ps = quotes1(px(BTC, 60_100e18)); // +100 profit, eq 101 < bmr 252.42

        MarginSnapshot memory snap8 = margin.state(sub, ps);
        int256 eq0Pre = snap8.equity;
        uint256 bmr0 = snap8.bmrOpen;
        assertEq(eq0Pre, 101e18, "profit counts but the book is still below backstop");
        assertLt(eq0Pre, bmr0.toInt256());

        vm.recordLogs();
        backstop(sub, bundle(ps));
        (int256 eq0, uint256 residual, int256 badDebt) = _backstopValues(vm.getRecordedLogs());

        assertEq(eq0, 101e18);
        assertEq(badDebt, 0);
        assertEq(residual, 101e18, "balance + realized profit all swept");
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 1e6, "LP: -100 profit paid, +101 swept");
    }

    function _backstopValues(Vm.Log[] memory logs)
        internal
        pure
        returns (int256 eq0, uint256 residual, int256 badDebt)
    {
        // the receipt carries the equity; the seizure and the write-off are ledger transfers
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            bytes32 sig = logs[i].topics[0];
            if (sig == BACKSTOP_SIG) {
                eq0 = abi.decode(logs[i].data, (int256));
                seen = true;
            } else if (sig == IAccountManager.LedgerTransfer.selector) {
                uint256 amount = ScaleLib.toWad(abi.decode(logs[i].data, (uint256)));
                uint256 kind = uint256(logs[i].topics[3]);
                if (kind == uint256(TransferKind.SEIZURE)) residual = amount;
                else if (kind == uint256(TransferKind.BAD_DEBT)) badDebt = -int256(amount);
            }
        }
        require(seen, "BackstopLiquidated event not found");
    }

    // ───────────────────────────────────────────────────────────────────────────
    // F · Findings demonstrated empirically (documented deviations, not test failures)
    // ───────────────────────────────────────────────────────────────────────────

    /// FIXED (was finding F1): the collateral read was the one unchecked int256 cast in the
    /// risk brain — a ledger balance > int256 max wrapped equity NEGATIVE, flipping a
    /// maximally-funded account to BACKSTOP (seizable). The ledger balance is now int128, so
    /// collateral in wad (balance x 1e12) fits int256 with room to spare: the largest balance
    /// values as positive equity, and a credit past it reverts at the ledger.
    function test_F1_collateralCastOverflow_RevertsInsteadOfWrapping() public {
        uint256 maxUnits = uint256(uint128(type(int128).max));
        fund(sub, maxUnits);
        setPos(sub, BTC, 1e18, 1e18);
        MarginSnapshot memory snap = margin.state(sub, quotes1(px(BTC, 1e18)));
        assertEq(snap.equity, ScaleLib.toWad(maxUnits).toInt256(), "max balance values in full");
        assertEq(uint8(snap.state), uint8(MarginState.HEALTHY), "max balance is healthy");

        address master = sub.getMaster();
        token.mint(master, 1);
        vm.prank(master);
        token.approve(address(am), 1);
        vm.prank(accountExecutor);
        am.depositWithOptionalPermit(master, master.mainOf(), 1, "");
        vm.prank(address(tradeExecutor));
        vm.expectRevert(stdError.arithmeticError);
        am.moveFor(master.mainOf(), sub, 1);
    }

    /// FINDING (informational): the implementation floors the penalty TWICE
    /// (fracDown(notionalDown(u,e), r)) where the spec pseudocode is the single expression
    /// r.units x exec x rate / 1e36. Both floor (trader-favor, policy-compliant direction),
    /// but they can differ by 1 wei — at the DEFAULT 0.3% rate: u = 3339, e = 1e17
    /// (u*e/1e18 = 333.9): double-floor charges 0, single-floor spec formula charges 1.
    function test_F2_penaltyDoubleFloor_vsSpecSingleExpression() public pure {
        uint256 u = 3339;
        uint256 e = 1e17;
        uint256 rate = 3e15; // the fixture's default 0.30%

        uint256 impl = CashLib.fracDown(CashLib.notionalDown(u, e, 1e18), rate);
        uint256 specLiteral = Math.mulDiv(u * e, rate, 1e36);

        assertEq(impl, 0, "implementation: floor(floor(333.9) * 0.003) = 0");
        assertEq(specLiteral, 1, "spec-literal single floor: floor(1.0017) = 1");
        assertEq(specLiteral - impl, 1, "1-wei divergence, always <= spec (trader favor)");
    }

    // ── util ──
    function _absI(int256 a) internal pure returns (uint256) {
        return (a < 0 ? -a : a).toUint256();
    }
}
