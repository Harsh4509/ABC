// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {RoleBase} from "./RoleBase.sol";
import {
    IMarketRegistry,
    MAX_BORROW_RATE,
    MAX_COMMISSION,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_LIQ_PENALTY,
    MAX_ROLL_PER_UNIT,
    SPLIT_ONE
} from "./interfaces/IMarketRegistry.sol";
import {AccrualLib} from "./libraries/AccrualLib.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {MarginRiskLib} from "./libraries/MarginRiskLib.sol";

/**
 * @notice The market registry: each market's configuration (margin ratios, caps, size rules)
 *         and its state: the status, the accrual indices and split factor positions settle
 *         against, the open interest per side and the book valued at the last applied mark
 *         and fx. The operator pushes funding, roll, borrow, dividend and split entries, the
 *         PositionManager reports every position touch and LPEquity applies marks. bookValue
 *         is the LP's unrealized value over every market, kept as a running total.
 */
contract MarketRegistry is IMarketRegistry, RoleBase {
    using AccrualLib for MarketState;
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // bookValue is cash (1e18) × BOOK_SCALE: units (1e18) × price (1e18) × split factor (1e18)
    uint256 public constant BOOK_SCALE = 1e36;

    // next market id
    uint16 public nextMarketId;
    // market configs
    mapping(uint16 marketId => MarketConfig config) internal _markets;
    // market state
    mapping(uint16 marketId => MarketState state) internal _states;
    // all market ids
    uint16[] internal _allMarketIds;
    address public positionManager;
    address public lpEquity;
    // markets listed and not delisted
    uint256 public listedCount;
    // the LP's unrealized value in USD over every market: minus each market's unrealized PnL at
    // its stored mark and fx, minus the traders' accrual gains at the live indices
    int256 public bookValue;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    /// @dev Restricts the function to the position manager.
    modifier onlyPositionManager() {
        _checkPositionManager();
        _;
    }

    /// @dev Restricts the function to LPEquity.
    modifier onlyLPEquity() {
        _checkLPEquity();
        _;
    }

    /// @dev Requires `marketId` to be a listed market that is not delisted.
    modifier onlyListedMarket(uint16 marketId) {
        _requireListed(marketId);
        _;
    }

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the MarketRegistry. Market ids start at 1.
     * @param owner_ The owner.
     */
    function initialize(address owner_) external initializer {
        __RoleBase_init(owner_);
        // starts at 1
        nextMarketId = 1;
    }

    /* ============================================================ */
    /* ======================= Admin Functions ================= */
    /* ============================================================ */

    /// @inheritdoc IMarketRegistry
    function listMarket(MarketConfig calldata config) external onlyRiskAdmin returns (uint16 marketId) {
        if (!MarginRiskLib.isValid(config.imrFraction, config.mmrFactor, config.bmrFactor)) {
            revert InvalidRiskParams();
        }
        if (config.liqPenaltyRate > MAX_LIQ_PENALTY) revert ParamOutOfBounds();
        _requireCommissionWithinBounds(config.maxCommission, config.imrFraction, config.mmrFactor);
        _requireCapsWithinCeilings(config.accrualCaps);
        _requireValidSizeRules(config.stepSize, config.minSize);
        if (bytes(config.name).length == 0) revert EmptyMarketName();

        marketId = nextMarketId;
        nextMarketId = marketId + 1;

        _markets[marketId] = config;
        _allMarketIds.push(marketId);
        ++listedCount;

        MarketState storage marketState = _states[marketId];
        // forge-lint: disable-next-line(unsafe-typecast)
        marketState.splitFactor = uint128(SPLIT_ONE);
        marketState.status = MarketStatus.ACTIVE;

        emit MarketListed(marketId, config);
    }

    /// @inheritdoc IMarketRegistry
    function setStatus(uint16 marketId, MarketStatus status) external onlyRiskAdmin onlyListedMarket(marketId) {
        MarketStatus from = _states[marketId].status;
        if (status == MarketStatus.NONE || status == from) revert InvalidStatusTransition(from, status);
        if (status == MarketStatus.DELISTED) {
            uint256 live = _states[marketId].livePositions;
            if (live != 0) revert MarketHasPositions(marketId, live);
            --listedCount;
        }

        _states[marketId].status = status;
        emit StatusSet(marketId, from, status);
    }

    /// @inheritdoc IMarketRegistry
    function pauseMarkets(uint16[] calldata marketIds) external onlyOperator {
        uint256 len = marketIds.length;
        for (uint256 i; i < len; ++i) {
            uint16 marketId = marketIds[i];
            _requireListed(marketId);
            MarketStatus from = _states[marketId].status;
            // a no-op on a paused market, so a batch succeeds whatever is already paused
            if (from == MarketStatus.PAUSED) continue;

            _states[marketId].status = MarketStatus.PAUSED;
            emit StatusSet(marketId, from, MarketStatus.PAUSED);
        }
    }

    /**
     * @inheritdoc IMarketRegistry
     * @dev Intentionally with no limit on tightening: the bounds stop the caller loosening
     *      margin, but it can raise IMR or the factors far enough to put open accounts into
     *      liquidation or backstop at once. The operator and the risk admin are trusted with that.
     */
    function setRiskParams(RiskParamsUpdate[] calldata updates) external onlyOperatorOrRiskAdmin {
        uint256 len = updates.length;
        for (uint256 i; i < len; ++i) {
            RiskParamsUpdate calldata u = updates[i];
            _requireListed(u.marketId);
            MarketConfig storage marketConfig = _markets[u.marketId];
            if (!MarginRiskLib.isValid(u.imrFraction, u.mmrFactor, u.bmrFactor)) revert InvalidRiskParams();
            _requireCommissionWithinBounds(marketConfig.maxCommission, u.imrFraction, u.mmrFactor);
            marketConfig.imrFraction = u.imrFraction;
            marketConfig.mmrFactor = u.mmrFactor;
            marketConfig.bmrFactor = u.bmrFactor;
            emit MarginRiskParamsSet(u.marketId, u.imrFraction, u.mmrFactor, u.bmrFactor);
        }
    }

    /// @inheritdoc IMarketRegistry
    function setLiqPenaltyRate(uint16 marketId, uint64 liqPenaltyRate)
        external
        onlyRiskAdmin
        onlyListedMarket(marketId)
    {
        MarketConfig storage marketConfig = _markets[marketId];
        if (liqPenaltyRate > MAX_LIQ_PENALTY) revert ParamOutOfBounds();
        marketConfig.liqPenaltyRate = liqPenaltyRate;
        emit LiqPenaltyRateSet(marketId, liqPenaltyRate);
    }

    /// @inheritdoc IMarketRegistry
    function setMaxCommission(uint16 marketId, uint64 maxCommission) external onlyRiskAdmin onlyListedMarket(marketId) {
        MarketConfig storage marketConfig = _markets[marketId];
        _requireCommissionWithinBounds(maxCommission, marketConfig.imrFraction, marketConfig.mmrFactor);
        marketConfig.maxCommission = maxCommission;
        emit MaxCommissionSet(marketId, maxCommission);
    }

    /// @inheritdoc IMarketRegistry
    function setOiCaps(uint16 marketId, uint128 maxOINotionalLong, uint128 maxOINotionalShort)
        external
        onlyRiskAdmin
        onlyListedMarket(marketId)
    {
        MarketConfig storage marketConfig = _markets[marketId];
        marketConfig.maxOINotionalLong = maxOINotionalLong;
        marketConfig.maxOINotionalShort = maxOINotionalShort;
        emit OiCapsSet(marketId, maxOINotionalLong, maxOINotionalShort);
    }

    /// @inheritdoc IMarketRegistry
    function setAccrualCaps(uint16 marketId, AccrualCaps calldata caps)
        external
        onlyRiskAdmin
        onlyListedMarket(marketId)
    {
        _requireCapsWithinCeilings(caps);
        _markets[marketId].accrualCaps = caps;
        emit AccrualCapsSet(marketId, caps);
    }

    /// @inheritdoc IMarketRegistry
    function setSizeRules(uint16 marketId, uint96 stepSize, uint96 minSize)
        external
        onlyRiskAdmin
        onlyListedMarket(marketId)
    {
        _requireValidSizeRules(stepSize, minSize);
        MarketConfig storage marketConfig = _markets[marketId];
        marketConfig.stepSize = stepSize;
        marketConfig.minSize = minSize;
        emit SizeRulesSet(marketId, stepSize, minSize);
    }

    /// @inheritdoc IMarketRegistry
    function setPositionManager(address positionManager_) external onlyOwner {
        if (positionManager_ == address(0)) revert ZeroAddress();
        positionManager = positionManager_;
        emit PositionManagerSet(positionManager_);
    }

    /// @inheritdoc IMarketRegistry
    function setLPEquity(address lpEquity_) external onlyOwner {
        if (lpEquity_ == address(0)) revert ZeroAddress();
        lpEquity = lpEquity_;
        emit LPEquitySet(lpEquity_);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc IMarketRegistry
    function pushFunding(FundingUpdate[] calldata updates) external onlyOperator {
        uint256 len = updates.length;
        int256 accrualGain;
        for (uint256 i; i < len; ++i) {
            FundingUpdate calldata u = updates[i];
            _requireListed(u.marketId);
            AccrualCaps storage caps = _markets[u.marketId].accrualCaps;
            if (SignedMath.abs(u.rate) > caps.maxFundingRate) revert AccrualCapExceeded(u.marketId);
            if (u.markup > caps.maxFundingMarkup) revert AccrualCapExceeded(u.marketId);
            if (u.usdPrice == 0) revert ZeroPrice(u.marketId);

            (int256 deltaLong, int256 deltaShort) = _states[u.marketId].pushFunding(u.rate, u.markup, u.usdPrice);
            accrualGain += _accrualGain(_states[u.marketId], deltaLong, deltaShort);
            emit FundingPushed(u.marketId, u.rate, u.markup, u.usdPrice, deltaLong, deltaShort);
        }
        _settleBook(accrualGain);
    }

    /// @inheritdoc IMarketRegistry
    function pushRoll(RollUpdate[] calldata updates) external onlyOperator {
        uint256 len = updates.length;
        int256 accrualGain;
        for (uint256 i; i < len; ++i) {
            RollUpdate calldata u = updates[i];
            _requireListed(u.marketId);
            uint256 bound = _perUnitCap(u.marketId, _markets[u.marketId].accrualCaps.maxRollPerUnit);
            if (SignedMath.abs(u.rollPerUnit) > bound) revert AccrualCapExceeded(u.marketId);

            (int256 deltaLong, int256 deltaShort) = _states[u.marketId].pushRoll(u.rollPerUnit);
            accrualGain += _accrualGain(_states[u.marketId], deltaLong, deltaShort);
            emit RollPushed(u.marketId, u.rollPerUnit, deltaLong, deltaShort);
        }
        _settleBook(accrualGain);
    }

    /// @inheritdoc IMarketRegistry
    function pushBorrow(BorrowUpdate[] calldata updates) external onlyOperator {
        uint256 len = updates.length;
        int256 accrualGain;
        for (uint256 i; i < len; ++i) {
            BorrowUpdate calldata u = updates[i];
            _requireListed(u.marketId);
            if (u.shortRate > 0) revert PositiveBorrowRate(u.marketId);
            if (SignedMath.abs(u.shortRate) > _markets[u.marketId].accrualCaps.maxBorrowRate) {
                revert AccrualCapExceeded(u.marketId);
            }
            if (u.usdPrice == 0) revert ZeroPrice(u.marketId);

            int256 deltaShort = _states[u.marketId].pushBorrow(u.shortRate, u.usdPrice);
            accrualGain += _accrualGain(_states[u.marketId], 0, deltaShort);
            emit BorrowPushed(u.marketId, u.shortRate, u.usdPrice, deltaShort);
        }
        _settleBook(accrualGain);
    }

    /// @inheritdoc IMarketRegistry
    function pushDividend(DividendUpdate[] calldata updates) external onlyOperator {
        uint256 len = updates.length;
        int256 accrualGain;
        for (uint256 i; i < len; ++i) {
            DividendUpdate calldata u = updates[i];
            _requireListed(u.marketId);
            if (u.divPerUnitLong < 0 || u.divPerUnitLong + u.divPerUnitShort > 0) revert InvalidDividend(u.marketId);
            uint256 bound = _perUnitCap(u.marketId, _markets[u.marketId].accrualCaps.maxDivPerUnit);
            if (u.divPerUnitLong.toUint256() > bound || SignedMath.abs(u.divPerUnitShort) > bound) {
                revert AccrualCapExceeded(u.marketId);
            }

            (int256 deltaLong, int256 deltaShort) =
                _states[u.marketId].pushDividend(u.divPerUnitLong, u.divPerUnitShort);
            accrualGain += _accrualGain(_states[u.marketId], deltaLong, deltaShort);
            emit DividendPushed(u.marketId, u.divPerUnitLong, u.divPerUnitShort, deltaLong, deltaShort);
        }
        _settleBook(accrualGain);
    }

    /// @inheritdoc IMarketRegistry
    function adjustAccruals(AccrualAdjustment[] calldata adjustments) external onlySecurityAdmin {
        uint256 len = adjustments.length;
        int256 accrualGain;
        for (uint256 i; i < len; ++i) {
            AccrualAdjustment calldata a = adjustments[i];
            _requireListed(a.marketId);
            if (a.deltaLong == 0 && a.deltaShort == 0) revert EmptyAdjustment(a.marketId);

            _states[a.marketId].adjust(a.deltaLong, a.deltaShort);
            accrualGain += _accrualGain(_states[a.marketId], a.deltaLong, a.deltaShort);
            emit AccrualAdjusted(a.marketId, a.target, a.deltaLong, a.deltaShort, a.message);
        }
        _settleBook(accrualGain);
    }

    /// @inheritdoc IMarketRegistry
    function pushSplit(uint16 marketId, uint256 ratio) external onlyOperator onlyListedMarket(marketId) {
        if (ratio == 0) revert ZeroRatio();
        MarketState storage marketState = _states[marketId];
        uint128 newSplitFactor = marketState.pushSplit(ratio);
        if (newSplitFactor == 0) revert ZeroRatio();
        emit SplitPushed(marketId, ratio, newSplitFactor);
    }

    /// @inheritdoc IMarketRegistry
    function updateBook(uint16 marketId, BookDelta calldata delta, Mark calldata mark)
        external
        onlyPositionManager
        onlyListedMarket(marketId)
    {
        MarketState storage marketState = _states[marketId];
        _applyMark(marketId, marketState, mark);
        _applyBookDelta(marketId, marketState, delta);

        // caps are USD notional at the touch's own mark and fx
        if (delta.baseLong > 0) {
            _checkOiCap(
                marketId, marketState.openInterestLong, _markets[marketId].maxOINotionalLong, mark.price, mark.fx
            );
        }
        if (delta.baseShort > 0) {
            _checkOiCap(
                marketId, marketState.openInterestShort, _markets[marketId].maxOINotionalShort, mark.price, mark.fx
            );
        }
        if (delta.livePositions != 0) {
            int256 live = int256(uint256(marketState.livePositions)) + delta.livePositions;
            marketState.livePositions = live.toUint256().toUint64();
        }
    }

    /// @inheritdoc IMarketRegistry
    function settleBook(uint16 marketId, BookDelta calldata delta)
        external
        onlyPositionManager
        onlyListedMarket(marketId)
    {
        if (delta.baseLong > 0 || delta.baseShort > 0) revert SettleAddsBase(marketId);
        _applyBookDelta(marketId, _states[marketId], delta);
    }

    /// @inheritdoc IMarketRegistry
    function applyMark(uint16 marketId, Mark calldata mark)
        external
        onlyLPEquity
        onlyListedMarket(marketId)
        returns (bool applied)
    {
        applied = _applyMark(marketId, _states[marketId], mark);
        emit BookValueUpdated(bookValue);
    }

    /* ============================================================ */
    /* ====================== View Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IMarketRegistry
    function statusOf(uint16 marketId) external view returns (MarketStatus) {
        return _states[marketId].status;
    }

    /// @inheritdoc IMarketRegistry
    function riskParamsOf(uint16 marketId)
        external
        view
        returns (uint64 imrFraction, uint64 mmrFraction, uint64 bmrFraction)
    {
        RiskParams memory params = _riskParams(marketId);
        return (params.imrFraction, params.mmrFraction, params.bmrFraction);
    }

    /// @inheritdoc IMarketRegistry
    function riskParamsFor(uint16[] calldata marketIds) external view returns (RiskParams[] memory params) {
        uint256 n = marketIds.length;
        params = new RiskParams[](n);
        for (uint256 i; i < n; ++i) {
            params[i] = _riskParams(marketIds[i]);
        }
    }

    /// @inheritdoc IMarketRegistry
    function liqPenaltyOf(uint16 marketId) external view returns (uint64 liqPenaltyRate) {
        return _markets[marketId].liqPenaltyRate;
    }

    /// @inheritdoc IMarketRegistry
    function maxCommissionOf(uint16 marketId) external view returns (uint64 maxCommission) {
        return _markets[marketId].maxCommission;
    }

    /// @inheritdoc IMarketRegistry
    function sizeRulesOf(uint16 marketId) external view returns (uint96 stepSize, uint96 minSize) {
        MarketConfig storage marketConfig = _markets[marketId];
        return (marketConfig.stepSize, marketConfig.minSize);
    }

    /// @inheritdoc IMarketRegistry
    function configOf(uint16 marketId) external view returns (MarketConfig memory) {
        return _markets[marketId];
    }

    /// @inheritdoc IMarketRegistry
    function marketCount() external view returns (uint256) {
        return _allMarketIds.length;
    }

    /// @inheritdoc IMarketRegistry
    function stateOf(uint16 marketId) external view returns (MarketState memory) {
        return _states[marketId];
    }

    /// @inheritdoc IMarketRegistry
    function splitFactorOf(uint16 marketId) external view returns (uint128) {
        return _states[marketId].splitFactor;
    }

    /// @inheritdoc IMarketRegistry
    function accrualOf(uint16 marketId) external view onlyListedMarket(marketId) returns (Accrual memory) {
        return _states[marketId].accrual();
    }

    /// @inheritdoc IMarketRegistry
    function accrualsOf(uint16[] calldata marketIds) external view returns (Accrual[] memory accruals) {
        uint256 n = marketIds.length;
        accruals = new Accrual[](n);
        for (uint256 i; i < n; ++i) {
            accruals[i] = _states[marketIds[i]].accrual();
        }
    }

    /// @inheritdoc IMarketRegistry
    function isListed(uint16 marketId) public view returns (bool) {
        MarketStatus s = _states[marketId].status;
        // DELISTED is a tombstone: a delisted market is not a market anymore
        return s != MarketStatus.NONE && s != MarketStatus.DELISTED;
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @dev Reverts when any accrual cap exceeds its ceiling.
     * @param caps The caps to check.
     */
    function _requireCapsWithinCeilings(AccrualCaps calldata caps) internal pure {
        if (
            caps.maxFundingRate > MAX_FUNDING_RATE || caps.maxFundingMarkup > MAX_FUNDING_MARKUP
                || caps.maxBorrowRate > MAX_BORROW_RATE || caps.maxRollPerUnit > MAX_ROLL_PER_UNIT
                || caps.maxDivPerUnit > MAX_DIV_PER_UNIT
        ) revert ParamOutOfBounds();
    }

    /**
     * @dev Reverts when the min size is not a multiple of the step size. Without a step any
     *      min size is valid.
     * @param stepSize The step size to check.
     * @param minSize The min size to check.
     */
    function _requireValidSizeRules(uint96 stepSize, uint96 minSize) internal pure {
        if (stepSize != 0 && minSize % stepSize != 0) revert InvalidSizeRules();
    }

    /**
     * @dev A fraction of the market's stored mark in USD, in cash per current unit; zero until
     *      the first mark is applied. Roll and dividend entries are USD per unit, so the bound
     *      is the stored quote-currency mark at the stored fx. Every step floors: a bound is
     *      never looser than the exact value.
     * @param marketId The market whose stored mark and fx are read.
     * @param fraction The fraction of the mark, 1e18.
     * @return The bound in USD per current unit, 1e18.
     */
    function _perUnitCap(uint16 marketId, uint256 fraction) internal view returns (uint256) {
        MarketState storage marketState = _states[marketId];
        uint256 storedMark = uint256(marketState.markValue) / marketState.splitFactor;
        return Math.mulDiv(storedMark, marketState.fx, SPLIT_ONE) * fraction / SPLIT_ONE;
    }

    /**
     * @notice A market's risk ratios, MMR and BMR derived from IMR and the stored factors.
     * @param marketId The market to read.
     * @return params The risk ratios, all zero for an unlisted market.
     */
    function _riskParams(uint16 marketId) internal view returns (RiskParams memory params) {
        MarketConfig storage marketConfig = _markets[marketId];
        params.imrFraction = marketConfig.imrFraction;
        params.mmrFraction = MarginRiskLib.derive(params.imrFraction, marketConfig.mmrFactor);
        params.bmrFraction = MarginRiskLib.derive(params.imrFraction, marketConfig.bmrFactor);
    }

    /**
     * @dev Reverts unless the caller is the position manager. Out of the modifier, like the
     *      role checks in RoleBase, so it is stored once.
     */
    function _checkPositionManager() internal view {
        if (msg.sender != positionManager) revert NotPositionManager();
    }

    /// @dev Reverts unless the caller is LPEquity.
    function _checkLPEquity() internal view {
        if (msg.sender != lpEquity) revert NotLPEquity();
    }

    /**
     * @notice Reverts unless the market is a live listing.
     * @param marketId The market to check.
     */
    function _requireListed(uint16 marketId) internal view {
        MarketStatus status = _states[marketId].status;
        if (status == MarketStatus.NONE) revert UnknownMarket(marketId);
        if (status == MarketStatus.DELISTED) revert MarketDelisted(marketId);
    }

    /**
     * @notice Absorbs one record's footprint change into the market's book at the stored mark
     *         and fx: the price part joins the market's unrealized PnL, the accrual part moves
     *         bookValue at the live indices, and the open interest takes the base deltas. A
     *         side that would go below zero reverts; caps are the caller's concern. Emits
     *         BookValueUpdated.
     * @param marketId The market whose book changed.
     * @param marketState The market's state.
     * @param delta The signed change of the record's footprint.
     */
    function _applyBookDelta(uint16 marketId, MarketState storage marketState, BookDelta calldata delta) internal {
        // the touch's change to the market's unrealized PnL, in the quote currency at the stored
        // mark: its net size × the mark minus its cost basis. Valued in USD at the stored fx
        int256 netBase = delta.baseLong - delta.baseShort;
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 pnlDelta = netBase * int256(uint256(marketState.markValue)) - delta.costBasis * int256(SPLIT_ONE);
        _setUnrealizedPnl(marketState, marketState.unrealizedPnl + pnlDelta, marketState.fx);

        // the accrual part is USD already: the two sides at the live indices
        // forge-lint: disable-next-item(unsafe-typecast)
        bookValue -= (delta.baseLong
                * marketState.accLong
                - delta.accrualLong
                + delta.baseShort
                * marketState.accShort
                - delta.accrualShort) * int256(SPLIT_ONE);

        if (delta.baseLong != 0) {
            marketState.openInterestLong = _applyOiDelta(marketId, marketState.openInterestLong, delta.baseLong);
        }
        if (delta.baseShort != 0) {
            marketState.openInterestShort = _applyOiDelta(marketId, marketState.openInterestShort, delta.baseShort);
        }
        emit BookValueUpdated(bookValue);
    }

    /**
     * @notice Refreshes a market at a signed mark and fx: moves its unrealized PnL by the net
     *         exposure times the change of the mark value, values it in USD at the new fx,
     *         then stores the mark value, the fx and the timestamp. The two are one signed
     *         quote, so a mark older than the stored one is skipped together with its fx and
     *         bookValue never moves back to a staler mark or fx.
     * @param marketId The market revalued.
     * @param marketState The market's state.
     * @param mark The signed mark, quote currency at the current split scale, with its fx and
     *        bundle timestamp.
     * @return applied True when the mark and fx were stored.
     */
    function _applyMark(uint16 marketId, MarketState storage marketState, Mark calldata mark)
        internal
        returns (bool applied)
    {
        if (mark.price == 0) revert ZeroPrice(marketId);
        if (mark.fx == 0) revert ZeroFx(marketId);
        if (mark.timestamp < marketState.markAt) return false;

        uint192 newMarkValue = (mark.price * marketState.splitFactor).toUint192();
        int256 netBase = int256(uint256(marketState.openInterestLong)) - int256(uint256(marketState.openInterestShort));

        // the net trader exposure repriced at the new mark, in the quote currency
        int256 pnlDelta = netBase * (int256(uint256(newMarkValue)) - int256(uint256(marketState.markValue)));
        _setUnrealizedPnl(marketState, marketState.unrealizedPnl + pnlDelta, mark.fx.toUint192());

        marketState.markValue = newMarkValue;
        marketState.markAt = mark.timestamp;
        emit MarkApplied(marketId, mark.price, mark.fx, mark.timestamp);
        return true;
    }

    /**
     * @notice Sets a market's unrealized PnL and fx and moves the book value by the change of
     *         the LP's side of it in USD. The old USD value is recomputed from the stored pair
     *         with the same function that added it, so it cancels exactly and the book value
     *         cannot drift. The LP's side rounds toward −∞: its claim is never overstated. At
     *         fx = 1e18 the conversion is exact.
     * @param marketState The market's state.
     * @param newUnrealizedPnl The traders' unrealized price PnL after the change, quote-currency
     *        cash × BOOK_SCALE. Accruals never pass through it.
     * @param newFx The fx the market is valued at after the change.
     */
    function _setUnrealizedPnl(MarketState storage marketState, int256 newUnrealizedPnl, uint192 newFx) internal {
        // this market's price share of the global bookValue, before and after
        int256 oldMarketShare = CashLib.toUsd(-marketState.unrealizedPnl, marketState.fx);
        int256 newMarketShare = CashLib.toUsd(-newUnrealizedPnl, newFx);
        if (newMarketShare != oldMarketShare) bookValue = bookValue - oldMarketShare + newMarketShare;
        marketState.unrealizedPnl = newUnrealizedPnl;
        marketState.fx = newFx;
    }

    /**
     * @notice The traders' gain from one accrual entry over a market's open interest: each
     *         side's base units times the change of its index, as cash × BOOK_SCALE.
     * @param marketState The market's state.
     * @param deltaLong The signed change of the long index.
     * @param deltaShort The signed change of the short index.
     * @return The cash the entry moves to the traders, as cash × BOOK_SCALE.
     */
    function _accrualGain(MarketState storage marketState, int256 deltaLong, int256 deltaShort)
        internal
        view
        returns (int256)
    {
        // forge-lint: disable-next-item(unsafe-typecast)
        return (int256(uint256(marketState.openInterestLong))
                * deltaLong
                + int256(uint256(marketState.openInterestShort))
                * deltaShort) * int256(SPLIT_ONE);
    }

    /**
     * @notice Moves the book value by the cash a batch of entries moves to the traders and
     *         emits BookValueUpdated.
     * @param accrualGain The traders' summed gain from the entries, as cash × BOOK_SCALE.
     */
    function _settleBook(int256 accrualGain) internal {
        if (accrualGain != 0) bookValue -= accrualGain;
        emit BookValueUpdated(bookValue);
    }

    /**
     * @notice Reverts if a side's resulting USD notional exceeds its cap. Base units are
     *         brought to the current scale by the split factor, then valued at the mark and fx
     *         and rounded down, as the cap check was before fx: at fx = 1e18 it is unchanged.
     * @param marketId The market being checked.
     * @param newOi The side's open interest after the delta.
     * @param capNotional The side's cap, USD.
     * @param price The touch's mark at the current split scale, quote currency.
     * @param fx The touch's fx, 1e18.
     */
    function _checkOiCap(uint16 marketId, uint128 newOi, uint128 capNotional, uint256 price, uint256 fx) internal view {
        uint256 units = Math.mulDiv(newOi, _states[marketId].splitFactor, SPLIT_ONE);
        if (CashLib.notionalDown(units, price, fx) > capNotional) {
            revert OpenInterestCapExceeded(marketId);
        }
    }

    /**
     * @notice Applies a signed delta to a side's open interest. Every delta is the exact
     *         change of the sum over live positions, so a result below zero reverts.
     * @param marketId The market being updated.
     * @param currentOi The side's open interest before the delta.
     * @param delta The signed change.
     * @return newOi The side's open interest after the delta.
     */
    function _applyOiDelta(uint16 marketId, uint128 currentOi, int256 delta) internal pure returns (uint128 newOi) {
        int256 next = int256(uint256(currentOi)) + delta;
        if (next < 0) revert NegativeOpenInterest(marketId);
        newOi = next.toUint256().toUint128();
    }

    /**
     * @notice Reverts unless the commission cap is within MAX_COMMISSION and the market's MMR.
     * @dev A reduce frees MMR x notional of margin and pays at most the cap x notional, so with
     *      the cap at or below MMR a commission never lowers the health of a reducing account.
     * @param maxCommission The commission cap.
     * @param imrFraction The market's IMR.
     * @param mmrFactor The market's MMR factor.
     */
    function _requireCommissionWithinBounds(uint64 maxCommission, uint64 imrFraction, uint64 mmrFactor) internal pure {
        if (maxCommission > MAX_COMMISSION) revert ParamOutOfBounds();
        uint64 mmrFraction = MarginRiskLib.derive(imrFraction, mmrFactor);
        if (maxCommission > mmrFraction) revert CommissionAboveMmr(maxCommission, mmrFraction);
    }
}
