// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {ExecutorBase} from "./ExecutorBase.sol";
import {NonceLanes} from "./NonceLanes.sol";
import {Authority, MarginMode, SubStatus} from "./interfaces/IAccountManager.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "./interfaces/IMargin.sol";
import {IMarketRegistry} from "./interfaces/IMarketRegistry.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {PriceBundle} from "./interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    Commission,
    FundingIntent,
    ITradeExecutor,
    OrderType,
    RealizeIntent,
    SignedFundingIntent,
    SignedRealizeIntent,
    SignedTradeIntent,
    TimeInForce,
    TradeIntent
} from "./interfaces/ITradeExecutor.sol";
import {AccountLib} from "./libraries/AccountLib.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {IntentLib} from "./libraries/IntentLib.sol";
import {LaneState, NonceLib} from "./libraries/NonceLib.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";
import {SignatureLib} from "./libraries/SignatureLib.sol";

/**
 * @notice The trade door: trader-signed intents that trade a subaccount, fund it or realize a
 *         position's pending cashflow, executed by a keeper; trades and fundings against a
 *         signed price bundle, realizes without one.
 */
contract TradeExecutor is ExecutorBase, NonceLanes, EIP712Upgradeable, ITradeExecutor {
    using AccountLib for bytes32;
    using NonceLib for uint256;
    using NonceLib for LaneState;
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ========================== Types =========================== */
    /* ============================================================ */

    /**
     * @notice One fill of an intent, as sized and priced.
     * @param sizeBefore The position before the fill.
     * @param delta The signed size applied.
     * @param filled The intent's progress after the fill, in its own units, if the fill leaves
     *        it open; 0 = the intent is complete.
     * @param totalFilled The intent's total fill after this fill, in its own units, whether or
     *        not the intent is complete.
     * @param sNow The current split factor.
     * @param exec The exec price.
     * @param mark The signed mark, fx and bundle timestamp the fill is applied at.
     */
    struct Fill {
        int256 sizeBefore;
        int256 delta;
        uint128 filled;
        uint256 totalFilled;
        uint128 sNow;
        uint192 exec;
        IMarketRegistry.Mark mark;
    }

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // longest cancel delay, so a trader's own lane cancel always takes effect within an hour
    uint64 public constant MAX_CANCEL_DELAY = 1 hours;

    // trade intent cancellation delay
    uint64 public cancelDelay;
    // digest of the partially filled intent holding the lane's next sequence
    mapping(address signer => mapping(uint192 lane => bytes32 digest)) internal _inProgress;

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc ITradeExecutor
    function initialize(
        address owner_,
        address margin_,
        address accountManager_,
        address positionManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_,
        uint64 cancelDelay_
    ) external initializer {
        __ExecutorBase_init(
            owner_, margin_, accountManager_, positionManager_, marketRegistry_, pricingSigner_, maxBundleAge_
        );
        __EIP712_init(_EIP712Name(), _EIP712Version());
        _setCancelDelay(cancelDelay_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc ITradeExecutor
    function setCancelDelay(uint64 delay) external onlyRiskAdmin {
        _setCancelDelay(delay);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc ITradeExecutor
    function executeTradeIntent(
        SignedTradeIntent calldata signedIntent,
        PriceBundle calldata bundle,
        uint32 priceIndex,
        Commission calldata commission
    ) external onlyKeeper {
        TradeIntent calldata intent = signedIntent.intent;

        bytes32 digest = IntentLib.digest(intent, _domainSeparatorV4());
        _requireSignedBy(intent.signer, digest, signedIntent.sig);
        _verifyOrder(intent);
        _verifyAccount(intent.account, intent.signer);
        if (intent.version != 0) _requireLiveVersion(intent.account, intent.marketId, intent.version);
        uint128 filledBefore = _verifySequence(intent.signer, intent.nonce, digest);
        _verifyBundle(bundle);

        MarketQuote calldata px = _tradableQuote(bundle, priceIndex, intent.marketId);
        Fill memory fill = _sizeFill(intent, px.fillDelta, filledBefore);
        _priceFill(intent, px, bundle.timestamp, fill);
        _recordSequence(intent.signer, intent.nonce, digest, fill.filled);
        _applyFill(intent, bundle, fill, commission);

        emit IntentExecuted(
            ++opSeq, intent.account, intent.marketId, intent.signer, intent.nonce, fill.filled == 0, fill.totalFilled
        );
    }

    /// @inheritdoc ITradeExecutor
    function executeFundingIntent(SignedFundingIntent calldata signedIntent, PriceBundle calldata bundle)
        external
        onlyKeeper
    {
        FundingIntent calldata intent = signedIntent.intent;

        bytes32 digest = IntentLib.digest(intent, _domainSeparatorV4());
        _requireSignedBy(intent.signer, digest, signedIntent.sig);
        _verifyFunding(intent);
        _verifySequence(intent.signer, intent.nonce, digest);
        _verifyBundle(bundle);

        _recordSequence(intent.signer, intent.nonce, digest, 0);
        _applyFunding(intent, bundle);

        emit FundingExecuted(++opSeq, intent.account, intent.signer, intent.nonce);
    }

    /// @inheritdoc ITradeExecutor
    function executeRealizeIntent(SignedRealizeIntent calldata signedIntent) external onlyKeeper {
        RealizeIntent calldata intent = signedIntent.intent;

        bytes32 digest = IntentLib.digest(intent, _domainSeparatorV4());
        _requireSignedBy(intent.signer, digest, signedIntent.sig);
        _verifyAccount(intent.account, intent.signer);
        _requireLiveVersion(intent.account, intent.marketId, intent.version);
        _verifySequence(intent.signer, intent.nonce, digest);

        _recordSequence(intent.signer, intent.nonce, digest, 0);
        _applyRealize(intent);

        emit RealizeExecuted(++opSeq, intent.account, intent.marketId, intent.signer, intent.nonce);
    }

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /// @inheritdoc ITradeExecutor
    function inProgress(address signer, uint192 lane) external view returns (bytes32) {
        return _lanes[signer][lane].filled == 0 ? bytes32(0) : _inProgress[signer][lane];
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice The EIP-712 domain name, a constant.
     * @return The domain name.
     */
    function _EIP712Name() internal pure override returns (string memory) {
        return "OstiumTrade";
    }

    /**
     * @notice The EIP-712 domain version, a constant.
     * @return The domain version.
     */
    function _EIP712Version() internal pure override returns (string memory) {
        return "1";
    }

    /**
     * @dev A trader's lane cancel waits cancelDelay, so a keeper is not left holding a priced fill.
     * @return The delay, in seconds: cancelDelay.
     */
    function _laneCancelDelay() internal view override returns (uint64) {
        return cancelDelay;
    }

    /**
     * @notice Sets the cancel delay, at most MAX_CANCEL_DELAY.
     * @param delay The new cancel delay, in seconds.
     */
    function _setCancelDelay(uint64 delay) internal {
        if (delay > MAX_CANCEL_DELAY) revert CancelDelayTooLong(delay);
        cancelDelay = delay;
        emit CancelDelaySet(delay);
    }

    /**
     * @notice The EIP-712 signature over the digest is the signer's: their key (EOA, incl.
     *         EIP-7702) or ERC-1271.
     * @param signer The signer the intent names.
     * @param digest The EIP-712 digest the trader signed.
     * @param sig The trader's signature.
     */
    function _requireSignedBy(address signer, bytes32 digest, bytes calldata sig) internal view {
        if (!SignatureLib.isValidSignatureNow(signer, digest, sig)) revert BadIntentSignature();
    }

    /* ---------------------------- order ------------------------- */

    /**
     * @notice Verifies the order has the shape its type requires and is inside its window: the
     *         reserved fields empty, the type's row, a trigger or none, a bound required or free,
     *         taking or resting, reducing.
     * @param intent The order being filled.
     */
    function _verifyOrder(TradeIntent calldata intent) internal view {
        if (intent.reserved != 0 || intent.reservedData != 0) revert ReservedNotZero();
        OrderType orderType = intent.orderType;
        if (orderType == OrderType.MARKET) {
            _requireNoTrigger(intent);
            _requireIoc(intent);
        } else if (orderType == OrderType.LIMIT) {
            _requireNoTrigger(intent);
            _requireBound(intent);
        } else if (orderType == OrderType.STOP_MARKET) {
            _requireTrigger(intent);
            _requireIoc(intent);
        } else if (orderType == OrderType.STOP_LIMIT) {
            _requireTrigger(intent);
            _requireBound(intent);
            _requireGtc(intent);
        } else if (orderType == OrderType.SL_MARKET) {
            _requireTrigger(intent);
            _requireIoc(intent);
            _requireReduces(intent);
        } else if (orderType == OrderType.SL_LIMIT) {
            _requireTrigger(intent);
            _requireBound(intent);
            _requireGtc(intent);
            _requireReduces(intent);
        } else if (orderType == OrderType.TP_MARKET) {
            _requireTrigger(intent);
            _requireIoc(intent);
            _requireReduces(intent);
        } else if (orderType == OrderType.TP_LIMIT) {
            _requireTrigger(intent);
            _requireBound(intent);
            _requireGtc(intent);
            _requireReduces(intent);
        } else {
            revert InvalidIntent();
        }
        _requireInWindow(intent.notBefore, intent.validUntil);
    }

    /**
     * @notice An unconditional order is live on arrival: no trigger.
     * @param intent The order being filled.
     */
    function _requireNoTrigger(TradeIntent calldata intent) internal pure {
        if (intent.triggerPrice != 0) revert InvalidIntent();
    }

    /**
     * @notice A conditional order arms at a trigger.
     * @param intent The order being filled.
     */
    function _requireTrigger(TradeIntent calldata intent) internal pure {
        if (intent.triggerPrice == 0) revert InvalidIntent();
    }

    /**
     * @notice A limit order's bound is its limit: nonzero.
     * @param intent The order being filled.
     */
    function _requireBound(TradeIntent calldata intent) internal pure {
        if (intent.priceBound == 0) revert InvalidIntent();
    }

    /**
     * @notice A taking order executes once (IOC).
     * @param intent The order being filled.
     */
    function _requireIoc(TradeIntent calldata intent) internal pure {
        if (intent.timeInForce != TimeInForce.IOC) revert InvalidIntent();
    }

    /**
     * @notice A resting order works until done (GTC).
     * @param intent The order being filled.
     */
    function _requireGtc(TradeIntent calldata intent) internal pure {
        if (intent.timeInForce != TimeInForce.GTC) revert InvalidIntent();
    }

    /**
     * @notice An exit, a stop-loss or a take-profit, only ever reduces: reduceOnly, or CLOSE_ALL.
     * @param intent The order being filled.
     */
    function _requireReduces(TradeIntent calldata intent) internal pure {
        if (!intent.reduceOnly && intent.sizeDelta != CLOSE_ALL) revert InvalidIntent();
    }

    /**
     * @notice The execution window is open: notBefore <= now <= validUntil.
     * @param notBefore Start of the window; 0 = none.
     * @param validUntil End of the window; 0 = none.
     */
    function _requireInWindow(uint64 notBefore, uint64 validUntil) internal view {
        if (block.timestamp < notBefore) revert NotYetValid(notBefore);
        if (validUntil != 0 && block.timestamp > validUntil) revert Expired(validUntil);
    }

    /* --------------------------- funding ------------------------ */

    /**
     * @notice Verifies the funding moves something, is inside its window, and the signer may
     *         move it: a deposit pulls from main and needs authority over main, a withdrawal
     *         needs authority over the subaccount.
     * @param intent The funding being executed.
     */
    function _verifyFunding(FundingIntent calldata intent) internal view {
        if (intent.amount == 0) revert NothingToApply();
        _requireInWindow(intent.notBefore, intent.validUntil);
        _requireOpenSub(intent.account);
        _requireAuthority(intent.account, intent.signer, intent.amount > 0 ? Authority.MAIN : Authority.SUB);
    }

    /* --------------------------- account ------------------------ */

    /**
     * @notice Verifies the signer may act on the account now: an OPEN subaccount under the
     *         signer's SUB authority. The epoch rule is the caller's: a trade pins optionally,
     *         a realize always.
     * @param account The subaccount targeted.
     * @param signer The signer.
     */
    function _verifyAccount(bytes32 account, address signer) internal view {
        _requireOpenSub(account);
        _requireAuthority(account, signer, Authority.SUB);
    }

    /**
     * @notice The target is an OPEN subaccount.
     * @param account The account targeted.
     */
    function _requireOpenSub(bytes32 account) internal view {
        if (account.isMain() || accountManager.subStatusOf(account) != SubStatus.OPEN) revert InvalidAccount(account);
    }

    /**
     * @notice The signer holds at least the given authority over the subaccount: SUB for its
     *         master or a delegate of it, MAIN for its master or a delegate of main.
     * @param account The subaccount targeted.
     * @param signer The signer.
     * @param least The authority the operation needs.
     */
    function _requireAuthority(bytes32 account, address signer, Authority least) internal view {
        if (accountManager.authorityOf(account, signer) < least) revert Unauthorized(signer, account);
    }

    /**
     * @notice The pinned epoch is the live one. An epoch is never 0, so a 0 pin is always stale.
     * @param account The subaccount targeted.
     * @param marketId The market targeted.
     * @param version The pinned epoch.
     */
    function _requireLiveVersion(bytes32 account, uint16 marketId, uint64 version) internal view {
        uint64 current = positionManager.liveVersion(account, marketId);
        if (version != current) revert StaleVersion(version, current);
    }

    /* --------------------------- sequence ----------------------- */

    /**
     * @notice Verifies the nonce is usable: its lane is not canceled, its seq is the lane's next
     *         sequence, and a seq held by a partially filled intent is continued only by that
     *         intent.
     * @param signer The intent's signer.
     * @param nonce The intent's nonce.
     * @param digest The intent's EIP-712 digest.
     * @return filledBefore The intent's progress so far, in its own units; 0 = a fresh intent.
     */
    function _verifySequence(address signer, uint256 nonce, bytes32 digest)
        internal
        view
        returns (uint128 filledBefore)
    {
        uint192 lane = nonce.getLane();
        LaneState storage laneState = _lanes[signer][lane];
        if (laneState.isInvalid()) revert LaneInvalid(lane);
        if (nonce.getSeq() != laneState.next) revert NonceOutOfSequence(nonce, laneState.next);
        filledBefore = laneState.filled;
        if (filledBefore != 0 && _inProgress[signer][lane] != digest) revert SeqInProgress(nonce);
    }

    /**
     * @notice Records the fill on the signer's lane:
     *         1. a complete intent releases its seq and the lane advances past it,
     *         2. a partially filled intent holds its seq with its progress.
     * @param signer The intent's signer.
     * @param nonce The intent's nonce.
     * @param digest The intent's EIP-712 digest.
     * @param filled The intent's progress after the fill, in its own units; 0 = complete.
     */
    function _recordSequence(address signer, uint256 nonce, bytes32 digest, uint128 filled) internal {
        uint192 lane = nonce.getLane();
        LaneState storage laneState = _lanes[signer][lane];
        if (filled == 0) {
            laneState.consume(nonce.getSeq());
        } else {
            laneState.filled = filled;
            _inProgress[signer][lane] = digest;
        }
    }

    /* ----------------------------- size ------------------------- */

    /**
     * @notice Sizes the signed fill of the intent at the current split scale:
     *         1. the fill is within what the intent allows; nothing fillable admits no fill,
     *         2. the fill is on the intent's side,
     *         3. unless the fill closes the position, the intent's signed size is on the
     *            market's step,
     *         4. a GTC intent that is not filled completely stays open with its progress.
     * @param intent The order being filled.
     * @param fillDelta The fill the pricing engine signed with the exec price: signed, current
     *        units, positive buys.
     * @param filledBefore The intent's progress so far, in its own units.
     * @return fill The sized fill; priced later.
     */
    function _sizeFill(TradeIntent calldata intent, int256 fillDelta, uint128 filledBefore)
        internal
        view
        returns (Fill memory fill)
    {
        if (intent.sAtCreation == 0) revert ZeroSplitFactor();
        // forge-lint: disable-next-line(unused-return)
        (fill.sizeBefore,) = positionManager.splitAdjustedPosition(intent.account, intent.marketId);
        fill.sNow = marketRegistry.splitFactorOf(intent.marketId);
        // forge-lint: disable-next-line(unused-return)
        (uint96 stepSize,) = marketRegistry.sizeRulesOf(intent.marketId);

        (uint256 fillable, bool buys) = _fillableNow(intent, fill.sizeBefore, fill.sNow, filledBefore);
        uint256 fillUnits = SignedMath.abs(fillDelta);
        _requireFillUnits(fillUnits, fillable, intent.allowPartial);
        if ((fillDelta > 0) != buys) revert WrongFillSide(intent.marketId);
        fill.delta = fillDelta;
        if (fill.sizeBefore + fill.delta != 0) _requireSignedOnStep(intent, fill.sNow, stepSize);

        fill.totalFilled = filledBefore + _toIntentUnits(fillUnits, intent.sAtCreation, fill.sNow);
        if (fillUnits < fillable && intent.timeInForce == TimeInForce.GTC) {
            fill.filled = _progressAfter(intent, fill.totalFilled, fill.sNow, stepSize);
        }
    }

    /**
     * @notice What the intent may fill now, in current units, and whether it buys:
     *         1. CLOSE_ALL: the whole position, toward flat,
     *         2. otherwise the signed size not yet filled, at the current split scale,
     *         3. reduceOnly: clamped to the position.
     * @param intent The order being filled.
     * @param sizeBefore The position before the fill.
     * @param sNow The current split factor.
     * @param filledBefore The intent's progress so far, in its own units.
     * @return fillable The size the intent may fill now, current units.
     * @return buys True if the fill buys, false if it sells.
     */
    function _fillableNow(TradeIntent calldata intent, int256 sizeBefore, uint128 sNow, uint128 filledBefore)
        internal
        pure
        returns (uint256 fillable, bool buys)
    {
        if (intent.sizeDelta == CLOSE_ALL) return (SignedMath.abs(sizeBefore), sizeBefore < 0);

        buys = intent.sizeDelta > 0;
        fillable = _toCurrentUnits(SignedMath.abs(intent.sizeDelta) - filledBefore, intent.sAtCreation, sNow);
        if (intent.reduceOnly) fillable = _clampReduceOnly(fillable, buys, sizeBefore);
    }

    /**
     * @notice A reduceOnly fill never passes flat: nothing on a flat position, never against it,
     *         at most the position.
     * @param fillable The signed size still to fill, current units.
     * @param buys Whether the fill buys.
     * @param sizeBefore The position before the fill.
     * @return The clamped fillable size.
     */
    function _clampReduceOnly(uint256 fillable, bool buys, int256 sizeBefore) internal pure returns (uint256) {
        if (sizeBefore == 0) return 0;
        if (buys == (sizeBefore > 0)) revert ReduceOnlyViolation();
        return Math.min(fillable, SignedMath.abs(sizeBefore));
    }

    /**
     * @notice The intent's signed size, at the current split scale, is a multiple of the
     *         market's step size.
     * @param intent The order being filled.
     * @param sNow The current split factor.
     * @param stepSize The market's step size, current units; 0 = no step.
     */
    function _requireSignedOnStep(TradeIntent calldata intent, uint128 sNow, uint96 stepSize) internal pure {
        if (stepSize == 0 || intent.sizeDelta == CLOSE_ALL) return;
        uint256 signedSize = _toCurrentUnits(SignedMath.abs(intent.sizeDelta), intent.sAtCreation, sNow);
        if (signedSize % stepSize != 0) revert SignedSizeOffStep(signedSize, stepSize);
    }

    /**
     * @notice The signed fill is nonzero and at most the fillable size; an intent that does not
     *         allow partial fills fills exactly that.
     * @param fillUnits The magnitude of the signed fill, current units.
     * @param fillable The size the intent may fill now, current units.
     * @param allowPartial Whether the intent allows partial fills.
     */
    function _requireFillUnits(uint256 fillUnits, uint256 fillable, bool allowPartial) internal pure {
        if (fillUnits == 0 || fillUnits > fillable || (fillUnits < fillable && !allowPartial)) {
            revert InvalidFill(fillUnits, fillable);
        }
    }

    /**
     * @notice The intent's progress to store after a partial fill, in its own units. A sized
     *         intent whose remainder is below one current unit or below the market's step size
     *         is complete.
     * @param intent The order being filled.
     * @param filled The intent's total fill after this fill, in its own units.
     * @param sNow The current split factor.
     * @param stepSize The market's step size, current units; 0 = no step.
     * @return The progress after the fill; 0 = complete.
     */
    function _progressAfter(TradeIntent calldata intent, uint256 filled, uint128 sNow, uint96 stepSize)
        internal
        pure
        returns (uint128)
    {
        if (intent.sizeDelta == CLOSE_ALL) return filled.toUint128();
        uint256 size = SignedMath.abs(intent.sizeDelta);
        uint256 remaining = filled < size ? size - filled : 0;
        uint256 remainingNow = _toCurrentUnits(remaining, intent.sAtCreation, sNow);
        bool remainderIsDust = remainingNow == 0 || remainingNow < stepSize;
        return remainderIsDust ? 0 : filled.toUint128();
    }

    /**
     * @notice An amount in an intent's own units at the current split scale, rounded down.
     * @param intentUnits The amount at the intent's scale.
     * @param sAtCreation The split factor the intent was signed at.
     * @param sNow The current split factor.
     * @return The amount in current units.
     */
    function _toCurrentUnits(uint256 intentUnits, uint128 sAtCreation, uint128 sNow) internal pure returns (uint256) {
        return Math.mulDiv(intentUnits, sNow, sAtCreation);
    }

    /**
     * @notice An amount in current units at an intent's signing scale, rounded up.
     * @param currentUnits The amount in current units.
     * @param sAtCreation The split factor the intent was signed at.
     * @param sNow The current split factor.
     * @return The amount at the intent's scale.
     */
    function _toIntentUnits(uint256 currentUnits, uint128 sAtCreation, uint128 sNow) internal pure returns (uint256) {
        return Math.mulDiv(currentUnits, sAtCreation, sNow, Math.Rounding.Ceil);
    }

    /* ----------------------------- price ------------------------ */

    /**
     * @notice Prices the fill against the traded market's quote. With a bound, a
     *         conditional market type's bound sits beyond the trigger, and the fill is within
     *         the bound.
     * @param intent The order being filled.
     * @param px The traded market's tradable quote.
     * @param timestamp The bundle timestamp.
     * @param fill The sized fill; its exec and mark are set here.
     */
    function _priceFill(TradeIntent calldata intent, MarketQuote calldata px, uint64 timestamp, Fill memory fill)
        internal
        pure
    {
        fill.exec = px.exec;
        fill.mark = _markOf(px, timestamp);
        if (intent.priceBound == 0) return;

        bool buys = fill.delta > 0;
        if (_isConditionalMarket(intent.orderType)) _requireBoundBeyondTrigger(intent, buys);
        _requireWithinBound(intent, px.exec, fill.sNow, buys);
    }

    /**
     * @notice The market's quote, with its session not CLOSED and an exec price signed.
     * @param bundle The verified price bundle.
     * @param priceIndex The index of the market's quote in the bundle.
     * @param marketId The market traded.
     * @return px The market's quote.
     */
    function _tradableQuote(PriceBundle calldata bundle, uint32 priceIndex, uint16 marketId)
        internal
        pure
        returns (MarketQuote calldata px)
    {
        px = _quoteAt(bundle, priceIndex, marketId);
        if (px.session == Session.CLOSED) revert MarketClosed(marketId);
        if (px.exec == 0) revert MissingExec(marketId);
    }

    /**
     * @notice Whether the type arms at a trigger and then takes: the conditional market types.
     * @param orderType The order's type.
     * @return True for STOP_MARKET, SL_MARKET and TP_MARKET.
     */
    function _isConditionalMarket(OrderType orderType) internal pure returns (bool) {
        return
            orderType == OrderType.STOP_MARKET || orderType == OrderType.SL_MARKET || orderType == OrderType.TP_MARKET;
    }

    /**
     * @notice A slippage bound past a trigger sits on the adverse side of it, or at it: a buy's
     *         bound at or above the trigger, a sell's at or below.
     * @param intent The order being filled.
     * @param buys Whether the fill buys.
     */
    function _requireBoundBeyondTrigger(TradeIntent calldata intent, bool buys) internal pure {
        bool beyond = buys ? intent.priceBound >= intent.triggerPrice : intent.priceBound <= intent.triggerPrice;
        if (!beyond) revert InvalidIntent();
    }

    /**
     * @notice The fill is at or better than the bound, a buy at or below it, a sell at or above.
     * @param intent The order being filled.
     * @param exec The exec price, current scale.
     * @param sNow The current split factor.
     * @param buys Whether the fill buys.
     */
    function _requireWithinBound(TradeIntent calldata intent, uint192 exec, uint128 sNow, bool buys) internal pure {
        uint256 execAtSigning = uint256(exec) * sNow;
        uint256 worstAtSigning = uint256(intent.priceBound) * intent.sAtCreation;
        if (buys ? execAtSigning > worstAtSigning : execAtSigning < worstAtSigning) {
            revert PriceOutsideBand(exec, intent.priceBound);
        }
    }

    /* ----------------------------- apply ------------------------ */

    /**
     * @notice Applies the fill within the account's margin state: a trade needs a state above
     *         LIQUIDATABLE before; a risk-add covers the full-book IMR with equity net of closed
     *         gains after, a risk-down does not worsen. The commission is charged before the
     *         reading after, so both gates hold net of it.
     * @param intent The order being filled.
     * @param bundle The verified price bundle.
     * @param fill The sized and priced fill.
     * @param commission The commission the keeper charges on the fill.
     */
    function _applyFill(
        TradeIntent calldata intent,
        PriceBundle calldata bundle,
        Fill memory fill,
        Commission calldata commission
    ) internal {
        bool riskAdd = _addsRisk(fill);
        MarginSnapshot memory marginBefore = _assess(intent.account, bundle);
        if (marginBefore.state >= MarginState.LIQUIDATABLE) revert OpNotAllowedInState(uint8(marginBefore.state));

        _bookFill(intent, fill);
        _chargeCommission(intent, fill, commission);

        MarginSnapshot memory marginAfter = _assess(intent.account, bundle);
        if (riskAdd) _requireHealthy(intent.account, marginAfter);
        else _requireNotWorsened(marginBefore, marginAfter);
    }

    /**
     * @notice Applies the funding within the account's margin state: BACKSTOP blocks it, a
     *         withdrawal also needs a state above LIQUIDATABLE before and the full-book IMR
     *         covered by equity net of closed gains after, a deposit into LIQUIDATABLE lands at
     *         least RESTRICTED.
     * @param intent The funding being executed.
     * @param bundle The verified price bundle.
     */
    function _applyFunding(FundingIntent calldata intent, PriceBundle calldata bundle) internal {
        bool deposits = intent.amount > 0;
        MarginSnapshot memory marginBefore = _assess(intent.account, bundle);
        if (marginBefore.state == MarginState.BACKSTOP || (!deposits && marginBefore.state == MarginState.LIQUIDATABLE))
        {
            revert OpNotAllowedInState(uint8(marginBefore.state));
        }

        bytes32 main = intent.account.getMain();
        if (deposits) accountManager.moveFor(main, intent.account, intent.amount.toUint256());
        else accountManager.moveFor(intent.account, main, (-intent.amount).toUint256());

        MarginSnapshot memory marginAfter = _assess(intent.account, bundle);
        if (deposits) _requireRescued(marginBefore.state, marginAfter.state);
        else _requireHealthy(intent.account, marginAfter);
    }

    /**
     * @notice Applies the realize: settles the position's pending cashflow, which leaves its
     *         size and entry as they are, and moves that cash between the LP and the
     *         subaccount.
     * @param intent The realize being executed.
     */
    function _applyRealize(RealizeIntent calldata intent) internal {
        int256 cashflow = positionManager.settle(intent.account, intent.marketId).accrualCashflow;
        if (cashflow == 0) revert NothingToApply();
        _settleNet(intent.account, cashflow);
    }

    /**
     * @notice Whether the fill adds risk: a growing |size| or a reversal.
     * @param fill The sized and priced fill.
     * @return True if the fill adds risk.
     */
    function _addsRisk(Fill memory fill) internal pure returns (bool) {
        int256 sizeAfter = fill.sizeBefore + fill.delta;
        bool grows = SignedMath.abs(sizeAfter) > SignedMath.abs(fill.sizeBefore);
        bool reverses = fill.sizeBefore != 0 && sizeAfter != 0 && (sizeAfter > 0) != (fill.sizeBefore > 0);
        return grows || reverses;
    }

    /**
     * @notice The account's margin reading against the verified bundle.
     * @param account The subaccount.
     * @param bundle The verified price bundle.
     * @return The state and the numbers the gates compare.
     */
    function _assess(bytes32 account, PriceBundle calldata bundle) internal view returns (MarginSnapshot memory) {
        return margin.state(account, bundle.quotes);
    }

    /**
     * @notice Books the fill: mutates the position at the signed exec and settles the net cash
     *         (accruals + realized PnL).
     * @param intent The order being filled.
     * @param fill The sized and priced fill.
     */
    function _bookFill(TradeIntent calldata intent, Fill memory fill) internal {
        if (fill.sizeBefore == 0) _requireSingleMarketIfIsolated(intent.account);
        IPositionManager.DeltaResult memory res =
            positionManager.applyDelta(intent.account, intent.marketId, fill.delta, fill.exec, fill.mark);
        _settleNet(intent.account, res.accrualCashflow + res.realizedPnl);
    }

    /**
     * @notice Charges the fill's commission: its USD notional at the exec price times the rate,
     *         rounded down and split between the recipients, each part rounded down. The rate is held
     *         to the signer's maximum and to the market's cap.
     * @param intent The order being filled.
     * @param fill The sized and priced fill.
     * @param commission The commission the keeper charges on the fill.
     */
    function _chargeCommission(TradeIntent calldata intent, Fill memory fill, Commission calldata commission) internal {
        uint64 rate = commission.rate;
        if (rate == 0) return;

        uint64 max = marketRegistry.maxCommissionOf(intent.marketId);
        if (intent.maxCommissionRate < max) max = intent.maxCommissionRate;
        if (rate > max) revert CommissionTooHigh(rate, max);

        uint256 notional = CashLib.notionalDown(SignedMath.abs(fill.delta), fill.exec, fill.mark.fx);
        uint256 amount = ScaleLib.toUnitsFloor(CashLib.fracDown(notional, rate));
        // forge-lint: disable-next-line(unused-return)
        accountManager.chargeCommission(intent.account, amount, commission.shares);
    }

    /**
     * @notice An ISOLATED subaccount may not open a second market.
     * @param account The subaccount traded.
     */
    function _requireSingleMarketIfIsolated(bytes32 account) internal view {
        if (account.getMode() == MarginMode.ISOLATED && positionManager.countOf(account) != 0) {
            revert IsolatedSubHasPosition(account);
        }
    }

    /**
     * @notice A margin-in from LIQUIDATABLE lands at least RESTRICTED.
     * @param stateBefore The margin state before the fill.
     * @param stateAfter The margin state after the fill.
     */
    function _requireRescued(MarginState stateBefore, MarginState stateAfter) internal pure {
        if (stateBefore == MarginState.LIQUIDATABLE && stateAfter > MarginState.RESTRICTED) revert RescueTooSmall();
    }

    /**
     * @notice A risk-add or a withdrawal lands HEALTHY on the spending gate: equity net of
     *         closing and closed gains covers the full-book IMR, not the state's plain equity,
     *         since profit frozen behind a closing or closed session funds no new risk.
     * @param account The subaccount traded.
     * @param marginAfter The margin reading after the operation.
     */
    function _requireHealthy(bytes32 account, MarginSnapshot memory marginAfter) internal pure {
        if (marginAfter.spendable < 0) revert InsufficientMargin(account);
    }

    /**
     * @notice A risk-down from HEALTHY stays HEALTHY; from RESTRICTED it does not worsen the
     *         free/MMR health ratio.
     * @param marginBefore The margin reading before the fill.
     * @param marginAfter The margin reading after the fill.
     */
    function _requireNotWorsened(MarginSnapshot memory marginBefore, MarginSnapshot memory marginAfter) internal pure {
        if (marginAfter.state == MarginState.HEALTHY) return;
        if (marginBefore.state == MarginState.HEALTHY) {
            revert WouldWorsenMarginState(uint8(marginBefore.state), uint8(marginAfter.state));
        }
        if (_healthWorsened(marginBefore.freeEquity, marginBefore.mmrOpen, marginAfter.freeEquity, marginAfter.mmrOpen))
        {
            revert HealthWorsened(marginAfter.freeEquity, marginAfter.mmrOpen);
        }
    }
}
