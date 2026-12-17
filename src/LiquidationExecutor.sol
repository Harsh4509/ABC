// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {ExecutorBase} from "./ExecutorBase.sol";
import {Commission} from "./interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "./interfaces/ILiquidationExecutor.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "./interfaces/IMargin.sol";
import {IMarketRegistry} from "./interfaces/IMarketRegistry.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {PriceBundle} from "./interfaces/IPricingBase.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";

/**
 * @notice The liquidation door: keeper-triggered normal and backstop liquidations, force
 *         closes and dust closes. No user signature is involved; the plan is the fills signed
 *         in the bundle, re-proven against the account's positions.
 *         A CLOSING leg is reduced, force-closed and backstopped like an open one; only a
 *         CLOSED leg rides through untouched.
 */
contract LiquidationExecutor is ExecutorBase, ILiquidationExecutor {
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ========================== Types =========================== */
    /* ============================================================ */

    /**
     * @notice The running sums of a liquidation plan's reduced legs.
     * @param notionalClosed The exec notional closed by the plan.
     * @param rawPenalty The pre-cap penalty.
     * @param rawCommission The pre-cap commission: each leg's exec notional times the keeper's
     *        rate, the rate held to the leg market's commission cap.
     */
    struct PlanTotals {
        uint256 notionalClosed;
        uint256 rawPenalty;
        uint256 rawCommission;
    }

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc ILiquidationExecutor
    function initialize(
        address owner_,
        address margin_,
        address accountManager_,
        address positionManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_
    ) external initializer {
        __ExecutorBase_init(
            owner_, margin_, accountManager_, positionManager_, marketRegistry_, pricingSigner_, maxBundleAge_
        );
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc ILiquidationExecutor
    function liquidate(bytes32 account, PriceBundle calldata bundle, Commission calldata commission)
        external
        onlyKeeper
    {
        // ── verify keeper input ──
        _verifyBundle(bundle);

        // ── before: prove it's in the LIQUIDATABLE bucket ──
        MarginSnapshot memory before = margin.state(account, bundle.quotes);
        if (before.state < MarginState.LIQUIDATABLE) revert NotLiquidatable(before.freeEquity, before.mmrOpen);
        if (before.state == MarginState.BACKSTOP) revert UseBackstop(before.freeEquity, before.bmrOpen);

        // ── reduce every quote that carries a signed fill — exact or revert, no clamping ──
        int256 net; // aggregated cash: settled accruals + realized PnL (1e18, signed)
        PlanTotals memory totals;
        uint256 legs;
        uint256 n = bundle.quotes.length;
        for (uint256 i; i < n; ++i) {
            MarketQuote calldata px = bundle.quotes[i];
            if (px.fillDelta == 0) continue; // priced only, not reduced
            ++legs;
            (int256 legCash, uint256 legNotional, uint256 legPenalty) = _reduceLeg(account, px, bundle.timestamp);
            net += legCash;
            totals.notionalClosed += legNotional;
            totals.rawPenalty += legPenalty;
            totals.rawCommission += _legCommission(commission.rate, px.marketId, legNotional);
        }
        if (legs == 0) revert EmptyPlan();
        _settleNet(account, net);

        // ── charge the capped penalty, then the commission out of the headroom it leaves, and
        //    prove restored or strictly improved ──
        _finishLiquidation(account, bundle, before, totals, commission);
    }

    /// @inheritdoc ILiquidationExecutor
    function backstopLiquidate(bytes32 account, PriceBundle calldata bundle) external onlyKeeper {
        // ── verify keeper input ──
        _verifyBundle(bundle);

        // ── before: prove it's in the BACKSTOP state ──
        MarginSnapshot memory before = margin.state(account, bundle.quotes);
        if (before.state != MarginState.BACKSTOP) revert AboveBackstop(before.freeEquity, before.bmrOpen);

        // ── close every leg that is not CLOSED, at mark — no exec price exists on-chain.
        int256 net;
        uint256 openLegs;
        uint256 n = bundle.quotes.length;
        for (uint256 i; i < n; ++i) {
            MarketQuote calldata px = bundle.quotes[i];
            if (px.session == Session.CLOSED) continue; // closed leg rides through
            // forge-lint: disable-next-line(unused-return)
            (int256 size,) = positionManager.splitAdjustedPosition(account, px.marketId);
            if (size == 0) continue; // inert extra
            ++openLegs;
            IPositionManager.DeltaResult memory res =
                positionManager.closeAtMark(account, px.marketId, _markOf(px, bundle.timestamp));
            net += res.accrualCashflow + res.realizedPnl;
        }
        if (openLegs == 0) revert NothingToBackstop(); // frozen prints clear no risk
        _settleNet(account, net);
        // the ledger is token units: the reserve is kept rounded UP to units (never seized);
        // a negative balance has nothing to seize
        int256 balance = accountManager.balanceOf(account);
        uint256 residual;
        if (balance > 0) {
            uint256 available = balance.toUint256();
            uint256 kept = ScaleLib.toUnitsCeil(before.reserve);
            if (available > kept) residual = available - kept;
        }
        if (residual > 0) {
            accountManager.seizeToLP(account, residual); // seizure is the penalty
        }
        // no position left to repay the debt: it is bad debt, absorbed by the LP
        accountManager.writeOffDebtIfFlat(account);

        emit BackstopLiquidated(++opSeq, account, before.equity);
    }

    /// @inheritdoc ILiquidationExecutor
    function forceClose(bytes32 account, uint16 marketId, PriceBundle calldata bundle, uint32 priceIndex)
        external
        onlyKeeper
    {
        IMarketRegistry.MarketStatus status = marketRegistry.statusOf(marketId);
        if (status != IMarketRegistry.MarketStatus.REDUCE_ONLY && status != IMarketRegistry.MarketStatus.PAUSED) {
            revert MarketNotWindingDown(marketId);
        }
        _closeAtMark(account, marketId, bundle, priceIndex);

        emit ForceClosed(++opSeq, account, marketId);
    }

    /// @inheritdoc ILiquidationExecutor
    function closeDust(bytes32 account, uint16 marketId, PriceBundle calldata bundle, uint32 priceIndex)
        external
        onlyKeeper
    {
        // forge-lint: disable-next-line(unused-return)
        (int256 size,) = positionManager.splitAdjustedPosition(account, marketId);
        // forge-lint: disable-next-line(unused-return)
        (, uint96 minSize) = marketRegistry.sizeRulesOf(marketId);
        uint256 units = SignedMath.abs(size);
        if (units >= minSize) revert NotDust(marketId, units, minSize);
        _closeAtMark(account, marketId, bundle, priceIndex);

        emit DustClosed(++opSeq, account, marketId);
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice Closes one account's whole position in a market at the bundle's mark and fx and
     *         settles it: the cash moves, a loss beyond the balance is booked as debt, and debt
     *         left on a flat account is written off.
     * @param account The subaccount to close.
     * @param marketId The market of the position.
     * @param bundle The price bundle containing the market's quote.
     * @param priceIndex The index of the market's quote in the bundle.
     */
    function _closeAtMark(bytes32 account, uint16 marketId, PriceBundle calldata bundle, uint32 priceIndex) internal {
        _verifyBundle(bundle);
        MarketQuote calldata px = _quoteAt(bundle, priceIndex, marketId);
        if (px.session == Session.CLOSED) revert MarketClosed(marketId); // never settle at a frozen last-close

        IPositionManager.DeltaResult memory res =
            positionManager.closeAtMark(account, marketId, _markOf(px, bundle.timestamp));
        _settleNet(account, res.accrualCashflow + res.realizedPnl);
        accountManager.writeOffDebtIfFlat(account);
    }

    /**
     * @notice Executes one liquidation leg: the quote's signed fill, at its exec.
     * @param account The liquidated subaccount.
     * @param px The leg's quote in the verified bundle, with a nonzero fill.
     * @param timestamp The bundle timestamp.
     * @return legCash The leg's settled accruals + realized PnL, signed.
     * @return legNotional The leg's exec notional in USD — the penalty base.
     * @return legPenalty The leg's pre-cap penalty.
     */
    function _reduceLeg(bytes32 account, MarketQuote calldata px, uint64 timestamp)
        internal
        returns (int256 legCash, uint256 legNotional, uint256 legPenalty)
    {
        uint16 marketId = px.marketId;
        if (px.session == Session.CLOSED) revert MarketClosed(marketId); // can't fill a closed session
        if (px.exec == 0) revert MissingExec(marketId); // reduced legs need a fill price

        uint256 fillUnits = _reductionUnits(account, marketId, px.fillDelta);
        IPositionManager.DeltaResult memory res =
            positionManager.liquidate(account, marketId, px.fillDelta, px.exec, _markOf(px, timestamp));
        legCash = res.accrualCashflow + res.realizedPnl;

        // penalty base = exec notional in USD
        legNotional = CashLib.notionalDown(fillUnits, px.exec, px.fx);
        legPenalty = CashLib.fracDown(legNotional, marketRegistry.liqPenaltyOf(marketId));
    }

    /**
     * @notice The size of a leg's signed fill, proven to reduce the position: against its
     *         side and at most its size. The PositionManager re-verifies the strict reduce
     *         against the settled size.
     * @param account The liquidated subaccount.
     * @param marketId The leg's market.
     * @param fillDelta The leg's signed fill, nonzero.
     * @return fillUnits The magnitude of the fill, current units.
     */
    function _reductionUnits(bytes32 account, uint16 marketId, int256 fillDelta)
        internal
        view
        returns (uint256 fillUnits)
    {
        // forge-lint: disable-next-line(unused-return)
        (int256 size,) = positionManager.splitAdjustedPosition(account, marketId);
        if (size == 0) revert ForeignPosition(marketId);
        if ((fillDelta > 0) == (size > 0)) revert WrongFillSide(marketId); // a reduction trades against the position

        fillUnits = SignedMath.abs(fillDelta);
        uint256 available = SignedMath.abs(size);
        if (fillUnits > available) revert ExcessiveReduction(marketId, fillUnits, available);
    }

    /**
     * @notice One leg's commission before any cap: its exec notional times the rate. The rate
     *         is held to the leg market's commission cap.
     * @param rate The keeper's commission rate, WAD.
     * @param marketId The leg's market.
     * @param legNotional The leg's exec notional in USD.
     * @return The leg's commission, 1e18.
     */
    function _legCommission(uint64 rate, uint16 marketId, uint256 legNotional) internal view returns (uint256) {
        if (rate == 0) return 0;
        uint64 cap = marketRegistry.maxCommissionOf(marketId);
        if (rate > cap) revert CommissionTooHigh(rate, cap);
        return CashLib.fracDown(legNotional, rate);
    }

    /**
     * @notice Charges the capped penalty once after all reductions, then the commission out of
     *         the headroom the penalty leaves, then requires the account restored (free ≥ MMR)
     *         or strictly improved: freeAfter × mmrOpenBefore > freeBefore × mmrOpenAfter.
     *         The penalty is capped first, so a commission never lowers it, and the commission
     *         is capped by the same rule, so its amount never makes the liquidation fail.
     * @param account The liquidated subaccount.
     * @param bundle The verified price bundle.
     * @param before The margin snapshot before the liquidation.
     * @param totals The plan's running totals.
     * @param commission The keeper's commission on the liquidated notional.
     */
    function _finishLiquidation(
        bytes32 account,
        PriceBundle calldata bundle,
        MarginSnapshot memory before,
        PlanTotals memory totals,
        Commission calldata commission
    ) internal {
        MarginSnapshot memory cuts = margin.state(account, bundle.quotes); // after the cuts, before the penalty
        // both charges are in token units, floored (never overcharge); `penalty` and the
        // commission are those unit amounts expressed in wad so the checks and the event agree
        // with the ledger exactly
        uint256 penalty = _capToUnits(totals.rawPenalty, before, cuts, cuts.freeEquity);
        if (penalty > 0) accountManager.chargePenalty(account, ScaleLib.toUnitsFloor(penalty));

        // exact: derived, not re-read (equity is linear in each charge)
        int256 freeAfter = cuts.freeEquity - penalty.toInt256();
        if (commission.rate != 0) {
            uint256 commissionCap = _capToUnits(totals.rawCommission, before, cuts, freeAfter);
            uint256 paid =
                accountManager.chargeCommission(account, ScaleLib.toUnitsFloor(commissionCap), commission.shares);
            freeAfter -= ScaleLib.toWad(paid).toInt256();
        }
        bool restored = freeAfter >= cuts.mmrOpen.toInt256();
        if (!restored && !_healthImproved(before.freeEquity, before.mmrOpen, freeAfter, cuts.mmrOpen)) {
            revert HealthNotImproved(freeAfter, cuts.mmrOpen);
        }

        // equityAfter = freeAfter + reserve by definition of the free bucket
        emit Liquidated(
            ++opSeq,
            account,
            before.equity,
            before.mmrOpen,
            freeAfter + cuts.reserve.toInt256(),
            cuts.mmrOpen,
            cuts.reserve,
            totals.notionalClosed,
            penalty,
            restored
        );
    }

    /**
     * @notice A charge capped by the account's headroom above the liquidation's success line,
     *         floored to whole token units and expressed back in wad.
     * @param raw The charge before the cap, 1e18.
     * @param before The margin snapshot before the liquidation.
     * @param cuts The margin snapshot after the cuts.
     * @param freeNow Free equity after the cuts and every earlier charge.
     * @return The capped charge, 1e18, a whole number of token units.
     */
    function _capToUnits(uint256 raw, MarginSnapshot memory before, MarginSnapshot memory cuts, int256 freeNow)
        internal
        view
        returns (uint256)
    {
        uint256 capped = margin.capPenalty(raw, before.freeEquity, before.mmrOpen, freeNow, cuts.mmrOpen, cuts.bmrOpen);
        return ScaleLib.toWad(ScaleLib.toUnitsFloor(capped));
    }
}
