// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Pre/post gates: liquidatable window, backstop priority, restore requirement,
///         penalty caps, full flatten. Default fixture = Liquidations §2.3.
contract LiquidationExecutorLiquidateGatesTest is MarginTestBase {
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(pxE(BTC, 58_900e18, 58_870e18));
        ps.push(px(ETH, 2990e18));
    }

    function test_RevertWhen_Healthy() public {
        fund(sub, 2000e6); // equity 2,800 ≥ imr 2,011.6
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.NotLiquidatable.selector, int256(2800e18), uint256(1_005_800_000e12)
            )
        );
        liq(sub, plan1(red(BTC, -0.6e18)), b);
    }

    function test_RevertWhen_Restricted() public {
        fund(sub, 500e6); // equity 1,300 ∈ [mmr 1,005.8, imr 2,011.6) — close-only, NOT liquidatable
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.NotLiquidatable.selector, int256(1300e18), uint256(1_005_800_000e12)
            )
        );
        liq(sub, plan1(red(BTC, -0.6e18)), b);
    }

    function test_RevertWhen_EquityExactlyMmr() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 600e6);
        setPos(s2, BTC, 1e18, 50_000e18); // flat → eq 600 == mmr 600
        MarketQuote[] memory p = quotes1(pxE(BTC, 50_000e18, 50_000e18));
        PriceBundle memory b = bundle(p);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.NotLiquidatable.selector, int256(600e18), uint256(600e18))
        );
        liq(s2, plan1(red(BTC, -0.5e18)), b);
    }

    /// "Deposit front-run is a feature" — the rescue wins, the keeper eats one revert.
    function test_DepositFrontRun_RevertsNotLiquidatable() public {
        PriceBundle memory b = bundle(ps);
        fund(sub, 1500e6); // trader tops up before the keeper tx lands → equity 2,300
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.NotLiquidatable.selector, int256(2300e18), uint256(1_005_800_000e12)
            )
        );
        liq(sub, plan1(red(BTC, -0.6e18)), b);
    }

    function test_RevertWhen_BelowBmr_UseBackstop() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1500e6);
        setPos(s2, BTC, 1e18, 60_000e18);
        setPos(s2, ETH, 10e18, 3000e18);
        // §2.6-A marks: equity 150 < bmr 351.435 → the ONLY valid operation is the backstop
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_800e18, 58_800e18), px(ETH, 2985e18));
        PriceBundle memory b = bundle(p);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.UseBackstop.selector, int256(150e18), uint256(351_435_000e12))
        );
        liq(s2, plan1(red(BTC, -0.5e18)), b);
    }

    function test_EquityExactlyBmr_NormalPathAllowed() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 210e6);
        setPos(s2, BTC, 1e18, 50_000e18); // eq 210 == bmr 210 → LIQUIDATABLE, normal path
        MarketQuote[] memory p = quotes1(pxE(BTC, 50_000e18, 50_000e18));
        liq(s2, plan1(red(BTC, -1e18)), bundle(p));
        // full flatten: realized 0, penalty raw 150 (0.3%×50,000), caps don't bind → eq1 = 60 ≥ 0
        assertEq(am.balanceOf(s2), 60e6);
        assertEq(pm.countOf(s2), 0);
    }

    /// §2.2 decision: an undersized plan that strictly improves the free-bucket ratio
    /// EXECUTES, flagged restored = false — blocking a keeper action that reduced risk is
    /// never right. 0.1 BTC: eq1 779.339 < mmr1 935.12, but 779.339/935.12 > 800/1,005.8.
    function test_UndersizedPlan_ExecutesFlaggedNotRestored() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), sub, 800e18, 1_005_800_000e12, 779_339_000e12, 935_120_000e12, 0, 5887e18, 17_661e15, false
        );
        liq(sub, plan1(red(BTC, -0.1e18)), bundle(ps));
        MarginSnapshot memory snap = margin.state(sub, ps);
        int256 eq1 = snap.equity;
        uint256 mmr1 = snap.mmrOpen;
        assertEq(eq1, 779_339_000e12);
        assertEq(mmr1, 935_120_000e12); // still below MMR — monitoring sees restored = false
    }

    /// A plan whose fill is so bad it makes health WORSE reverts HealthNotImproved — the
    /// penalty cap zeroes the fee here and the ratio check still fails: the fee is never
    /// traded against the improvement requirement.
    function test_RevertWhen_SlippageDrag_HealthNotImproved() public {
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_900e18, 57_000e18), px(ETH, 2990e18));
        PriceBundle memory b = bundle(p);
        // 0.42 BTC at 57,000: eqMid = 2, penalty capped to 0, mmr1 = 708.944;
        // ratio 2/708.944 ≪ 800/1,005.8 → not improved
        vm.expectRevert(
            abi.encodeWithSelector(
                ILiquidationExecutor.HealthNotImproved.selector, int256(2e18), uint256(708_944_000e12)
            )
        );
        liq(sub, plan1(red(BTC, -0.42e18)), b);
    }

    /// The reserve is held aside in equity terms: free equity excludes it, and the penalty
    /// cannot push free equity below the improving plan's floor (≥ BMR_open), so equity stays
    /// above reserve + BMR_open. The cash balance may fall below the reserve. The improving
    /// plan executes flagged.
    function test_Penalty_NeverEatsTheReserve() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 700e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,900 → −1,100 (open)
        setPos(s2, AAPL, 100e18, 200e18); // frozen at 210 → +1,000, reserve 1.5%×21,000 = 315
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_900e18, 58_870e18), pxC(AAPL, 210e18));
        // eq0 = 700 − 1,100 + 1,000 = 600; free0 = 285 ∈ [bmr0 247.38, mmr0 706.8)

        // reduce 0.5 BTC: realized −565 → equity 585, free 270 vs mmr1 353.4 (improved, not
        // restored). Ratio floor ⌊285 × 353.4 / 706.8⌋ + 1 wei ≈ 142.5 > bmr1 123.69 ⇒ cap
        // ≈ 127.5 > raw 88.305 (0.30% × 29,435), so the full raw penalty is charged
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), s2, 600e18, 706_800e15, 496_695e15, 353_400e15, 315e18, 29_435e18, 88_305e15, false
        );
        liq(s2, plan1(red(BTC, -0.5e18)), bundle(p));
        assertEq(am.balanceOf(s2), 46_695_000); // 135 − 88.305
    }

    /// Cap 1 binding: penalty rate (1%) above the bmr fraction — the fee takes at most the
    /// remaining equity, so the full flatten always completes (trader gets 0, never negative).
    function test_FullFlatten_PenaltyCappedAtRemainingEquity() public {
        uint16 M5 = 5;
        mr.setMarket(M5, 2.4e16, 1.2e16, 4.2e15, 1e16); // imr 2.4%, penalty 1%
        bytes32 s2 = openSub(alice);
        fund(s2, 300e6);
        setPos(s2, M5, 1e18, 50_080e18); // mark 50,000 → equity 220 ∈ [bmr 210, mmr 600)
        MarketQuote[] memory p = quotes1(pxE(M5, 50_000e18, 50_000e18));
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(nextSeq(), s2, 220e18, 600e18, 0, 0, 0, 50_000e18, 220e18, true); // penalty capped 500 → 220
        liq(s2, plan1(red(M5, -1e18)), bundle(p));
        assertEq(am.balanceOf(s2), 0);
        assertEq(am.balanceOf(am.lpAccount()), 300e6); // 80 loss + 220 penalty
    }

    function test_PostCheckBoundary_EqualsMmr_Succeeds() public {
        // engineered so eq1 lands EXACTLY on mmr1: flat price, penalty-free, 1e18-exact numbers
        uint16 M6 = 6;
        mr.setMarket(M6, 2e16, 1e16, 3.5e15, 0); // imr 2% (mmrFrac 1%), no penalty for exactness
        bytes32 s2 = openSub(alice);
        fund(s2, 500e6);
        setPos(s2, M6, 1e18, 100_000e18); // flat → eq 500 ∈ [bmr 350, mmr 1,000)
        MarketQuote[] memory p = quotes1(pxE(M6, 100_000e18, 100_000e18));
        // reduce 0.5: imr1 = 2%×50,000 = 1,000 → mmr1 = 500 == eq1 (realized 0, penalty 0)
        liq(s2, plan1(red(M6, -0.5e18)), bundle(p));
        MarginSnapshot memory snap2 = margin.state(s2, p);
        int256 eq = snap2.equity;
        uint256 mmr = snap2.mmrOpen;
        assertEq(eq, 500e18);
        assertEq(mmr, 500e18); // eq1 == mmr1 → success (boundary inclusive)
    }
}
