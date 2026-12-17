// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {MarginSnapshot, MarginState} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {Commission, ITradeExecutor, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {riskUpdate} from "../../helpers/AdminCalls.sol";

/// @notice Commissions at the trade door: the rate the keeper may charge, the amount a fill
///         pays, who is paid, and how the charge meets the margin gates. The split arithmetic
///         and the recipient list are covered in test/unit/AccountManager/AccountManager.Commission.t.sol.
/// @dev Fixture market: IMR 10%, MMR 2%, commission cap 0.1% (10 bps). MARK is 2,000, so a
///      10-unit fill is 20,000 of notional and 5 bps of it is 10.
contract TradeExecutorCommissionTest is TradeExecutorTestBase {
    using AccountLib for address;

    uint64 internal constant BPS = 0.0001e18;
    uint64 internal constant CAP = 10 * BPS;

    address internal treasury = makeAddr("treasury");
    address internal builder = makeAddr("builder");
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        // a recipient is any master with an account
        _openSub(treasury);
        _openSub(builder);
    }

    /* ============================================================ */
    /* ======================== The rate ========================== */
    /* ============================================================ */

    function test_commission_whenRateAboveTheSignersMaximum_shouldRevert() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: 5 * BPS});

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, 5 * BPS + 1, 5 * BPS));
        _fill(o, 10e18, _commissionTo(5 * BPS + 1, treasury));
    }

    function test_commission_whenRateAboveTheMarketCap_shouldRevert() public {
        _fundSub(3000e6);
        // the signer accepts anything; the market does not
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: type(uint64).max});

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, CAP + 1, CAP));
        _fill(o, 10e18, _commissionTo(CAP + 1, treasury));
    }

    function test_commission_whenRateAtBothLimits_shouldCharge() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        _fill(o, 10e18, _commissionTo(CAP, treasury));

        assertEq(_earned(treasury), 20e6, "10 bps of 20,000");
    }

    function test_commission_whenBelowTheSignersMaximum_shouldChargeTheLowerRate() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        _fill(o, 10e18, _commissionTo(2 * BPS, treasury));

        assertEq(_earned(treasury), 4e6, "the keeper may charge less than the signer accepted");
    }

    function test_commission_whenSignerAcceptsNone_shouldFillFreeAndRejectAnyCharge() public {
        _fundSub(3000e6);
        TradeIntent memory free = _intentAccepting({sizeDelta: 5e18, maxRate: 0});
        TradeIntent memory charged = _intentAccepting({sizeDelta: 5e18, maxRate: 0});

        _fill(free, 5e18, _noCommission());
        assertEq(_positionSize(), 5e18);

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, uint64(1), uint64(0)));
        _fill(charged, 5e18, _commissionTo(1, treasury));
    }

    function test_commission_whenMarketCapIsLowered_shouldBindRestingIntents() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});
        marketRegistry.setMaxCommission(MKT, 3 * BPS);

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, 5 * BPS, 3 * BPS));
        _fill(o, 10e18, _commissionTo(5 * BPS, treasury));
    }

    function test_commission_whenMaximumChangedAfterSigning_shouldBreakTheSignature() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: 2 * BPS});
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        si.intent.maxCommissionRate = CAP; // the keeper raises what the signer accepted

        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _execCharging(si, _bundle({mark: MARK, exec: MARK}), 10e18, _commissionTo(CAP, treasury));
    }

    function test_commission_whenRateIsZero_shouldChargeNothingAndIgnoreTheShares() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});
        // shares that would be rejected with a nonzero rate
        Commission memory commission = _commissionTo(0, stranger);

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, o.nonce, true, 10e18);
        _fill(o, 10e18, commission);

        assertEq(am.balanceOf(SUB), 3000e6);
        assertEq(_earned(stranger), 0);
    }

    /* ============================================================ */
    /* ======================= The amount ========================= */
    /* ============================================================ */

    function test_commission_whenOpening_shouldChargeNotionalAtExecTimesRate() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        // the commission is reported by the ledger's COMMISSION transfer, not the fill event
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(SUB, treasury.mainOf(), TransferKind.COMMISSION, 10e6);
        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, o.nonce, true, 10e18);
        _fill(o, 10e18, _commissionTo(5 * BPS, treasury));

        assertEq(am.balanceOf(SUB), 2990e6);
        assertEq(_earned(treasury), 10e6);
    }

    function test_commission_whenExecDiffersFromMark_shouldChargeOnExec() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        // filled at 2,010 against a 2,000 mark: 5 bps of 20,100
        _execCharging(
            _signAs(TRADER_PK, o), _bundle({mark: MARK, exec: 2010e18}), 10e18, _commissionTo(5 * BPS, treasury)
        );

        assertEq(_earned(treasury), 10.05e6);
    }

    function test_commission_whenShort_shouldChargeTheSameAsLong() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: -10e18, maxRate: CAP});

        _fill(o, 10e18, _commissionTo(5 * BPS, treasury));

        assertEq(_earned(treasury), 10e6);
    }

    function test_commission_whenReducingAndClosing_shouldChargeEveryFill() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        _fill(_intentAccepting({sizeDelta: -4e18, maxRate: CAP}), 4e18, _commissionTo(5 * BPS, treasury));
        assertEq(_earned(treasury), 4e6, "5 bps of 8,000");

        _fill(_intentAccepting({sizeDelta: -6e18, maxRate: CAP}), 6e18, _commissionTo(5 * BPS, treasury));
        assertEq(_earned(treasury), 10e6, "plus 5 bps of 12,000");
        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), 2990e6);
    }

    function test_commission_whenReversing_shouldChargeTheWholeDelta() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 5000e6});

        // +10 to -5 trades 15 units: 5 bps of 30,000
        _fill(_intentAccepting({sizeDelta: -15e18, maxRate: CAP}), 15e18, _commissionTo(5 * BPS, treasury));

        assertEq(_positionSize(), -5e18);
        assertEq(_earned(treasury), 15e6);
    }

    function test_commission_whenIntentFillsInParts_shouldChargeEachFillAtItsOwnRate() public {
        _fundSub(3000e6);
        TradeIntent memory o = _limitIntent({sizeDelta: 10e18, limit: MARK});
        o.maxCommissionRate = CAP;

        _fill(o, 4e18, _commissionTo(5 * BPS, treasury)); // 5 bps of 8,000
        _fill(o, 6e18, _commissionTo(2 * BPS, treasury)); // 2 bps of 12,000

        assertEq(_earned(treasury), 4e6 + 2.4e6);
        assertEq(_positionSize(), 10e18);

        // a continuation is held to the same signed maximum
        TradeIntent memory tight = _limitIntent({sizeDelta: 10e18, limit: MARK});
        tight.maxCommissionRate = 2 * BPS;
        _fill(tight, 4e18, _commissionTo(2 * BPS, treasury));
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.CommissionTooHigh.selector, 3 * BPS, 2 * BPS));
        _fill(tight, 6e18, _commissionTo(3 * BPS, treasury));
    }

    function test_commission_whenAmountIsBelowOneTokenUnit_shouldRoundDownToNothing() public {
        _fundSub(3000e6);
        // 0.001 units at 2,000 is 2 of notional; 1 bps of it is 0.0002, 200 token units
        _fill(_intentAccepting({sizeDelta: 0.001e18, maxRate: CAP}), 0.001e18, _commissionTo(BPS, treasury));
        assertEq(_earned(treasury), 200);

        // a rate of 1 wei on the same fill is far below one token unit
        _fill(_intentAccepting({sizeDelta: 0.001e18, maxRate: CAP}), 0.001e18, _commissionTo(1, treasury));
        assertEq(_earned(treasury), 200, "rounded down, never up");
    }

    /* ============================================================ */
    /* ======================== The split ========================= */
    /* ============================================================ */

    /// Ostium 5 bps plus a builder 1 bps on 100,000 of notional: 60, split 50 and 10. Both
    /// parts round down, and the one unit of dust stays with the trader.
    function test_commission_whenBuilderChargesOnTop_shouldPayOstiumAndTheBuilder() public {
        _fundSub(20_000e6);
        Commission memory commission;
        commission.rate = 6 * BPS;
        commission.shares = new IAccountManager.CommissionShare[](2);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: builder, share: 166_666_666_666_666_666});
        commission.shares[1] = IAccountManager.CommissionShare({recipient: treasury, share: 833_333_333_333_333_334});

        _fill(_intentAccepting({sizeDelta: 50e18, maxRate: 6 * BPS}), 50e18, commission);

        assertEq(_earned(builder), 9_999_999, "a sixth of 60, rounded down");
        assertEq(_earned(treasury), 50_000_000, "five sixths of 60, rounded down");
        assertEq(am.balanceOf(SUB), 20_000e6 - 60e6 + 1, "the trader keeps the dust");
    }

    function test_commission_whenPartnerTakesItAll_shouldPayOnlyThePartner() public {
        _fundSub(3000e6);

        _fill(_intentAccepting({sizeDelta: 10e18, maxRate: CAP}), 10e18, _commissionTo(5 * BPS, builder));

        assertEq(_earned(builder), 10e6);
        assertEq(_earned(treasury), 0);
    }

    /// The LP is never a commission recipient: naming it refuses the whole fill.
    function test_commission_whenLPIsNamed_shouldRevertTheWholeFill() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, lp));
        _fill(o, 10e18, _commissionSplit(5 * BPS, treasury, 0.8e18, lp, 0.2e18));

        assertEq(_positionSize(), 0);
    }

    /// On a losing close the LP takes the realized loss as the trader's counterparty and
    /// nothing else; the commission goes to its recipients.
    function test_commission_whenCloseLosesToTheLP_shouldPayTheLPOnlyTheLoss() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        int256 lpBefore = am.balanceOf(am.lpAccount());

        // closing at 1,990 realizes -100 and pays 5 bps of 19,900: 9.95, split evenly
        TradeIntent memory close = _intentAccepting({sizeDelta: -10e18, maxRate: CAP});
        _execCharging(
            _signAs(TRADER_PK, close),
            _bundle({mark: 1990e18, exec: 1990e18}),
            10e18,
            _commissionSplit(5 * BPS, treasury, 0.5e18, builder, 0.5e18)
        );

        assertEq(am.balanceOf(am.lpAccount()) - lpBefore, 100e6, "the LP gets the loss, no commission");
        assertEq(_earned(treasury), 4.975e6);
        assertEq(_earned(builder), 4.975e6);
        assertEq(am.balanceOf(SUB), 3000e6 - 100e6 - 9.95e6);
    }

    function test_commission_whenRecipientHasNoAccount_shouldRevertTheWholeFill() public {
        _fundSub(3000e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, stranger));
        _fill(o, 10e18, _commissionTo(5 * BPS, stranger));

        assertEq(_positionSize(), 0, "no position without a valid commission");
        assertEq(_earned(stranger), 0);
    }

    function test_commission_shouldConserveTheLedger() public {
        _fundSub(3000e6);
        int256 totalBefore = _ledgerTotal();

        _fill(_intentAccepting({sizeDelta: 10e18, maxRate: CAP}), 10e18, _commissionTo(5 * BPS, treasury));
        _fill(_intentAccepting({sizeDelta: -10e18, maxRate: CAP}), 10e18, _commissionTo(5 * BPS, builder));

        assertEq(_ledgerTotal(), totalBefore);
        assertEq(token.balanceOf(address(am)), am.totalDeposits());
    }

    /* ============================================================ */
    /* ==================== The margin gates ====================== */
    /* ============================================================ */

    function test_commission_whenRiskAddIsCoveredOnlyBeforeTheCharge_shouldRevert() public {
        // 10 units need 2,000 of IMR: 2,005 covers it free of charge, not net of a 10 commission
        _fundSub(2005e6);
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: CAP});

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _fill(o, 10e18, _commissionTo(5 * BPS, treasury));

        _fill(o, 10e18, _noCommission());
        assertEq(_positionSize(), 10e18);
    }

    function test_commission_whenRiskAddIsCoveredNetOfTheCharge_shouldExecute() public {
        _fundSub(2010e6);

        _fill(_intentAccepting({sizeDelta: 10e18, maxRate: CAP}), 10e18, _commissionTo(5 * BPS, treasury));

        assertEq(am.balanceOf(SUB), 2000e6, "exactly the IMR is left");
    }

    /// The avoidance a clamped charge would allow: withdraw every unit of cash against an
    /// unrealized gain, then trade other markets with nothing to collect from. The commission
    /// is debited in full instead, and the gain covers it.
    function test_commission_whenAccountHoldsNoCash_shouldStillBeChargedInFull() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _fundAt(SUB, -3000e6, 2400e18); // +4,000 unrealized carries the 2,400 IMR
        assertEq(am.balanceOf(SUB), 0);

        TradeIntent memory o = _intentAccepting({sizeDelta: 1e18, maxRate: CAP});
        o.marketId = MKT2;
        _execCharging(
            _signAs(TRADER_PK, o),
            _bundle2({markA: 2400e18, execA: 0, markB: MARK, execB: MARK}),
            1e18,
            _commissionTo(5 * BPS, treasury)
        );

        assertEq(_earned(treasury), 1e6, "5 bps of 2,000, paid in full");
        assertEq(am.balanceOf(SUB), -1e6, "owed out of the unrealized gain");
    }

    function test_commission_whenCloseRealizesAGain_shouldBePaidFromIt() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _fundAt(SUB, -3000e6, 2400e18);

        // closing at 2,400 realizes +4,000, then pays 5 bps of 24,000
        TradeIntent memory close = _intentAccepting({sizeDelta: -10e18, maxRate: CAP});
        _execCharging(
            _signAs(TRADER_PK, close), _bundle({mark: 2400e18, exec: 2400e18}), 10e18, _commissionTo(5 * BPS, treasury)
        );

        assertEq(am.balanceOf(SUB), 4000e6 - 12e6);
        assertEq(_earned(treasury), 12e6);
    }

    /// A commission never leaves a flat subaccount in debt: a close that could not pay it out
    /// of what the position realizes is refused, like a close that realizes too large a loss.
    function test_commission_whenLastLegCloseCouldNotPayIt_shouldRevert() public {
        _setMmrAndCapToMaxCommission();
        _openFundedAs({account: SUB, size: 10e18, collateral: 2000e6});

        // filled at 1,800 the close realizes -2,000 and leaves no cash for a 90 commission
        TradeIntent memory close = _intentAccepting({sizeDelta: -10e18, maxRate: 0.01e18});
        bytes4 err = _tryExecCharging(
            _signAs(TRADER_PK, close), _bundle({mark: 1819e18, exec: 1800e18}), 10e18, _commissionTo(0.005e18, treasury)
        );

        assertEq(err, ITradeExecutor.HealthWorsened.selector);
        assertEq(_positionSize(), 10e18);
        assertEq(_earned(treasury), 0);
    }

    /// A cap equal to MMR is the worst case the registry allows. A RESTRICTED account charged
    /// that much on a reduce still does not lose health, because the reduce frees as much MMR
    /// as it costs.
    function test_commission_whenReducingAtACapEqualToMmr_shouldNotBlockARestrictedAccount() public {
        _setMmrAndCapToMaxCommission();
        _openFundedAs({account: SUB, size: 10e18, collateral: 2000e6});

        // at 1,830: equity 300 against MMR 91.5 and IMR 915
        uint192 px = 1830e18;
        MarginSnapshot memory before = margin.state(SUB, _mktQuotes({mark: px, exec: 0}));
        assertEq(uint8(before.state), uint8(MarginState.RESTRICTED));

        TradeIntent memory reduce = _intentAccepting({sizeDelta: -5e18, maxRate: 0.01e18});
        _execCharging(
            _signAs(TRADER_PK, reduce), _bundle({mark: px, exec: px}), 5e18, _commissionTo(0.005e18, treasury)
        );

        MarginSnapshot memory afterReduce = margin.state(SUB, _mktQuotes({mark: px, exec: 0}));
        assertEq(_earned(treasury), 45.75e6, "0.5% of 9,150");
        assertEq(afterReduce.freeEquity, 254.25e18);
        assertEq(afterReduce.mmrOpen, 45.75e18);
        assertGt(
            afterReduce.freeEquity * int256(before.mmrOpen),
            before.freeEquity * int256(afterReduce.mmrOpen),
            "health improved"
        );
    }

    /// Why the registry bounds the cap by MMR. With the cap forced above it (5 bps against an
    /// MMR of 2 bps on a 500x market), a commission costs more than the margin a reduce frees:
    /// an account at twice its MMR cannot reduce at any size, and can without the charge.
    function test_commission_whenCapWereAboveMmr_shouldBlockEveryReduce() public {
        marketRegistry.setMaxCommission(MKT, 0);
        marketRegistry.setRiskParams(riskUpdate(MKT, 0.002e18, 0.1e18, 0.05e18)); // IMR 0.2%, MMR 0.02%
        vm.mockCall(
            address(marketRegistry), abi.encodeCall(marketRegistry.maxCommissionOf, (MKT)), abi.encode(uint64(5 * BPS))
        );
        // 1,000,000 of notional on 2,000 of margin, marked down to 400 of equity
        _openFundedAs({account: SUB, size: 500e18, collateral: 2000e6});
        uint192 px = 1996.8e18;
        MarginSnapshot memory before = margin.state(SUB, _mktQuotes({mark: px, exec: 0}));
        assertEq(uint8(before.state), uint8(MarginState.RESTRICTED));
        assertEq(before.freeEquity, 400e18);
        assertEq(before.mmrOpen, 199.68e18);

        uint256[3] memory sizes = [uint256(5e18), 50e18, 250e18];
        for (uint256 i; i < sizes.length; ++i) {
            TradeIntent memory reduce = _intentAccepting({sizeDelta: -int256(sizes[i]), maxRate: 5 * BPS});
            bytes4 err = _tryExecCharging(
                _signAs(TRADER_PK, reduce), _bundle({mark: px, exec: px}), sizes[i], _commissionTo(5 * BPS, treasury)
            );
            assertEq(err, ITradeExecutor.HealthWorsened.selector, "a charged reduce went through");
        }

        TradeIntent memory free = _intentAccepting({sizeDelta: -250e18, maxRate: 5 * BPS});
        _execCharging(_signAs(TRADER_PK, free), _bundle({mark: px, exec: px}), 250e18, _noCommission());
        assertEq(_positionSize(), 250e18, "the same reduce passes uncharged");
    }

    /// For any account the door lets trade, any reduce size and any rate up to a cap at MMR,
    /// the commission does not make a reduce filled at or better than mark revert. Accounts
    /// within two token units of the MMR line are left out: settlement rounds a realized loss
    /// up to a whole unit, and on the line itself that dust alone decides the health comparison.
    /// A fill worse than mark can still be refused; that is the spread, not the commission.
    function testFuzz_commission_whenReducing_shouldNeverBlockTheReduce(
        uint256 pxSeed,
        uint256 reduceSeed,
        uint256 rateSeed,
        uint256 execSeed
    ) public {
        _setMmrAndCapToMaxCommission();
        _openFundedAs({account: SUB, size: 10e18, collateral: 2000e6});

        uint192 px = uint192(bound(pxSeed, 1819e18, 2600e18));
        MarginSnapshot memory before = margin.state(SUB, _mktQuotes({mark: px, exec: 0}));
        vm.assume(before.state < MarginState.LIQUIDATABLE);
        vm.assume(before.freeEquity >= int256(before.mmrOpen) + 2e12);

        uint256 reduceBy = bound(reduceSeed, 0.001e18, 10e18);
        uint64 rate = uint64(bound(rateSeed, 0, 0.005e18));
        // the reduce sells, so at or better than mark is at or above it
        uint192 exec = uint192(bound(execSeed, px, px + px / 50));
        TradeIntent memory reduce = _intentAccepting({sizeDelta: -int256(reduceBy), maxRate: 0.01e18});

        bytes4 err = _tryExecCharging(
            _signAs(TRADER_PK, reduce), _bundle({mark: px, exec: exec}), reduceBy, _commissionTo(rate, treasury)
        );

        assertEq(err, bytes4(0), "a reduce reverted");
        MarginSnapshot memory afterReduce = margin.state(SUB, _mktQuotes({mark: px, exec: 0}));
        assertLe(uint8(afterReduce.state), uint8(before.state), "margin state worsened");
    }

    /* ============================================================ */
    /* ========================= Fuzz ============================= */
    /* ============================================================ */

    /// A fill passes the rate check exactly when the rate is at or below both the signed
    /// maximum and the market cap; a refused fill opens nothing and pays nobody.
    function testFuzz_commission_shouldPassOnlyAtOrBelowTheSignedMaximumAndTheCap(
        uint64 signedMax,
        uint256 capSeed,
        uint256 rateSeed
    ) public {
        _fundSub(3000e6);
        uint64 cap = uint64(bound(capSeed, 0, CAP));
        marketRegistry.setMaxCommission(MKT, cap);
        uint64 limit = signedMax < cap ? signedMax : cap;
        // half the range is above the limit, so both outcomes are hit
        uint64 rate = uint64(bound(rateSeed, 0, 2 * uint256(limit) + 1));
        TradeIntent memory o = _intentAccepting({sizeDelta: 10e18, maxRate: signedMax});

        bytes4 err = _tryExecCharging(
            _signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 10e18, _commissionTo(rate, treasury)
        );

        if (rate <= limit) {
            assertEq(err, bytes4(0), "a rate within both limits was refused");
            assertEq(_positionSize(), 10e18);
        } else {
            assertEq(err, IExecutorBase.CommissionTooHigh.selector, "a rate above a limit was charged");
            assertEq(_positionSize(), 0);
            assertEq(_earned(treasury), 0);
        }
    }

    /// The amount is the fill's notional at exec times the rate, rounded down to a token unit:
    /// never above the exact product and never a whole unit below it. The event, the recipient
    /// and the trader's debit all show that one number.
    function testFuzz_commission_shouldBeNotionalAtExecTimesRateRoundedDownToAUnit(
        uint256 sizeSeed,
        uint256 execSeed,
        uint256 rateSeed,
        bool isLong
    ) public {
        _fundSub(60_000e6);
        uint256 size = bound(sizeSeed, 1, 100e18);
        uint192 exec = uint192(bound(execSeed, 1800e18, 2200e18));
        uint64 rate = uint64(bound(rateSeed, 0, CAP));
        int256 delta = isLong ? int256(size) : -int256(size);
        TradeIntent memory o = _intentAccepting({sizeDelta: delta, maxRate: CAP});

        uint256 exact = size * exec * rate / 1e48; // the true product, floored once, in token units
        uint256 charged = size * exec / 1e18 * rate / 1e18 / 1e12; // the door's three floors
        assertLe(charged, exact, "rounded up");
        assertGe(charged + 1, exact, "rounded away a whole unit");

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, o.nonce, true, size);
        _execCharging(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: exec}), size, _commissionTo(rate, treasury));

        assertEq(_earned(treasury), charged, "recipient");
        assertEq(am.balanceOf(SUB), 60_000e6 - int256(charged), "an open debits the commission and nothing else");
    }

    /// Splitting a fill never costs more than filling it whole, and saves at most one token
    /// unit per fill. Farming the rounding with many small fills saves a millionth of a dollar
    /// per fill, far less than the gas each fill costs.
    function testFuzz_commission_whenAFillIsSplit_shouldSaveAtMostAUnitPerFill(
        uint256 sizeSeed,
        uint256 partsSeed,
        uint256 rateSeed,
        uint256 execSeed
    ) public {
        // 100 units bought at up to 2,100 against a 2,000 mark: 20,000 of IMR, 10,000 under water
        _fundSub(40_000e6);
        uint256 size = bound(sizeSeed, 1, 100e18);
        uint256 parts = bound(partsSeed, 1, size < 8 ? size : 8);
        uint64 rate = uint64(bound(rateSeed, 0, CAP));
        uint192 exec = uint192(bound(execSeed, 1900e18, 2100e18));
        TradeIntent memory o = _limitIntent({sizeDelta: int256(size), limit: 2100e18});
        o.maxCommissionRate = CAP;

        uint256 left = size;
        for (uint256 i; i < parts; ++i) {
            uint256 still = parts - 1 - i; // fills after this one, each needs at least 1 wei
            uint256 fill = still == 0 ? left : bound(uint256(keccak256(abi.encode(sizeSeed, i))), 1, left - still);
            left -= fill;
            _execCharging(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: exec}), fill, _commissionTo(rate, treasury));
        }

        uint256 whole = size * exec * rate / 1e48;
        assertEq(_positionSize(), int256(size));
        assertLe(_earned(treasury), whole, "splitting cost more than one fill");
        assertGe(_earned(treasury) + parts, whole, "splitting saved more than a unit per fill");
    }

    /* ============================================================ */
    /* ======================== Helpers =========================== */
    /* ============================================================ */

    /// @dev A fill-or-kill on SUB whose signer accepts commissions up to `maxRate`.
    function _intentAccepting(int256 sizeDelta, uint64 maxRate) internal returns (TradeIntent memory o) {
        o = _intent(sizeDelta);
        o.maxCommissionRate = maxRate;
    }

    /// @dev Fills `fillSize` of the intent at MARK for mark and exec, charging `commission`.
    function _fill(TradeIntent memory o, uint256 fillSize, Commission memory commission) internal {
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        _execCharging(_signAs(TRADER_PK, o), b, fillSize, commission);
    }

    /// @dev A commission of `rate` split between two recipients.
    function _commissionSplit(uint64 rate, address first, uint64 firstShare, address second, uint64 secondShare)
        internal
        pure
        returns (Commission memory commission)
    {
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](2);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: first, share: firstShare});
        commission.shares[1] = IAccountManager.CommissionShare({recipient: second, share: secondShare});
    }

    /// @dev What a recipient holds on its main account.
    function _earned(address recipient) internal view returns (uint256) {
        return uint256(am.balanceOf(recipient.mainOf()));
    }

    /// @dev Every account these tests move money through.
    function _ledgerTotal() internal view returns (int256) {
        return am.balanceOf(MAIN) + am.balanceOf(SUB) + am.balanceOf(am.lpAccount()) + am.balanceOf(treasury.mainOf())
            + am.balanceOf(builder.mainOf());
    }

    /// @dev IMR 5% with an MMR factor of 0.1: MMR 0.5%, the highest cap MAX_COMMISSION allows.
    function _setMmrAndCapToMaxCommission() internal {
        marketRegistry.setRiskParams(riskUpdate(MKT, 0.05e18, 0.1e18, 0.05e18));
        marketRegistry.setMaxCommission(MKT, 0.005e18);
    }
}
