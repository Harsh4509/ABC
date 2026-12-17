// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";

/// @notice Per-leg reduce mechanics of `liquidate`: exact plans, per-leg errors, settle-then-mutate
///         order, net-settlement aggregation, split staleness, debt beyond the balance.
/// Default fixture = Liquidations §2.3: collateral 2,000; 1 BTC entry 60,000 (mark 58,900);
/// 10 ETH entry 3,000 (mark 2,990) → equity 800, MMR 1,005.8, BMR 352.03 → LIQUIDATABLE.
contract LiquidationExecutorLiquidateTest is MarginTestBase {
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(pxE(BTC, 58_900e18, 58_870e18));
        ps.push(pxE(ETH, 2990e18, 2985e18));
    }

    function test_SingleLeg_BalancesAndPosition() public {
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
        // realized −678; penalty 0.3% × 0.6 × 58,870 = 105.966
        assertEq(am.balanceOf(sub), 1_216_034_000); // 2,000 − 678 − 105.966
        assertEq(am.balanceOf(am.lpAccount()), 783_966_000); // 678 + 105.966
        (int256 size, uint256 entry) = pm.splitAdjustedPosition(sub, BTC);
        assertEq(size, 0.4e18);
        assertEq(entry, 60_000e18); // avgEntry unchanged on reduce
        assertEq(pm.sizeOf(sub, ETH), 10e18); // untouched
    }

    /// A CLOSING leg is still a live market: it gates like an open leg and reduces like one.
    function test_ClosingLeg_ReducesLikeOpen() public {
        MarketQuote[] memory p = quotes2(pxClosing(BTC, 58_900e18, 58_870e18), pxE(ETH, 2990e18, 2985e18));
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(p));
        assertEq(am.balanceOf(sub), 1_216_034_000); // same as the open-session plan
        assertEq(pm.sizeOf(sub, BTC), 0.4e18);
    }

    function test_CallOrder_OneMutationPerLeg_SettleOnceAfterLoop() public {
        // net PnL (accruals + realized) once after the loop, then the penalty; no profit leg
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.applyLoss.selector), 1);
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.chargePenalty.selector), 1);
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.applyProfit.selector), 0);
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
        assertCall(0, "pm.liquidate:1"); // settle-then-reduce happens inside the PM
        assertEq(rec.count(), 1);
    }

    function test_Events_Summary() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(),
            sub,
            800e18,
            1_005_800_000e12,
            676_034_000e12,
            581_720_000e12,
            0,
            35_322_000_000e12,
            105_966_000e12,
            true
        );
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
    }

    function test_MultiLeg() public {
        liq(sub, plan2(red(BTC, -0.5e18), red(ETH, -5e18)), bundle(ps));
        // realized: 0.5×(−1,130) + 5×(−15) = −640; penalty: 0.3%×(29,435 + 14,925) = 133.08
        assertEq(am.balanceOf(sub), 1_226_920_000); // 2,000 − 640 − 133.08
        assertEq(pm.sizeOf(sub, BTC), 0.5e18);
        assertEq(pm.sizeOf(sub, ETH), 5e18);
    }

    function test_ExactFullClose_PositionRemoved_SameBundleStillValid() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1800e6);
        setPos(s2, BTC, 1e18, 60_000e18); // equity 700 ∈ [247.38, 706.8) → liquidatable
        MarketQuote[] memory p = quotes1(pxE(BTC, 58_900e18, 58_870e18));
        liq(s2, plan1(red(BTC, -1e18)), bundle(p));
        // realized −1,130 → 670; penalty raw 176.61, caps (eqMid 670, bmr1 0) don't bind
        assertEq(pm.countOf(s2), 0);
        assertEq(am.balanceOf(s2), 493_390_000); // full flatten: eq1 = 493.39 ≥ mmr1 = 0
    }

    function test_RevertWhen_EmptyPlan() public {
        Reduction[] memory none = new Reduction[](0);
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(ILiquidationExecutor.EmptyPlan.selector);
        liq(sub, none, b);
    }

    function test_RevertWhen_ForeignPosition() public {
        // CL price present (inert for the gate) but the account holds no CL position
        MarketQuote[] memory p = quotes3(pxE(BTC, 58_900e18, 58_870e18), px(ETH, 2990e18), pxE(CL, 68e18, 68e18));
        PriceBundle memory b = bundle(p);
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.ForeignPosition.selector, CL));
        liq(sub, plan1(red(CL, -1e18)), b);
    }

    function test_RevertWhen_MissingExec() public {
        MarketQuote[] memory p = quotes2(px(BTC, 58_900e18), px(ETH, 2990e18)); // exec == 0
        PriceBundle memory b = bundle(p);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MissingExec.selector, BTC));
        liq(sub, plan1(red(BTC, -0.6e18)), b);
    }

    function test_RevertWhen_ReducingClosedLeg() public {
        // §2.4: "a plan touching AAPL would revert MarketClosed" — even if an exec sneaks in
        bytes32 s2 = openSub(alice);
        fund(s2, 2000e6);
        setPos(s2, BTC, 1e18, 60_000e18);
        setPos(s2, AAPL, 100e18, 200e18);
        MarketQuote[] memory p = quotes2(
            pxE(BTC, 59_200e18, 59_170e18),
            MarketQuote({marketId: AAPL, mark: 195e18, exec: 195e18, fx: 1e18, fillDelta: 0, session: Session.CLOSED})
        );
        PriceBundle memory b = bundle(p);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, AAPL));
        liq(s2, plan1(red(AAPL, -50e18)), b);
    }

    /// A fill on the position's own side would add to it: a liquidation only reduces.
    function test_RevertWhen_FillAddsToALong() public {
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, BTC));
        liq(sub, plan1(red(BTC, 0.6e18)), b);
    }

    function test_RevertWhen_FillAddsToAShort() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 2000e6);
        setPos(s2, BTC, -1e18, 60_000e18);
        PriceBundle memory b = bundle(quotes1(pxE(BTC, 61_500e18, 61_550e18)));
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, BTC));
        liq(s2, plan1(red(BTC, -0.5e18)), b);
    }

    /// The most negative fill has no positive counterpart: it is sized without overflow and
    /// refused as larger than the position.
    function test_RevertWhen_FillIsMostNegativeInt() public {
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.ExcessiveReduction.selector, BTC, uint256(1) << 255, uint256(1e18)
            )
        );
        liq(sub, plan1(red(BTC, type(int256).min)), b);
    }

    /// The keeper cannot resize, flip or add a leg: the fills are under the bundle signature.
    function test_RevertWhen_FillChangedAfterSigning() public {
        PriceBundle memory b = planned(bundle(ps), plan1(red(BTC, -0.3e18)));

        b.quotes[0].fillDelta = -0.6e18; // a larger leg
        vm.prank(keeper);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liquidationExecutor.liquidate(sub, b, _noCommission());

        b.quotes[0].fillDelta = -0.3e18;
        b.quotes[1].fillDelta = -5e18; // a second leg the engine never priced
        vm.prank(keeper);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liquidationExecutor.liquidate(sub, b, _noCommission());

        b.quotes[1].fillDelta = 0;
        vm.prank(keeper);
        liquidationExecutor.liquidate(sub, b, _noCommission());
        assertEq(pm.sizeOf(sub, BTC), 0.7e18);
    }

    /// An entry without a fill only prices its market: the leg is left as it was.
    function test_EntryWithoutAFill_IsPricedNotReduced() public {
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(ps));
        assertEq(pm.sizeOf(sub, BTC), 0.4e18);
        assertEq(pm.sizeOf(sub, ETH), 10e18);
    }

    function test_RevertWhen_ExcessiveReduction() public {
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.ExcessiveReduction.selector, BTC, uint256(1e18 + 1), uint256(1e18)
            )
        );
        liq(sub, plan1(red(BTC, -(1e18 + 1))), b);
    }

    /// A reverse split (S 1e18 → 0.5e18) halves current-scale units: a plan sized in the OLD
    /// basis exceeds the settled position and must revert loudly — no silent clamping.
    function test_SplitRebase_StaleOldBasisPlanReverts() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1800e6);
        setPos(s2, BTC, 1e18, 60_000e18);
        pm.setSplit(BTC, 0.5e18); // current scale: 0.5 units @ 120,000
        MarketQuote[] memory p = quotes1(pxE(BTC, 117_800e18, 117_740e18)); // = 58,900/58,870 pre-split
        PriceBundle memory b = bundle(p);
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.ExcessiveReduction.selector, BTC, uint256(1e18), uint256(0.5e18)
            )
        );
        liq(s2, plan1(red(BTC, -1e18)), b);
    }

    function test_SplitRebase_CurrentBasisPlanSucceeds() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1800e6);
        setPos(s2, BTC, 1e18, 60_000e18);
        pm.setSplit(BTC, 0.5e18);
        MarketQuote[] memory p = quotes1(pxE(BTC, 117_800e18, 117_740e18));
        liq(s2, plan1(red(BTC, -0.5e18)), bundle(p)); // full close, current basis
        // realized = 0.5 × (117,740 − 120,000) = −1,130 — identical cash to the unsplit case
        assertEq(am.balanceOf(s2), 493_390_000);
        assertEq(pm.countOf(s2), 0);
    }

    /// Loss leg + profit leg aggregate in memory → ONE net applyLoss (order-independent).
    function test_NetSettlement_MixedLegs_SingleApplyLoss() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 2000e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,500 → −1,500
        setPos(s2, ETH, 10e18, 2900e18); // mark 2,920 → +200 ⇒ equity 700 ∈ [347.9, 994)
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_500e18, 58_480e18), pxE(ETH, 2920e18, 2920e18));
        rec.clear();
        // exactly one applyLoss (net) and one chargePenalty, zero applyProfit
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.applyLoss.selector), 1);
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.chargePenalty.selector), 1);
        vm.expectCall(address(am), abi.encodeWithSelector(IAccountManager.applyProfit.selector), 0);
        liq(s2, plan2(red(ETH, -10e18), red(BTC, -0.8e18)), bundle(p));
        // net = +200 + 0.8×(−1,520) = −1,016; penalty = 0.3%×(46,784 + 29,200) = 227.952
        assertEq(am.balanceOf(s2), 756_048_000); // 2,000 − 1,016 − 227.952
        // legs run in bundle order, whatever order the plan lists them in
        assertCall(0, "pm.liquidate:1");
        assertCall(1, "pm.liquidate:2");
        assertEq(rec.count(), 2);
    }

    /// Net profit (closing the winning leg restores health) → ONE applyProfit from the LP.
    function test_NetSettlement_NetProfit_AppliesProfit() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1200e6);
        fundLP(1000e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,900 → −1,100
        setPos(s2, ETH, 10e18, 2900e18); // mark 2,990 → +900 ⇒ equity 1,000 < mmr 1,005.8
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_900e18, 58_900e18), pxE(ETH, 2990e18, 2990e18));
        liq(s2, plan1(red(ETH, -10e18)), bundle(p));
        // +900 profit in, then 89.7 penalty out (0.3% × 29,900)
        assertEq(am.balanceOf(s2), 2_010_300_000); // 1,200 + 900 − 89.7
        assertEq(am.balanceOf(am.lpAccount()), 189_700_000); // 1,000 − 900 + 89.7
    }

    /// Realized loss exceeds the ledger while a profitable leg stays open: the excess and the
    /// penalty take the balance negative, and the penalty is capped so the plan stays restored.
    function test_LossBeyondBalance_GoesNegative_PenaltyKeepsRestored() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 500e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 59,000 → −1,000
        setPos(s2, ETH, 10e18, 2900e18); // mark 2,990 → +900 ⇒ equity 400 ∈ [352.45, 1,007)
        MarketQuote[] memory p = quotes2(pxE(BTC, 59_000e18, 59_000e18), px(ETH, 2990e18));
        // raw penalty 177 (0.30% × 59,000) capped at free 400 − mmr1 299 = 101
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(nextSeq(), s2, 400e18, 1007e18, 299e18, 299e18, 0, 59_000e18, 101e18, true);
        liq(s2, plan1(red(BTC, -1e18)), bundle(p));
        // 500 − 1,000 loss − 101 penalty
        assertEq(am.balanceOf(s2), -601e6);
        assertEq(am.balanceOf(am.lpAccount()), 1101e6);
        assertEq(pm.sizeOf(s2, ETH), 10e18);
    }

    function test_ShortLeg_RealizedSign() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 2000e6);
        setPos(s2, BTC, -1e18, 60_000e18); // short; mark 61,500 → −1,500 ⇒ equity 500 ∈ [258.3, 738)
        MarketQuote[] memory p = quotes1(pxE(BTC, 61_500e18, 61_550e18));
        liq(s2, plan1(red(BTC, 0.5e18)), bundle(p)); // a short is reduced by buying
        assertEq(pm.sizeOf(s2, BTC), -0.5e18);
        // realized = −0.5 × (61,550 − 60,000) = −775, penalty 92.325: 2,000 − 775 − 92.325
        assertEq(am.balanceOf(s2), 1_132_675_000);
    }

    /// The account already owes the LP: closing the winner lifts the balance back above zero.
    function test_ProfitLegRepaysNegativeBalance() public {
        bytes32 s2 = openSub(alice);
        fundLP(10_000e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,900 → −1,100
        setPos(s2, ETH, 10e18, 2700e18); // mark 2,990 → +2,900
        vm.prank(address(liquidationExecutor));
        am.applyLoss(s2, 1000e6); // equity −1,000 + 1,800 = 800 ∈ [352.03, 1,005.8)
        MarketQuote[] memory p = quotes2(px(BTC, 58_900e18), pxE(ETH, 2990e18, 2990e18));

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.PNL, 2900e6);
        // equity after cuts 1,900 − 1,100 = 800 ≥ mmr1 706.8; penalty 0.3% × 29,900 = 89.7
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), s2, 800e18, 1_005_800_000e12, 710_300_000e12, 706_800_000e12, 0, 29_900e18, 89_700_000e12, true
        );
        liq(s2, plan1(red(ETH, -10e18)), bundle(p));

        assertEq(am.balanceOf(s2), 1_810_300_000); // −1,000 + 2,900 − 89.7
        assertEq(am.balanceOf(am.lpAccount()), 8_189_700_000); // 11,000 − 2,900 + 89.7
    }

    /// A plan that only improves the free/MMR ratio: the loss beyond the balance and the
    /// penalty take it negative, the penalty capped so the ratio still strictly improves.
    function test_ImprovedOnly_PenaltyCappedAtRatioFloor_GoesNegative() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 500e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 59,000 → −1,000
        setPos(s2, ETH, 10e18, 2900e18); // mark 2,990 → +900 ⇒ equity 400, mmr 1,007
        MarketQuote[] memory p = quotes2(pxE(BTC, 59_000e18, 58_800e18), px(ETH, 2990e18));
        // realized 0.5 × (58,800 − 60,000) = −600 vs 500: −100; equity after cuts 300 vs
        // mmr1 653. Floor ⌊400 × 653 / 1,007⌋ + 1 wei ≈ 259.3843 caps raw 88.2 at ≈ 40.6157,
        // floored to 40.61569
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), s2, 400e18, 1007e18, 259_384_310e12, 653e18, 0, 29_400e18, 40_615_690e12, false
        );
        liq(s2, plan1(red(BTC, -0.5e18)), bundle(p));

        assertEq(am.balanceOf(s2), -140_615_690); // −100 − 40.61569
        assertEq(pm.sizeOf(s2, BTC), 0.5e18);
    }

    /// A plan that flattens the book at a fill whose loss exceeds the balance would leave debt
    /// on an empty book: free −1,200 is not an improvement, so it reverts.
    function test_RevertWhen_FlattenLeavesDebt() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1800e6);
        setPos(s2, BTC, 1e18, 60_000e18); // equity 700 ∈ [247.38, 706.8)
        PriceBundle memory b = bundle(quotes1(pxE(BTC, 58_900e18, 57_000e18))); // realized −3,000
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.HealthNotImproved.selector, -1200e18, 0));
        liq(s2, plan1(red(BTC, -1e18)), b);
    }
}
