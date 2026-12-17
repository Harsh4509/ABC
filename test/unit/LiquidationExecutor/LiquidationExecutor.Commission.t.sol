// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {Commission, IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {CashLib} from "src/libraries/CashLib.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";

/// @notice Commission on a partial liquidation. The penalty is capped first and goes to the
///         LP; the commission comes out of whatever headroom the penalty leaves, so it never
///         lowers the penalty and never makes a liquidation fail.
/// Default fixture = Liquidations §2.3: collateral 2,000; 1 BTC entry 60,000 (mark 58,900, exec
/// 58,870); 10 ETH entry 3,000 (mark 2,990, exec 2,985) → equity 800, MMR 1,005.8 →
/// LIQUIDATABLE. Reducing 0.6 BTC restores it: equity 676.034 against MMR 581.72 after the
/// 105.966 penalty, which leaves 94.314 of headroom.
contract LiquidationExecutorCommissionTest is MarginTestBase {
    using AccountLib for address;

    uint64 internal constant BPS = 0.0001e18;

    address internal treasury = makeAddr("treasury");
    address internal builder = makeAddr("builder");
    address internal stranger = makeAddr("stranger");
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        openSub(treasury);
        openSub(builder);
        mr.setMaxCommission(BTC, 100 * BPS); // at most BTC's 1.2% MMR
        mr.setMaxCommission(ETH, 50 * BPS);

        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(pxE(BTC, 58_900e18, 58_870e18));
        ps.push(pxE(ETH, 2990e18, 2985e18));
    }

    /* ============================================================ */
    /* ===================== What is charged ====================== */
    /* ============================================================ */

    /// 5 bps of the 35,322 liquidated fits in the 94.314 of headroom: charged in full, split
    /// 80/20, and the LP's penalty is what it is without a commission.
    function test_liquidate_whenHeadroomCoversTheCommission_shouldChargeItInFull() public {
        // the commission is reported by the ledger's COMMISSION transfer, not the liquidation event
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, treasury.mainOf(), TransferKind.COMMISSION, 14_128_800);
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, builder.mainOf(), TransferKind.COMMISSION, 3_532_200);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), sub, 800e18, 1_005_800e15, 658_373e15, 581_720e15, 0, 35_322e18, 105_966e15, true
        );
        _liq(plan1(red(BTC, -0.6e18)), _split(5 * BPS, treasury, 0.8e18, builder, 0.2e18));

        assertEq(am.balanceOf(treasury.mainOf()), 14_128_800);
        assertEq(am.balanceOf(builder.mainOf()), 3_532_200);
        assertEq(am.balanceOf(am.lpAccount()), 783_966_000, "the LP gets the loss and the full penalty");
        assertEq(am.balanceOf(sub), 1_198_373_000); // 2,000 − 678 − 105.966 − 17.661
    }

    /// At the 1% cap the commission would be 353.22, but only 94.314 of headroom is left after
    /// the penalty: that is what is charged, and the account lands exactly on its MMR, restored.
    function test_liquidate_whenCommissionExceedsTheHeadroomLeft_shouldChargeOnlyTheHeadroom() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), sub, 800e18, 1_005_800e15, 581_720e15, 581_720e15, 0, 35_322e18, 105_966e15, true
        );
        _liq(plan1(red(BTC, -0.6e18)), _to(100 * BPS, treasury));

        assertEq(am.balanceOf(treasury.mainOf()), 94_314_000);
        assertEq(am.balanceOf(am.lpAccount()), 783_966_000, "the penalty is not lowered");
    }

    /// Improved but not restored: the penalty leaves free equity at 181.695 above the
    /// ratio floor of 142.5 + 1 wei, so the commission takes at most 39.194999 and the ratio
    /// still strictly improves.
    function test_liquidate_whenImprovedNotRestored_shouldChargeOnlyDownToTheRatioFloor() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 700e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,900 → −1,100 (open)
        setPos(s2, AAPL, 100e18, 200e18); // frozen at 210 → +1,000, reserve 315
        mr.setMaxCommission(AAPL, 100 * BPS);
        MarketQuote[] memory p = quotes2(pxE(BTC, 58_900e18, 58_870e18), pxC(AAPL, 210e18));

        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.Liquidated(
            nextSeq(), s2, 600e18, 706_800e15, 457_500_001e12, 353_400e15, 315e18, 29_435e18, 88_305e15, false
        );
        _liqOf(s2, plan1(red(BTC, -0.5e18)), p, _to(100 * BPS, treasury));

        assertEq(am.balanceOf(treasury.mainOf()), 39_194_999);
    }

    /// When the penalty already takes all the headroom, the commission is zero and the
    /// liquidation completes as it would without one.
    function test_liquidate_whenThePenaltyTakesAllTheHeadroom_shouldChargeNoCommission() public {
        uint16 m5 = 5;
        mr.setMarket(m5, 2.4e16, 1.2e16, 4.2e15, 1e16); // penalty 1%
        mr.setMaxCommission(m5, 100 * BPS);
        bytes32 s2 = openSub(alice);
        fund(s2, 300e6);
        setPos(s2, m5, 1e18, 50_080e18); // equity 220 ∈ [bmr 210, mmr 600)

        vm.recordLogs();
        _liqOf(s2, plan1(red(m5, -1e18)), quotes1(pxE(m5, 50_000e18, 50_000e18)), _to(100 * BPS, treasury));

        assertEq(am.balanceOf(treasury.mainOf()), 0);
        assertEq(am.balanceOf(s2), 0);
        assertEq(am.balanceOf(am.lpAccount()), 300e6, "80 loss + 220 penalty, as without a commission");
    }

    /// The rate is held to each reduced market's cap; there is no signed maximum.
    function test_liquidate_whenRateAboveAReducedMarketsCap_shouldRevert() public {
        Reduction[] memory plan = plan2(red(BTC, -0.3e18), red(ETH, -2e18));

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, 60 * BPS, 50 * BPS));
        _liq(plan, _to(60 * BPS, treasury));

        _liq(plan, _to(50 * BPS, treasury)); // at the lower cap it goes through
    }

    function test_liquidate_whenRecipientHasNoAccount_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, stranger));
        _liq(plan1(red(BTC, -0.6e18)), _to(5 * BPS, stranger));
    }

    function test_liquidate_whenRateIsZero_shouldChargeNothingAndIgnoreTheShares() public {
        _liq(plan1(red(BTC, -0.6e18)), _to(0, stranger));

        assertEq(am.balanceOf(sub), 1_216_034_000, "as without a commission");
        assertEq(am.balanceOf(stranger.mainOf()), 0);
    }

    /* ============================================================ */
    /* ========================= Fuzz ============================= */
    /* ============================================================ */

    /// For any plan, prices and rate up to the caps: a liquidation succeeds with a commission
    /// exactly when it succeeds without one, the LP receives the same, and the trader pays
    /// the commission and nothing else, never more than the uncapped product.
    function testFuzz_liquidate_commissionShouldNeverChangeTheOutcomeOrThePenalty(
        uint256 btcSeed,
        uint256 ethSeed,
        uint256 markSeed,
        uint256 spreadSeed,
        uint256 rateSeed
    ) public {
        uint256 btcUnits = bound(btcSeed, 0.001e18, 1e18);
        uint256 ethUnits = bound(ethSeed, 0, 10e18);
        uint192 btcMark = uint192(bound(markSeed, 58_500e18, 59_300e18));
        uint192 btcExec = btcMark - uint192(bound(spreadSeed, 0, btcMark / 200)); // up to 0.5% adverse
        uint64 rate = uint64(bound(rateSeed, 0, 50 * BPS)); // the lower of the two caps
        MarketQuote[] memory p = quotes2(pxE(BTC, btcMark, btcExec), pxE(ETH, 2990e18, 2985e18));
        Reduction[] memory plan = ethUnits == 0
            ? plan1(red(BTC, -int256(btcUnits)))
            : plan2(red(BTC, -int256(btcUnits)), red(ETH, -int256(ethUnits)));
        uint256 raw = CashLib.fracDown(CashLib.notionalDown(btcUnits, btcExec, 1e18), rate)
            + CashLib.fracDown(CashLib.notionalDown(ethUnits, 2985e18, 1e18), rate);

        _assertCommissionChangesNothingElse(plan, p, rate, raw);
    }

    /// @dev Runs the plan without and then with the commission from the same state and
    ///      compares the two.
    function _assertCommissionChangesNothingElse(
        Reduction[] memory plan,
        MarketQuote[] memory p,
        uint64 rate,
        uint256 raw
    ) internal {
        uint256 snap = vm.snapshotState();
        (bool okBare, int256 lpBare, int256 subBare) = _tryLiq(plan, p, _to(0, treasury));
        vm.revertToState(snap);
        (bool okCharged, int256 lpCharged, int256 subCharged) = _tryLiq(plan, p, _to(rate, treasury));

        assertEq(okCharged, okBare, "a commission changed whether the liquidation goes through");
        if (!okBare) return;
        int256 paid = am.balanceOf(treasury.mainOf());
        assertEq(lpCharged, lpBare, "a commission changed what the LP receives");
        assertEq(subCharged, subBare - paid, "the trader paid other than the commission");
        assertLe(uint256(paid) * 1e12, raw, "charged above notional at exec times rate");
    }

    /* ============================================================ */
    /* ======================== Helpers =========================== */
    /* ============================================================ */

    function _liq(Reduction[] memory plan, Commission memory commission) internal {
        _liqOf(sub, plan, ps, commission);
    }

    function _liqOf(bytes32 account, Reduction[] memory plan, MarketQuote[] memory p, Commission memory commission)
        internal
    {
        PriceBundle memory b = bundle(p);
        vm.prank(keeper);
        liquidationExecutor.liquidate(account, planned(b, plan), commission);
    }

    function _tryLiq(Reduction[] memory plan, MarketQuote[] memory p, Commission memory commission)
        internal
        returns (bool ok, int256 lpBalance, int256 subBalance)
    {
        PriceBundle memory b = bundle(p);
        vm.prank(keeper);
        try liquidationExecutor.liquidate(sub, planned(b, plan), commission) {
            ok = true;
        } catch {}
        lpBalance = am.balanceOf(am.lpAccount());
        subBalance = am.balanceOf(sub);
    }

    function _to(uint64 rate, address recipient) internal pure returns (Commission memory commission) {
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](1);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: uint64(WAD)});
    }

    function _split(uint64 rate, address first, uint64 firstShare, address second, uint64 secondShare)
        internal
        pure
        returns (Commission memory commission)
    {
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](2);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: first, share: firstShare});
        commission.shares[1] = IAccountManager.CommissionShare({recipient: second, share: secondShare});
    }
}
