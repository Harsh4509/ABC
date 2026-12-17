// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Commission, IExecutorBase} from "./IExecutorBase.sol";
import {INonceLanes} from "./INonceLanes.sol";
import {PriceBundle} from "./IPricingBase.sol";

/* ============================================================ */
/* ===================== Structs & Enums ====================== */
/* ============================================================ */

/**
 * @notice What a trade intent orders. On chain every type is held to the same price check, a
 *         fill at or better than priceBound; the type fixes the shape of the signed prices and
 *         its time in force, and instructs the sequencer when to fill and how: a market type
 *         takes once, a limit type rests at its bound.
 * @param MARKET Take now; no trigger. IOC. With allowPartial false it is a fill-or-kill.
 * @param LIMIT Rest at priceBound, the limit; no trigger. IOC or GTC.
 * @param STOP_MARKET Arm when the price reaches the trigger on the adverse side, then take at or
 *        better than priceBound, which sits beyond the trigger (or 0: any price). IOC.
 * @param STOP_LIMIT Arm when the price reaches the trigger on the adverse side, then rest at
 *        priceBound, the limit, on either side of the trigger. GTC.
 * @param SL_MARKET STOP_MARKET that only ever reduces: a stop-loss. IOC.
 * @param SL_LIMIT STOP_LIMIT that only ever reduces: a stop-loss resting at its limit. GTC.
 * @param TP_MARKET Arm when the price reaches the trigger on the favourable side, then take at or
 *        better than priceBound, which sits beyond the trigger (or 0: any price). Reduces
 *        only. IOC.
 * @param TP_LIMIT Arm when the price reaches the trigger on the favourable side, then rest at
 *        priceBound, the limit, on either side of the trigger. Reduces only. GTC.
 */
enum OrderType {
    MARKET,
    LIMIT,
    STOP_MARKET,
    STOP_LIMIT,
    SL_MARKET,
    SL_LIMIT,
    TP_MARKET,
    TP_LIMIT
}

/**
 * @notice What happens to the part of the size one execution's signed fill leaves unfilled.
 * @param IOC Dropped: the intent completes after one execution, however much was filled.
 * @param GTC Carried: the intent stays open and holds its nonce until the whole size is filled.
 * @dev Without a partial fill both behave alike: an intent with allowPartial false completes on
 *      its one execution either way.
 */
enum TimeInForce {
    IOC,
    GTC
}

/**
 * @notice The one signed order object: a trade on a subaccount.
 * @param signer The signer of the intent.
 * @param account The subaccount traded.
 * @param marketId The market traded.
 * @param version Position's epoch. 0 = act on the live epoch.
 * @param sAtCreation Split factor of the Market at signing time.
 * @param sizeDelta Signed size change; CLOSE_ALL closes whatever the position is.
 * @param reduceOnly Clamp toward zero, never cross positions direction.
 * @param allowPartial Whether one execution may fill less than the whole size; false = every
 *        execution is all or nothing.
 * @param orderType What the intent orders; fixes the shape of the prices and which time in force
 *        it takes.
 * @param triggerPrice The price the sequencer arms the intent at; an instruction to the
 *        sequencer, not checked against prices on chain. 0 on MARKET and LIMIT.
 * @param priceBound The worst fill accepted, checked on every fill: a slippage bound on the
 *        market types (0 = any price), the limit on the limit types (nonzero).
 * @param notBefore Start of the execution window; 0 = none.
 * @param validUntil End of the execution window; 0 = none.
 * @param timeInForce Whether an unfilled remainder is dropped or carried; IOC on the market
 *        types, GTC on the conditional limit types, either on LIMIT.
 * @param maxCommissionRate The highest commission rate the signer accepts on any fill of the
 *        intent, WAD fraction of traded notional; 0 = the intent fills commission-free only.
 * @param reserved Held for a later upgrade to give a meaning, with 0 as its default; must be 0
 *        until then. Signed now so that upgrade does not change the type hash.
 * @param reservedData Like reserved, as bytes32 for a later hash or identifier; must be 0
 *        until an upgrade gives it a meaning.
 * @param nonce Replay guard for the intent: lane(192) | seq(64). Lanes are unordered and shared
 *        with the signer's funding intents; within a lane the intent executes only when seq is
 *        the lane's next sequence. A partially filled GTC intent holds its seq until it is
 *        complete.
 */
struct TradeIntent {
    address signer;
    bytes32 account;
    uint16 marketId;
    uint64 version;
    uint128 sAtCreation;
    int256 sizeDelta;
    bool reduceOnly;
    bool allowPartial;
    OrderType orderType;
    uint192 triggerPrice;
    uint192 priceBound;
    uint64 notBefore;
    uint64 validUntil;
    TimeInForce timeInForce;
    uint64 maxCommissionRate;
    uint256 reserved;
    bytes32 reservedData;
    uint256 nonce;
}

/**
 * @notice A trader-signed trade intent.
 * @param intent The order.
 * @param sig Trader EIP-712 signature under the trade door's domain.
 */
struct SignedTradeIntent {
    TradeIntent intent;
    bytes sig;
}

/**
 * @notice The signed collateral move between the main account and a subaccount
 * @param signer The signer of the intent.
 * @param account The subaccount funded or drained.
 * @param amount Token units, signed: positive moves main -> subaccount, negative subaccount ->
 *        main.
 * @param notBefore Start of the execution window; 0 = none.
 * @param validUntil End of the execution window; 0 = none.
 * @param nonce Replay guard: lane(192) | seq(64), on the signer's lanes shared with trade
 *        intents.
 */
struct FundingIntent {
    address signer;
    bytes32 account;
    int256 amount;
    uint64 notBefore;
    uint64 validUntil;
    uint256 nonce;
}

/**
 * @notice A trader-signed funding intent.
 * @param intent The collateral move.
 * @param sig Trader EIP-712 signature under the trade door's domain.
 */
struct SignedFundingIntent {
    FundingIntent intent;
    bytes sig;
}

/**
 * @notice A realize: settle the pending cashflow of one position into the subaccount's balance
 *         without touching its size. Equity-neutral: the cash leaves the leg's pending accrual
 *         and lands in the balance, so no margin number moves.
 * @param signer The signer: the subaccount's master or a delegate of it.
 * @param account The subaccount holding the position.
 * @param marketId The market of the position.
 * @param version The position's epoch.
 * @param nonce Lane + sequence.
 */
struct RealizeIntent {
    address signer;
    bytes32 account;
    uint16 marketId;
    uint64 version;
    uint256 nonce;
}

/**
 * @notice A trader-signed realize intent.
 * @param intent The realize.
 * @param sig Trader EIP-712 signature under the trade door's domain.
 */
struct SignedRealizeIntent {
    RealizeIntent intent;
    bytes sig;
}

/// @dev Sentinel sizeDelta: close whatever remains of the position
int256 constant CLOSE_ALL = type(int256).min;

/**
 * @title ITradeExecutor
 * @notice The trade door: trader-signed intents that trade a subaccount or fund it.
 */
interface ITradeExecutor is IExecutorBase, INonceLanes {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted once per fill of an intent.
     * @param opSeq This door's operation sequence number.
     * @param account The subaccount traded.
     * @param marketId The market traded.
     * @param signer The signer.
     * @param nonce The nonce used to execute the intent.
     * @param complete False if the intent is a GTC left partially filled, holding its seq.
     *        Completing the last sequence, type(uint64).max, closes the lane at once.
     * @param totalFilled The intent's total fill after this fill, in its own units at its signing
     *        split scale, complete or not. An IOC or a GTC closed on a dust remainder completes
     *        below its size; a CLOSE_ALL intent counts the position it closed.
     */
    event IntentExecuted(
        uint64 indexed opSeq,
        bytes32 indexed account,
        uint16 indexed marketId,
        address signer,
        uint256 nonce,
        bool complete,
        uint256 totalFilled
    );

    /**
     * @notice Emitted once per funding intent.
     * @param opSeq This door's operation sequence number.
     * @param account The subaccount funded or drained.
     * @param signer The signer.
     * @param nonce The nonce used to execute the intent.
     */
    event FundingExecuted(uint64 indexed opSeq, bytes32 indexed account, address signer, uint256 nonce);

    /**
     * @notice Emitted once per realize intent.
     * @param opSeq This door's operation sequence number.
     * @param account The subaccount realized.
     * @param marketId The market of the realized position.
     * @param signer The signer.
     * @param nonce The nonce used to execute the intent.
     */
    event RealizeExecuted(
        uint64 indexed opSeq, bytes32 indexed account, uint16 indexed marketId, address signer, uint256 nonce
    );

    /**
     * @notice Emitted when the cancel delay is changed.
     * @param delay The new cancel delay, in seconds.
     */
    event CancelDelaySet(uint64 delay);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the intent signature is not the signer's (neither their key nor ERC-1271).
    error BadIntentSignature();
    /// @notice Thrown when the signer lacks the authority over the account the operation needs.
    error Unauthorized(address signer, bytes32 account);
    /// @notice Thrown when the intent targets the main account or a subaccount that is not OPEN.
    error InvalidAccount(bytes32 account);
    /// @notice Thrown when the nonce's seq is held by another, partially filled intent.
    error SeqInProgress(uint256 nonce);
    /**
     * @notice Thrown when the signed fill's units are zero, exceed what the intent may fill now,
     *         or fills an intent that does not allow partial fills partially. A fillable size of
     *         0 means the intent cannot fill at any size now: a reduceOnly or CLOSE_ALL on a flat
     *         position, a started GTC with nothing left.
     */
    error InvalidFill(uint256 fillUnits, uint256 fillable);
    /// @notice Thrown when the intent is not yet valid.
    error NotYetValid(uint64 notBefore);
    /// @notice Thrown when the intent is expired.
    error Expired(uint64 validUntil);
    /// @notice Thrown when the split factor is zero.
    error ZeroSplitFactor();
    /**
     * @notice Thrown when the intent's signed size, at the current split scale, is not a
     *         multiple of the market's step size and the fill does not close the position.
     */
    error SignedSizeOffStep(uint256 signedSize, uint96 stepSize);
    /// @notice Thrown when the intent does not have the shape its order type requires.
    error InvalidIntent();
    /// @notice Thrown when the trade intent's reserved or reservedData field is not 0.
    error ReservedNotZero();
    /// @notice Thrown when the intent's version is stale.
    error StaleVersion(uint64 have, uint64 current);
    /// @notice Thrown when the fill is outside the intent's price bound.
    error PriceOutsideBand(uint192 exec, uint192 priceBound);
    /// @notice Thrown when a reduceOnly delta increases the position's direction.
    error ReduceOnlyViolation();
    /**
     * @notice Thrown when a funding intent moves no collateral, or a realize intent finds no
     *         pending cashflow.
     */
    error NothingToApply();
    /// @notice Thrown when the operation is not allowed in the account's margin state.
    error OpNotAllowedInState(uint8 marginState);
    /// @notice Thrown when a risk-up operation did not land in a healthy margin state.
    error InsufficientMargin(bytes32 account);
    /// @notice Thrown when a risk-down operation worsened the margin state.
    error WouldWorsenMarginState(uint8 stateBefore, uint8 stateAfter);
    /// @notice Thrown when a risk-down operation degraded the free/MMR health ratio.
    error HealthWorsened(int256 free, uint256 mmrOpen);
    /// @notice Thrown when a rescue funding does not land at least RESTRICTED.
    error RescueTooSmall();
    /// @notice Thrown when an intent would open a second market on an ISOLATED subaccount.
    error IsolatedSubHasPosition(bytes32 account);
    /// @notice Thrown when a cancel delay exceeds MAX_CANCEL_DELAY.
    error CancelDelayTooLong(uint64 delay);

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Initializes the trade door.
     * @param owner_ The owner.
     * @param margin_ The Margin risk engine.
     * @param accountManager_ The account manager.
     * @param positionManager_ The position manager.
     * @param marketRegistry_ The market registry.
     * @param pricingSigner_ The initial allowed price signer.
     * @param maxBundleAge_ The bundle freshness window, seconds.
     * @param cancelDelay_ The trade intent cancellation delay, seconds.
     */
    function initialize(
        address owner_,
        address margin_,
        address accountManager_,
        address positionManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_,
        uint64 cancelDelay_
    ) external;

    /**
     * @notice Fills a trade intent against a signed price bundle.
     * @param signedIntent The signed trade intent.
     * @param bundle The price bundle: a quote with mark and fx for every held market, and on
     *        the traded market the exec price and the signed fill.
     * @param priceIndex The index of the traded market's entry in the bundle. The entry's
     *        fillDelta is the fill: signed by the pricing engine together with the exec price,
     *        in the market's current units. It is nonzero, on the intent's side and at most what
     *        the intent may fill now, exactly that when the intent does not allow partial fills.
     * @param commission The commission charged on the fill: its USD notional at the exec price times
     *        the rate, rounded down, debited as the sum of the recipients' floored parts before
     *        the margin gates run.
     */
    function executeTradeIntent(
        SignedTradeIntent calldata signedIntent,
        PriceBundle calldata bundle,
        uint32 priceIndex,
        Commission calldata commission
    ) external;

    /**
     * @notice Moves collateral between the main account and a subaccount on a signed funding
     *         intent, within the subaccount's margin state: a deposit may rescue a LIQUIDATABLE
     *         subaccount and must then land at least RESTRICTED; a withdrawal must leave it
     *         HEALTHY.
     * @param signedIntent The signed funding intent.
     * @param bundle The price bundle the subaccount's margin is assessed against.
     */
    function executeFundingIntent(SignedFundingIntent calldata signedIntent, PriceBundle calldata bundle) external;

    /**
     * @notice Settles the pending cashflow of one position into its subaccount's balance on a
     *         signed realize intent, without touching the position's size. Needs no price
     *         bundle: the cash is read off the market's accrual indices, and the move is
     *         equity-neutral. Reverts with NothingToApply when nothing is pending.
     * @param signedIntent The signed realize intent.
     */
    function executeRealizeIntent(SignedRealizeIntent calldata signedIntent) external;

    /**
     * @notice Sets the delay before a lane cancel takes effect; cancels already scheduled keep
     *         their effective time. Risk admin only, at most MAX_CANCEL_DELAY.
     * @param delay The new cancel delay, in seconds.
     */
    function setCancelDelay(uint64 delay) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The EIP-712 digest of the intent in progress on a signer's lane: partially filled,
     *         holding the lane's next sequence, if any.
     * @param signer The lane's owner.
     * @param lane The lane.
     * @return The digest; zero if no intent is in progress.
     */
    function inProgress(address signer, uint192 lane) external view returns (bytes32);

    /**
     * @notice The trade intent cancellation delay, seconds.
     * @return The delay, seconds.
     */
    function cancelDelay() external view returns (uint64);
}
