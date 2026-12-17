// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/// @dev Split-factor scale: a market's split factor starts at SPLIT_ONE and each split multiplies it.
uint256 constant SPLIT_ONE = 1e18;

// The registry's parameter bounds, 1e18 fractions. File-level rather than registry getters: they
// are fixed at compile time, so anything that needs them imports them from here, and the
// registry carries no bytecode for them.
uint256 constant MAX_LIQ_PENALTY = 0.02e18; // 2%
uint256 constant MAX_COMMISSION = 0.005e18; // 0.5%
uint256 constant MAX_FUNDING_RATE = 0.01e18; // 1% of price per push
uint256 constant MAX_FUNDING_MARKUP = 0.001e18; // 0.1% of price per push
uint256 constant MAX_BORROW_RATE = 0.01e18; // 1% of price per push
uint256 constant MAX_ROLL_PER_UNIT = 0.01e18; // 1% of the stored USD mark per push
uint256 constant MAX_DIV_PER_UNIT = 0.05e18; // 5% of the stored USD mark per push

/**
 * @title IMarketRegistry
 * @notice Per-market CONFIG and STATE. Margin risk parameters, commission cap, OI caps.
 */
interface IMarketRegistry {
    /* ============================================================ */
    /* ===================== Structs & Enums ====================== */
    /* ============================================================ */

    /**
     * @notice Lifecycle status of a market.
     * @param NONE Never listed.
     * @param ACTIVE All operations allowed.
     * @param REDUCE_ONLY No new risk; reduces, closes and liquidations still flow.
     * @param PAUSED Emergency halt: no user trades; liquidations still allowed.
     * @param DELISTED Terminal closure of a market.
     */
    enum MarketStatus {
        NONE,
        ACTIVE,
        REDUCE_ONLY,
        PAUSED,
        DELISTED
    }

    /**
     * @notice Per-market bounds on one accrual entry, each a fraction of the mark, 1e18.
     *         Funding and borrow entries are bounded as a fraction of their own usdPrice; roll
     *         and dividend entries as a fraction of the market's stored mark, in cash per
     *         current unit, so a market with no stored mark accepts neither.
     * @param maxFundingRate Bound on abs(rate).
     * @param maxFundingMarkup Bound on markup.
     * @param maxBorrowRate Bound on abs(shortRate).
     * @param maxRollPerUnit Bound on abs(rollPerUnit), as a fraction of the stored mark.
     * @param maxDivPerUnit Bound on abs of each dividend amount, as a fraction of the stored mark.
     */
    struct AccrualCaps {
        uint64 maxFundingRate;
        uint64 maxFundingMarkup;
        uint64 maxBorrowRate;
        uint64 maxRollPerUnit;
        uint64 maxDivPerUnit;
    }

    /**
     * @notice Per-market configuration. All fractions and rates are in 18 decimal precision.
     * @param imrFraction Initial margin ratio (opens / adding risk). Sets max leverage as 1 / IMR.
     * @param mmrFactor MMR as a share of IMR; the maintenance margin ratio (liquidation trigger) is
     *        imrFraction × mmrFactor.
     * @param bmrFactor BMR as a share of IMR; the backstop margin ratio (full seizure trigger) is
     *        imrFraction × bmrFactor.
     * @param liqPenaltyRate Liquidation penalty charged on liquidated notional.
     * @param maxCommission The highest commission rate a trade in the market may be charged, on
     *        traded notional. At most the market's MMR, so a reduce never frees less margin than
     *        it costs.
     * @param stepSize The size increment in current units, 1e18 = 1 unit: every signed size and
     *        every fill is a multiple of it, unless the fill closes the position. 0 = no step.
     * @param minSize The smallest position a trade may leave open, in current units; a multiple
     *        of stepSize. 0 = no minimum.
     * @param maxOINotionalLong Long OI cap in notional.
     * @param maxOINotionalShort Short OI cap in notional.
     * @param accrualCaps Bounds on one accrual entry of each kind.
     * @param name The market's display name, e.g. "BTC/USD". Set at listing, never changed.
     */
    struct MarketConfig {
        uint64 imrFraction;
        uint64 mmrFactor;
        uint64 bmrFactor;
        uint64 liqPenaltyRate;
        uint64 maxCommission;
        uint96 stepSize;
        uint96 minSize;
        uint128 maxOINotionalLong;
        uint128 maxOINotionalShort;
        AccrualCaps accrualCaps;
        string name;
    }

    /**
     * @notice Per-market STATE: the lifecycle status, the accrual index per side and the book.
     *         The index is cumulative cash per base unit, 1e18 = $1; positive credits the holder.
     *         Funding, roll, borrow and dividend pushes each add their entry into it.
     * @param accLong Accrual index, long side.
     * @param accShort Accrual index, short side.
     * @param splitFactor Split factor, 1e18 at listing.
     * @param openInterestLong Sum of base units over open long positions.
     * @param openInterestShort Sum of base units over open short positions.
     * @param status Lifecycle status of the market.
     * @param livePositions Number of live position records, across all accounts.
     * @param markValue The last applied mark × the split factor at that moment, in the
     *        market's quote currency.
     * @param markAt Bundle timestamp of the last applied mark.
     * @param fx The USD value of one quote-currency unit signed with the last applied mark,
     *        1e18; 0 until the first mark.
     * @param unrealizedPnl The traders' unrealized price PnL in this market, in its quote
     *        currency, as cash × BOOK_SCALE: the sum over live positions of size × (markValue −
     *        entry × 1e18), which is the net exposure × markValue minus the total cost basis.
     *        Positive when the traders are up. It does not include accruals: funding, borrow,
     *        roll and dividends are USD and go straight into bookValue. Minus its USD value at
     *        fx is the market's price share of bookValue.
     */
    struct MarketState {
        int128 accLong;
        int128 accShort;
        uint128 splitFactor;
        uint128 openInterestLong;
        uint128 openInterestShort;
        MarketStatus status;
        uint64 livePositions;
        uint192 markValue;
        uint64 markAt;
        uint192 fx;
        int256 unrealizedPnl;
    }

    /**
     * @notice A signed mark, taken from one quote in a bundle. Everything that refreshes a market's
     *         stored mark takes one: the touches through the PositionManager and the pushes
     *         through LPEquity.
     * @param price The mark, in the market's quote currency, at the current split scale.
     * @param fx The USD value of one quote-currency unit signed with that mark, 1e18. Realized
     *        PnL converts at it and the registry values the market's unrealized PnL at it.
     * @param timestamp The bundle timestamp of the mark.
     */
    struct Mark {
        uint256 price;
        uint256 fx;
        uint64 timestamp;
    }

    /**
     * @notice The change one position mutation makes to its market's book.
     * @param baseLong Signed change of the long base units.
     * @param baseShort Signed change of the short base units.
     * @param costBasis Signed change of size × entry.
     * @param accrualLong Signed change of the long accrual basis.
     * @param accrualShort Signed change of the short accrual basis.
     * @param livePositions Signed change of the live position count: 1 for an open, −1 for a
     *        close, 0 otherwise.
     */
    struct BookDelta {
        int256 baseLong;
        int256 baseShort;
        int256 costBasis;
        int256 accrualLong;
        int256 accrualShort;
        int256 livePositions;
    }

    /**
     * @notice A market's accrual state, as positions settle and anchor against it.
     * @param indexLong The long-side accrual index.
     * @param indexShort The short-side accrual index.
     * @param splitFactor The current split factor.
     */
    struct Accrual {
        int256 indexLong;
        int256 indexShort;
        uint128 splitFactor;
    }

    /**
     * @notice A market's margin risk ratios, 1e18 scale; 0 < bmr ≤ mmr ≤ imr for a listed market.
     * @param imrFraction The initial margin ratio.
     * @param mmrFraction The maintenance margin ratio.
     * @param bmrFraction The backstop margin ratio.
     */
    struct RiskParams {
        uint64 imrFraction;
        uint64 mmrFraction;
        uint64 bmrFraction;
    }

    /**
     * @notice One funding entry for one market.
     * @param marketId The market charged.
     * @param rate The long side's rate as a fraction of usdPrice, 1e18, signed; the short
     *        side's rate is its negation.
     * @param markup Fraction of usdPrice, 1e18, debited from both sides on top of the rate; 0 for none.
     * @param usdPrice The USD price per unit at the current split scale the rate applies to.
     */
    struct FundingUpdate {
        uint16 marketId;
        int256 rate;
        uint256 markup;
        uint256 usdPrice;
    }

    /**
     * @notice New margin risk parameters for one market.
     * @param marketId The market updated.
     * @param imrFraction The new initial margin ratio.
     * @param mmrFactor The new MMR factor (MMR as a share of IMR).
     * @param bmrFactor The new BMR factor (BMR as a share of IMR).
     */
    struct RiskParamsUpdate {
        uint16 marketId;
        uint64 imrFraction;
        uint64 mmrFactor;
        uint64 bmrFactor;
    }

    /**
     * @notice One roll entry for one market.
     * @param marketId The market rolled.
     * @param rollPerUnit Cash per current unit, 1e18, signed; added to the long index and
     *        subtracted from the short index.
     */
    struct RollUpdate {
        uint16 marketId;
        int256 rollPerUnit;
    }

    /**
     * @notice One borrow entry for one market, charged to shorts only.
     * @param marketId The market charged.
     * @param shortRate Fraction of usdPrice, 1e18, at most zero; added to the short index
     *        as shortRate × usdPrice per current unit.
     * @param usdPrice The USD price per unit at the current split scale the rate applies to.
     */
    struct BorrowUpdate {
        uint16 marketId;
        int256 shortRate;
        uint256 usdPrice;
    }

    /**
     * @notice One dividend entry for one market.
     * @param marketId The market paying.
     * @param divPerUnitLong Cash per current unit, 1e18, added to the long index.
     * @param divPerUnitShort Cash per current unit, 1e18, added to the short index.
     */
    struct DividendUpdate {
        uint16 marketId;
        int256 divPerUnitLong;
        int256 divPerUnitShort;
    }

    /**
     * @notice The entry kind an adjustment corrects.
     * @param NONE No particular entry kind.
     * @param FUNDING A funding entry.
     * @param ROLL A roll entry.
     * @param BORROW A borrow entry.
     * @param DIVIDEND A dividend entry.
     */
    enum AdjustmentTarget {
        NONE,
        FUNDING,
        ROLL,
        BORROW,
        DIVIDEND
    }

    /**
     * @notice One adjustment to one market's accrual indices.
     * @param marketId The market adjusted.
     * @param deltaLong Added to the long index as is, 1e18 per base unit, signed; positive
     *        credits longs.
     * @param deltaShort Added to the short index as is, 1e18 per base unit, signed; positive
     *        credits shorts.
     * @param target The entry kind corrected.
     * @param message The reason shown to traders.
     */
    struct AccrualAdjustment {
        uint16 marketId;
        int256 deltaLong;
        int256 deltaShort;
        AdjustmentTarget target;
        string message;
    }

    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when a new market is listed.
     * @param marketId The market id.
     * @param config The full stored configuration.
     */
    event MarketListed(uint16 indexed marketId, MarketConfig config);

    /**
     * @notice Emitted on a market's status change.
     * @param marketId The market whose status changed.
     * @param oldStatus The status before the transition.
     * @param newStatus The status after the transition.
     */
    event StatusSet(uint16 indexed marketId, MarketStatus oldStatus, MarketStatus newStatus);

    /**
     * @notice Emitted when the risk parameters of a market are updated.
     * @param marketId The market whose parameters changed.
     * @param imrFraction The new initial margin ratio.
     * @param mmrFactor The new MMR factor (MMR as a share of IMR).
     * @param bmrFactor The new BMR factor (BMR as a share of IMR).
     */
    event MarginRiskParamsSet(uint16 indexed marketId, uint64 imrFraction, uint64 mmrFactor, uint64 bmrFactor);

    /**
     * @notice Emitted when the liquidation penalty rate of a market is updated.
     * @param marketId The market whose penalty changed.
     * @param liqPenaltyRate The new liquidation penalty rate.
     */
    event LiqPenaltyRateSet(uint16 indexed marketId, uint64 liqPenaltyRate);

    /**
     * @notice Emitted when the commission cap of a market is updated.
     * @param marketId The market whose cap changed.
     * @param maxCommission The new commission cap.
     */
    event MaxCommissionSet(uint16 indexed marketId, uint64 maxCommission);

    /**
     * @notice Emitted when the open-interest caps of a market are updated.
     * @param marketId The market whose caps changed.
     * @param maxOINotionalLong The new long OI cap.
     * @param maxOINotionalShort The new short OI cap.
     */
    event OiCapsSet(uint16 indexed marketId, uint128 maxOINotionalLong, uint128 maxOINotionalShort);

    /**
     * @notice Emitted when the accrual caps of a market are updated.
     * @param marketId The market whose caps changed.
     * @param caps The new caps.
     */
    event AccrualCapsSet(uint16 indexed marketId, AccrualCaps caps);

    /**
     * @notice Emitted when the size rules of a market are updated.
     * @param marketId The market whose size rules changed.
     * @param stepSize The new step size.
     * @param minSize The new min size.
     */
    event SizeRulesSet(uint16 indexed marketId, uint96 stepSize, uint96 minSize);

    /**
     * @notice Emitted when a funding entry is charged into the accrual indices.
     * @param marketId The market charged.
     * @param rate The long side's rate.
     * @param markup The markup debited from both sides on top of the rate.
     * @param usdPrice The USD price the rate and markup apply to.
     * @param deltaLong The change of the long index, 1e18 per base unit.
     * @param deltaShort The change of the short index, 1e18 per base unit.
     */
    event FundingPushed(
        uint16 indexed marketId, int256 rate, uint256 markup, uint256 usdPrice, int256 deltaLong, int256 deltaShort
    );

    /**
     * @notice Emitted when a roll is pushed into the accrual indices.
     * @param marketId The market rolled.
     * @param rollPerUnit Cash per current unit added to the long index and subtracted from the short index.
     * @param deltaLong The change of the long index, 1e18 per base unit.
     * @param deltaShort The change of the short index, 1e18 per base unit.
     */
    event RollPushed(uint16 indexed marketId, int256 rollPerUnit, int256 deltaLong, int256 deltaShort);

    /**
     * @notice Emitted when a borrow entry is charged into the short accrual index.
     * @param marketId The market charged.
     * @param shortRate The rate as a fraction of usdPrice, at most zero.
     * @param usdPrice The USD price the rate applies to.
     * @param deltaShort The change of the short index, 1e18 per base unit.
     */
    event BorrowPushed(uint16 indexed marketId, int256 shortRate, uint256 usdPrice, int256 deltaShort);

    /**
     * @notice Emitted when a dividend is pushed into the accrual indices.
     * @param marketId The market paying.
     * @param divPerUnitLong Cash per current unit added to the long index.
     * @param divPerUnitShort Cash per current unit added to the short index.
     * @param deltaLong The change of the long index, 1e18 per base unit.
     * @param deltaShort The change of the short index, 1e18 per base unit.
     */
    event DividendPushed(
        uint16 indexed marketId, int256 divPerUnitLong, int256 divPerUnitShort, int256 deltaLong, int256 deltaShort
    );

    /**
     * @notice Emitted when an adjustment is added into the accrual indices.
     * @param marketId The market adjusted.
     * @param target The entry kind corrected.
     * @param deltaLong The change of the long index, 1e18 per base unit.
     * @param deltaShort The change of the short index, 1e18 per base unit.
     * @param message The reason shown in the event.
     */
    event AccrualAdjusted(
        uint16 indexed marketId, AdjustmentTarget indexed target, int256 deltaLong, int256 deltaShort, string message
    );

    /**
     * @notice Emitted when a split is applied.
     * @param marketId The market that split.
     * @param ratio The split ratio.
     * @param newSplitFactor The split factor after applying the ratio.
     */
    event SplitPushed(uint16 indexed marketId, uint256 ratio, uint128 newSplitFactor);

    /**
     * @notice Emitted when the PositionManager address is changed.
     * @param positionManager The new PositionManager address.
     */
    event PositionManagerSet(address indexed positionManager);

    /**
     * @notice Emitted when the LPEquity address is changed.
     * @param lpEquity The new LPEquity address.
     */
    event LPEquitySet(address indexed lpEquity);

    /**
     * @notice Emitted when a mark is applied to a market's book.
     * @param marketId The market revalued.
     * @param price The mark applied, at the current split scale, quote currency.
     * @param fx The USD value of one quote-currency unit applied with the mark.
     * @param timestamp The timestamp of the applied mark.
     */
    event MarkApplied(uint16 indexed marketId, uint256 price, uint256 fx, uint64 timestamp);

    /**
     * @notice Emitted once at the end of each position touch, mark and batch of accrual
     *         entries, whether or not the book value moved. The latest one always carries the
     *         current book value.
     * @param bookValue The book value after the call.
     */
    event BookValueUpdated(int256 bookValue);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the market id was never listed.
    error UnknownMarket(uint16 marketId);
    /**
     * @notice Thrown when IMR is outside the leverage cap, a factor is outside its bounds, or the
     *         BMR factor exceeds the MMR factor.
     */
    error InvalidRiskParams();
    /**
     * @notice Thrown when a parameter exceeds its bound constant (MAX_LIQ_PENALTY, MAX_COMMISSION)
     *         or an accrual cap exceeds its ceiling (MAX_FUNDING_RATE, MAX_FUNDING_MARKUP,
     *         MAX_BORROW_RATE, MAX_ROLL_PER_UNIT, MAX_DIV_PER_UNIT).
     */
    error ParamOutOfBounds();
    /// @notice Thrown when a market is listed without a name.
    error EmptyMarketName();
    /// @notice Thrown when a market's commission cap would exceed its MMR.
    error CommissionAboveMmr(uint64 maxCommission, uint64 mmrFraction);
    /// @notice Thrown on a same-status transition or a transition to NONE.
    error InvalidStatusTransition(MarketStatus from, MarketStatus to);
    /// @notice Thrown when the caller is not the PositionManager.
    error NotPositionManager();
    /// @notice Thrown when the caller is not the LPEquity contract.
    error NotLPEquity();
    /// @notice Thrown when the targeted market of an operation is DELISTED.
    error MarketDelisted(uint16 marketId);
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();
    /// @notice Thrown when a split ratio is zero or would zero the split factor.
    error ZeroRatio();
    /// @notice Thrown when added open interest would exceed the market's cap.
    error OpenInterestCapExceeded(uint16 marketId);
    /// @notice Thrown when an open-interest delta would take a side below zero.
    error NegativeOpenInterest(uint16 marketId);
    /// @notice Thrown when a mark or an accrual entry's USD price is zero.
    error ZeroPrice(uint16 marketId);
    /// @notice Thrown when a mark is applied with fx = 0.
    error ZeroFx(uint16 marketId);
    /// @notice Thrown when a borrow rate is positive.
    error PositiveBorrowRate(uint16 marketId);
    /// @notice Thrown when a dividend's long amount is negative or its two amounts sum above zero.
    error InvalidDividend(uint16 marketId);
    /// @notice Thrown when an accrual entry exceeds the market's cap for its kind.
    error AccrualCapExceeded(uint16 marketId);
    /// @notice Thrown when delisting a market that still has live positions.
    error MarketHasPositions(uint16 marketId, uint256 positions);
    /// @notice Thrown when the min size is not a multiple of the step size.
    error InvalidSizeRules();
    /// @notice Thrown when an adjustment moves neither index.
    error EmptyAdjustment(uint16 marketId);
    /// @notice Thrown when a settle's book delta would add base units to a side.
    error SettleAddsBase(uint16 marketId);

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Lists a new market with the given configuration.
     * @dev Risk admin only. The risk parameters pass the same bounds as setRiskParams, and the
     *      name must be non-empty.
     * @param config The market configuration to store.
     * @return marketId The id of the new market.
     */
    function listMarket(MarketConfig calldata config) external returns (uint16 marketId);

    /**
     * @notice Sets the status of a market.
     * @dev Risk admin only. DELISTED needs the market to hold no live positions.
     * @param marketId The market to transition.
     * @param status The new status.
     */
    function setStatus(uint16 marketId, MarketStatus status) external;

    /**
     * @notice Emergency-pauses markets.
     * @dev Operator only and one-directional: ACTIVE or REDUCE_ONLY → PAUSED. A market already
     *      paused is skipped, so one paused market does not fail the batch.
     * @param marketIds The markets to pause.
     */
    function pauseMarkets(uint16[] calldata marketIds) external;

    /**
     * @notice Updates the margin risk parameters of markets, in order. MMR and BMR follow IMR
     *         through the factors, and every change applies to open positions immediately.
     * @dev Operator or risk admin. Bounds, from MarginRiskLib: 0.2% ≤ imr ≤ 100% (500x to 1x
     *      leverage), 0.1 ≤ mmrFactor ≤ 1, 0.05 ≤ bmrFactor ≤ mmrFactor. The resulting MMR may
     *      not fall below the market's commission cap: lower the cap first.
     * @param updates The new parameters, one entry per market.
     */
    function setRiskParams(RiskParamsUpdate[] calldata updates) external;

    /**
     * @notice Updates the liquidation penalty rate of a market.
     * @dev Risk admin only. At most MAX_LIQ_PENALTY.
     * @param marketId The market to update.
     * @param liqPenaltyRate The new liquidation penalty rate.
     */
    function setLiqPenaltyRate(uint16 marketId, uint64 liqPenaltyRate) external;

    /**
     * @notice Updates the commission cap of a market.
     * @dev Risk admin only. At most MAX_COMMISSION and at most the market's MMR.
     * @param marketId The market to update.
     * @param maxCommission The new commission cap.
     */
    function setMaxCommission(uint16 marketId, uint64 maxCommission) external;

    /**
     * @notice Updates the open-interest caps of a market.
     * @dev Risk admin only.
     * @param marketId The market to update.
     * @param maxOINotionalLong The new long OI cap.
     * @param maxOINotionalShort The new short OI cap.
     */
    function setOiCaps(uint16 marketId, uint128 maxOINotionalLong, uint128 maxOINotionalShort) external;

    /**
     * @notice Updates the accrual caps of a market.
     * @dev Risk admin only. Each cap is at most its ceiling: MAX_FUNDING_RATE, MAX_FUNDING_MARKUP,
     *      MAX_BORROW_RATE, MAX_ROLL_PER_UNIT and MAX_DIV_PER_UNIT.
     * @param marketId The market to update.
     * @param caps The new caps.
     */
    function setAccrualCaps(uint16 marketId, AccrualCaps calldata caps) external;

    /**
     * @notice Updates the step size and the min size of a market. Positions and intents are not
     *         rescaled: both sizes are in current units and a split leaves them unchanged.
     * @dev Risk admin only. The min size is a multiple of the step size.
     * @param marketId The market to update.
     * @param stepSize The new step size; 0 = no step.
     * @param minSize The new min size; 0 = no minimum.
     */
    function setSizeRules(uint16 marketId, uint96 stepSize, uint96 minSize) external;

    /**
     * @notice Sets the PositionManager. Owner only.
     * @param positionManager The new PositionManager address.
     */
    function setPositionManager(address positionManager) external;

    /**
     * @notice Sets the LPEquity contract, the only caller of applyMark. Owner only.
     * @param lpEquity The new LPEquity address.
     */
    function setLPEquity(address lpEquity) external;

    /**
     * @notice Charges funding entries into the indices, in order: the long side settles
     *         (rate − markup) × usdPrice and the short side (−rate − markup) × usdPrice per
     *         current unit. abs(rate) is bounded by the market's maxFundingRate and the markup
     *         by its maxFundingMarkup; a zero usdPrice reverts. Operator only, listed markets
     *         only.
     * @param updates The entries to apply.
     */
    function pushFunding(FundingUpdate[] calldata updates) external;

    /**
     * @notice Pushes roll entries into the indices, in order: rollPerUnit per current unit
     *         is added to the long index and subtracted from the short index. abs(rollPerUnit)
     *         is bounded by the market's maxRollPerUnit times its stored mark. Operator only,
     *         listed markets only.
     * @param updates The entries to apply.
     */
    function pushRoll(RollUpdate[] calldata updates) external;

    /**
     * @notice Charges borrow entries into the short index, in order: shortRate × usdPrice
     *         per current unit. A positive shortRate reverts, as does one below minus the
     *         market's maxBorrowRate or a zero usdPrice. Longs are untouched. Operator only,
     *         listed markets only.
     * @param updates The entries to apply.
     */
    function pushBorrow(BorrowUpdate[] calldata updates) external;

    /**
     * @notice Pushes dividend entries into the indices, in order: each side's amount per
     *         current unit is added to its index. A negative divPerUnitLong reverts, as does
     *         a pair summing above zero or an amount beyond the market's maxDivPerUnit times
     *         its stored mark. Operator only, listed markets only.
     * @param updates The entries to apply.
     */
    function pushDividend(DividendUpdate[] calldata updates) external;

    /**
     * @notice Adds adjustments into the indices, in order, to correct entries already
     *         pushed. Only positions open across the adjustment settle it:
     *         one settled in between keeps the original entry, and one opened in between
     *         bears the adjustment alone. Security admin only, listed markets only. No cap
     *         applies to the deltas.
     * @param adjustments The adjustments to apply.
     */
    function adjustAccruals(AccrualAdjustment[] calldata adjustments) external;

    /**
     * @notice Applies a split: rescales the split factor by the ratio (e.g. 2e18 = 2-for-1).
     *         Open interest is in base units and does not move; positions catch up on their
     *         next settle. Operator only.
     * @param marketId The market that split.
     * @param ratio The split ratio.
     */
    function pushSplit(uint16 marketId, uint256 ratio) external;

    /**
     * @notice Applies the book delta of one position mutation. The market is first refreshed
     *         at the touch's mark and fx, unless the stored mark is more recent; then the
     *         price part of the delta joins the market's unrealized PnL at the stored mark and
     *         bookValue moves by minus its USD value at the stored fx, the accrual part moves
     *         bookValue at the live indices, the open interest absorbs the base deltas, and the
     *         live position count moves by the delta's livePositions.
     *         A side that grows is checked against its cap in USD at the touch's mark and fx;
     *         a side that would go below zero reverts. Callable by the PositionManager.
     * @param marketId The market whose book changed.
     * @param delta The signed change of the record's footprint.
     * @param mark The mark the touch was priced at.
     */
    function updateBook(uint16 marketId, BookDelta calldata delta, Mark calldata mark) external;

    /**
     * @notice Applies the book delta of one position settle, a touch that moves no size: the
     *         same bookkeeping as updateBook at the stored mark and fx, with no refresh and
     *         no cap check. A settle can only shed split dust, never add base units; a delta
     *         that adds to a side reverts SettleAddsBase. Callable by the PositionManager.
     * @param marketId The market whose book changed.
     * @param delta The signed change of the record's footprint.
     */
    function settleBook(uint16 marketId, BookDelta calldata delta) external;

    /**
     * @notice Revalues a market at a new mark and fx: moves its unrealized PnL by the net
     *         exposure times the change of the mark, values it in USD at the new fx,
     *         then stores the mark, the fx and the timestamp. A move of fx alone moves
     *         bookValue too, which is how a closed market's frozen mark keeps a live USD value.
     *         A mark older than the stored one is skipped with its fx. Reverts ZeroPrice or
     *         ZeroFx on a zero input. Callable by LPEquity.
     * @param marketId The market revalued.
     * @param mark The mark to apply.
     * @return applied True when the mark was stored; false when the stored mark is more recent.
     */
    function applyMark(uint16 marketId, Mark calldata mark) external returns (bool applied);

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice Checks whether a market is a live listing.
     * @param marketId The market to check.
     * @return True if the market's status is not NONE or DELISTED.
     */
    function isListed(uint16 marketId) external view returns (bool);

    /**
     * @notice Returns the lifecycle status of a market.
     * @param marketId The market to query.
     * @return The current MarketStatus.
     */
    function statusOf(uint16 marketId) external view returns (MarketStatus);

    /**
     * @notice Returns the margin risk ratios of a market. MMR and BMR are derived from IMR and the
     *         stored factors, rounded up; 0 < bmr ≤ mmr ≤ imr. All zero for an unlisted market.
     * @param marketId The market to query.
     * @return imrFraction The initial margin ratio.
     * @return mmrFraction The maintenance margin ratio.
     * @return bmrFraction The backstop margin ratio.
     */
    function riskParamsOf(uint16 marketId)
        external
        view
        returns (uint64 imrFraction, uint64 mmrFraction, uint64 bmrFraction);

    /**
     * @notice riskParamsOf for several markets in one call.
     * @param marketIds The markets to query.
     * @return The risk ratios, one entry per id in the order given.
     */
    function riskParamsFor(uint16[] calldata marketIds) external view returns (RiskParams[] memory);

    /**
     * @notice Returns the liquidation penalty rate of a market.
     * @param marketId The market to query.
     * @return liqPenaltyRate The market's liquidation penalty rate.
     */
    function liqPenaltyOf(uint16 marketId) external view returns (uint64 liqPenaltyRate);

    /**
     * @notice Returns the commission cap of a market.
     * @param marketId The market to query.
     * @return maxCommission The highest commission rate a trade in the market may be charged.
     */
    function maxCommissionOf(uint16 marketId) external view returns (uint64 maxCommission);

    /**
     * @notice Returns the size rules of a market.
     * @param marketId The market to query.
     * @return stepSize The step size; 0 = no step.
     * @return minSize The min size; 0 = no minimum.
     */
    function sizeRulesOf(uint16 marketId) external view returns (uint96 stepSize, uint96 minSize);

    /**
     * @notice Returns the full stored configuration of a market.
     * @param marketId The market to query.
     * @return The complete MarketConfig.
     */
    function configOf(uint16 marketId) external view returns (MarketConfig memory);

    /**
     * @notice Returns the number of markets ever listed.
     * @return The lifetime market count.
     */
    function marketCount() external view returns (uint256);

    /**
     * @notice Returns the number of live listings: markets listed and not delisted.
     * @return The listed count.
     */
    function listedCount() external view returns (uint256);

    /**
     * @notice Returns the full state of a market.
     * @param marketId The market to query.
     * @return The complete MarketState.
     */
    function stateOf(uint16 marketId) external view returns (MarketState memory);

    /**
     * @notice Returns the current split factor of a market.
     * @param marketId The market to query.
     * @return The split factor.
     */
    function splitFactorOf(uint16 marketId) external view returns (uint128);

    /**
     * @notice Returns the indices and split factor positions settle against. Reverts for an
     *         unknown or delisted market.
     * @param marketId The market to query.
     * @return The indices and split factor.
     */
    function accrualOf(uint16 marketId) external view returns (Accrual memory);

    /**
     * @notice Returns the indices and split factor of several markets in one call.
     * @param marketIds The markets to query.
     * @return The indices and split factors, one entry per id in the order given.
     */
    function accrualsOf(uint16[] calldata marketIds) external view returns (Accrual[] memory);

    /**
     * @notice Returns the LP's unrealized value in USD over every market at the
     *         stored marks, the stored fx and the live indices, as cash × BOOK_SCALE: the sum
     *         over markets of minus the unrealized PnL × fx, floored per market, minus the sum
     *         over live positions of base units × (index − accrual snapshot) × 1e18. Kept as a
     *         running total, exact after every touch and every push; the stored marks and fx
     *         decide how fresh the price term is.
     * @return The book value.
     */
    function bookValue() external view returns (int256);

    /**
     * @notice Returns the scale of bookValue above wad cash: units × price × split, 1e36.
     * @return The scale: 1e36.
     */
    function BOOK_SCALE() external view returns (uint256);

    /**
     * @notice Returns the PositionManager address.
     * @return The PositionManager address.
     */
    function positionManager() external view returns (address);

    /**
     * @notice Returns the LPEquity address.
     * @return The LPEquity address.
     */
    function lpEquity() external view returns (address);
}
