// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice The Liquidations doc's worked examples (§2.3, §2.4, §2.6-A, §2.6-B) as exact-value
///         regressions. Where the doc rounds for prose (penalty "106", post-equity "676"),
///         these tests assert the TRUE mulDiv values (105.966 / 676.034) and note the delta.
contract LiquidationExecutorSpecExamplesTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    /// §2.3 — normal liquidation, cross book, penalty 0.30%.
    function test_Spec_2_3_NormalLiquidation() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_900e18, 58_870e18), px(ETH, 2990e18));

        // pre-state: equity 800, MMR 1,005.8 (ratio 0.80), BMR ≈ 352 → LIQUIDATABLE
        // (all-open book: reserve 0, free = equity)
        MarginSnapshot memory snap = margin.state(sub, p);
        int256 eq0 = snap.equity;
        uint256 mmr0 = snap.mmrOpen;
        uint256 bmr0 = snap.bmrOpen;
        uint256 rsv0 = snap.reserve;
        assertEq(eq0, 800e18);
        assertEq(mmr0, 1_005_800_000e12);
        assertEq(bmr0, 352_030_000e12);
        assertEq(rsv0, 0);

        // keeper plan: reduce 0.6 BTC at exec 58,870 (slightly worse than mark)
        // realize: 0.6 × (58,870 − 60,000) = −678 → LP
        vm.expectEmit(address(liquidationExecutor));
        // penalty: 0.30% × 35,322 = 105.966 (doc prose: "106"); equity after: 676.034 (doc: "676")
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
        liq(sub, plan1(red(BTC, -0.6e18)), bundle(p));

        // post: collateral 2,000 − 678 − 105.966; UPnL −540; MMR 581.72 → restored (1.16)
        assertEq(am.balanceOf(sub), 1_216_034_000);
        MarginSnapshot memory snap2 = margin.state(sub, p);
        int256 eq1 = snap2.equity;
        uint256 mmr1 = snap2.mmrOpen;
        assertEq(eq1, 676_034_000e12);
        assertEq(mmr1, 581_720_000e12);
        assertEq(pm.sizeOf(sub, BTC), 0.4e18); // trader keeps 0.4 BTC + 10 ETH
        assertEq(pm.sizeOf(sub, ETH), 10e18);
        // the real cost of being liquidated: 18 exec-vs-mark slippage + 105.966 penalty
        assertEq(eq0 - eq1, 123_966_000e12); // doc: "124 of equity"
    }

    /// §2.4 — closed-market leg rides along at frozen valuation behind its reserve; only BTC
    /// is reducible. Gates run on free = equity − reserve vs the OPEN-leg thresholds.
    function test_Spec_2_4_ClosedMarketLeg() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, AAPL, 100e18, 200e18); // session closed, last close 195
        MarketQuote[] memory p = quotes2(pxE(BTC, 59_200e18, 59_170e18), pxC(AAPL, 195e18));

        // equity 700 (full frozen UPnL), reserve 292.5, free 407.5 < MMR_open 710.4 → LIQUIDATABLE
        MarginSnapshot memory snap3 = margin.state(sub, p);
        int256 eq0 = snap3.equity;
        uint256 mmr0 = snap3.mmrOpen;
        uint256 bmr0 = snap3.bmrOpen;
        uint256 rsv0 = snap3.reserve;
        assertEq(eq0, 700e18);
        assertEq(mmr0, 710_400e15); // BTC only: 1.2% × 59,200
        assertEq(bmr0, 248_640e15); // BTC only: 0.42% × 59,200 — doc: ≈248.6
        assertEq(rsv0, 292_500e15); // AAPL MMR, held aside at the bell
        assertEq(eq0 - rsv0.toInt256(), 407_500e15); // free

        // a plan touching AAPL reverts MarketClosed
        PriceBundle memory b = bundle(p);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, AAPL));
        liq(sub, plan1(red(AAPL, -50e18)), b);

        // close 0.75 BTC at 59,170: realize −622.5, penalty 133.1325 (doc prose: 133.1)
        liq(sub, plan1(red(BTC, -0.75e18)), b);
        assertEq(am.balanceOf(sub), 1_244_367_500); // doc: 1,244.4
        MarginSnapshot memory snap4 = margin.state(sub, p);
        int256 eq1 = snap4.equity;
        uint256 mmr1 = snap4.mmrOpen;
        uint256 rsv1 = snap4.reserve;
        assertEq(eq1, 544_367_500e12); // doc: 544.4 — AAPL still frozen at 195 (−500 counts)
        assertEq(rsv1, 292_500e15); // the reserve rides through untouched
        assertEq(mmr1, 177_600e15); // MMR_open = 1.2% × 0.25 × 59,200
        assertEq(eq1 - rsv1.toInt256(), 251_867_500e12); // free 251.9 ≥ 177.6 → restored (UI 1.42)
    }

    /// §2.4 variant — AAPL closed in PROFIT (frozen +1,000): the profit COUNTS (the superseded
    /// min(UPnL, 0) rule would have liquidated this book) — free 1,407.5 ≥ MMR_open 704.4 →
    /// NOT liquidatable, no surprise liquidation at the bell.
    function test_Spec_2_4_FrozenProfitVariant_NotLiquidatable() public {
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18); // mark 58,700 → −1,300
        setPos(sub, AAPL, 100e18, 200e18); // frozen at 210 → +1,000 counts
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_700e18, 58_670e18), pxC(AAPL, 210e18));
        MarginSnapshot memory snap5 = margin.state(sub, p);
        int256 eq0 = snap5.equity;
        uint256 mmr0 = snap5.mmrOpen;
        uint256 rsv0 = snap5.reserve;
        assertEq(eq0, 1700e18); // 2,000 − 1,300 + 1,000
        // reserve = AAPL MMR at its FROZEN mark (1.5% × 21,000 = 315; the doc prose reuses
        // 292.5 — an arithmetic slip, same outcome): free = 1,385 ≥ MMR_open 704.4
        assertEq(eq0 - rsv0.toInt256(), 1385e18);
        assertGe(eq0 - rsv0.toInt256(), mmr0.toInt256());

        PriceBundle memory b = bundle(p);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.NotLiquidatable.selector, int256(1385e18), uint256(704_400e15))
        );
        liq(sub, plan1(red(BTC, -0.75e18)), b);
    }

    /// §2.6-A — backstop, residual survives, no bad debt (24/7 book, fast cascade).
    function test_Spec_2_6_A_BackstopResidual() public {
        fund(sub, 1500e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        MarketQuote[] memory p = quotes2(px(BTC, 58_800e18), px(ETH, 2985e18));

        // UPnL −1,350 → equity 150 < BMR 351.4 → BACKSTOP
        MarginSnapshot memory snap6 = margin.state(sub, p);
        int256 eq0 = snap6.equity;
        uint256 bmr0 = snap6.bmrOpen;
        assertEq(eq0, 150e18);
        assertEq(bmr0, 351_435_000e12); // doc: 351.4

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.SEIZURE, 150e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), sub, 150e18);
        backstop(sub, bundle(p));

        // the trader receives nothing — the remaining 150 is the seizure
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 1500e6);
        assertEq(pm.countOf(sub), 0);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }

    /// §2.6-B — gap through zero over a weekend close (CL). During closure the 100%-closed
    /// book CANNOT be backstopped (frozen prints clear no risk); the backstop executes at
    /// reopen, under live marks, and the LP absorbs the −500 shortfall.
    function test_Spec_2_6_B_BackstopBadDebt() public {
        fund(sub, 1500e6);
        setPos(sub, CL, 200e18, 78e18);

        // during closure: frozen at 68 → equity −500, but nothing can run (NothingToBackstop)
        MarketQuote[] memory frozen = quotes1(pxC(CL, 68e18));
        int256 eqFrozen = margin.state(sub, frozen).equity;
        assertEq(eqFrozen, -500e18);
        PriceBundle memory bFrozen = bundle(frozen);
        vm.expectRevert(ILiquidationExecutor.NothingToBackstop.selector);
        backstop(sub, bFrozen);

        // Monday reopen at 68.00, live marks: equity −500 < BMR 71.4 → BACKSTOP
        MarketQuote[] memory p = quotes1(px(CL, 68e18));
        MarginSnapshot memory snap7 = margin.state(sub, p);
        int256 eq0 = snap7.equity;
        uint256 bmr0 = snap7.bmrOpen;
        assertEq(eq0, -500e18);
        assertEq(bmr0, 71_400_000e12); // 0.525% × (200 × 68)

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), sub, TransferKind.BAD_DEBT, 500e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), sub, -500e18);
        backstop(sub, bundle(p));

        // LP received the collectible 1,500; the uncovered 500 is the shortfall
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 1500e6);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }
}
