// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @notice Margin state machine shared by the liquidation engine and the trading flow.
 * Conditions (free = equity − reserve, vs OPEN-leg thresholds): HEALTHY eq >= IMR (full book);
 * RESTRICTED free >= MMR_open; LIQUIDATABLE BMR_open <= free < MMR_open; BACKSTOP free < BMR_open.
 * With reserve = Σ_closed mmr terms, free >= MMR_open ⇔ eq >= full-book MMR, so closing a
 * session moves neither the HEALTHY nor the MMR line. The BACKSTOP line rises by the closed
 * legs' MMR − BMR, so closing a session can move a LIQUIDATABLE account to BACKSTOP, never back.
 */
enum MarginState {
    HEALTHY,
    RESTRICTED,
    LIQUIDATABLE,
    BACKSTOP
}

/**
 * @notice A market's trading session, carried on every mark the pricing engine signs.
 * @dev OPEN: the leg trades, liquidates and backstops normally.
 *      CLOSING: the window before a close. The leg still trades, liquidates and backstops like
 *      an open leg, but its unrealized gain no longer funds new risk (MarginSnapshot.closedGains).
 *      CLOSED: mark is the last price before the close and nothing fills. The leg is valued at
 *      that frozen mark with FULL UPnL, its MMR is held aside as the reserve, and its unrealized
 *      gain no longer funds new risk.
 */
enum Session {
    OPEN,
    CLOSING,
    CLOSED
}

/**
 * @notice One market's quote inside a bundle.
 * @dev mark and exec are in the market's quote currency. fx converts quote-currency cash to USD:
 *      pnl = units × (price − entry) × fx and notional = units × price × fx, with fx always the
 *      fx of this bundle and never the fx at position entry. A USD-quoted market signs fx = 1e18.
 *      mark drives equity / IMR / MMR / BMR; exec is 0 unless the market is filled or reduced
 *      this call. fillDelta is the signed size change exec was quoted for, in the market's
 *      current units, positive buys: the trade door fills exactly that and the liquidation
 *      door reduces by exactly that, so the pricing engine signs price, fx, size and side as
 *      one statement. It is 0 on every quote that is neither filled nor reduced, and every
 *      other door ignores it.
 *      One fx per quote serves mark and exec alike. On a pair whose base is USD (USD/JPY) the
 *      fx is the pair's own mark inverted, so a fill at exec converts at 1 / mark rather than
 *      1 / exec: the difference is second order in the spread.
 *      The contracts do not bound fx or tie it to any market's mark: the pricing signer is
 *      trusted for it exactly as it is for mark. fx = 0 is refused wherever a position is
 *      valued or touched.
 */
struct MarketQuote {
    uint16 marketId;
    uint192 mark; // quote currency per unit, 1e18
    uint192 exec; // quote currency per unit, 1e18; 0 unless filled or reduced this call
    uint192 fx; // USD per one unit of quote currency, 1e18; 1e18 for a USD-quoted market
    int256 fillDelta; // signed fill the exec was quoted for, current units; 0 unless filled or reduced
    Session session;
}

/**
 * @notice One read of a subaccount's margin numbers against a bundle. Cash is 1e18, signed
 *         where it can go negative.
 * @param equity The signed ledger balance + Σ leg value, where a leg's value is its UPnL at the mark,
 *        in USD at the quote's fx, plus its pending accrual cash: both signs, every session.
 *        Every notional below is USD at the quote's fx too.
 * @param freeEquity equity − reserve: what the liquidation gates compare against the open-leg
 *        thresholds.
 * @param imr Σ imrFraction × notional over the FULL book, the base of the spending gate.
 * @param mmrOpen Σ mmrFraction × notional over OPEN and CLOSING legs, the liquidation trigger.
 * @param bmrOpen Σ bmrFraction × notional over OPEN and CLOSING legs, the backstop gate.
 * @param reserve Σ mmrFraction × notional over CLOSED legs: held aside, never seized.
 * @param closedGains Σ max(0, UPnL) over CLOSING and CLOSED legs, leg by leg, without pending accrual cash. Nobody can
 *        realize that profit until the market reopens, so adding risk and withdrawing count
 *        equity − closedGains against the full-book IMR. A closing or closed leg's loss stays
 *        in equity in full and never offsets another leg's gain.
 * @param spendable equity − closedGains − imr: the spending gate. A risk add or a withdrawal
 *        must leave it at or above zero.
 * @param state The four-state classification of this snapshot: HEALTHY on equity vs the
 *        full-book IMR, the rest on freeEquity vs the open-leg thresholds.
 */
struct MarginSnapshot {
    int256 equity;
    int256 freeEquity;
    uint256 imr;
    uint256 mmrOpen;
    uint256 bmrOpen;
    uint256 reserve;
    uint256 closedGains;
    int256 spendable;
    MarginState state;
}

/**
 * @notice The risk brain — view-only. All cash outputs are 1e18 (PositionManager's scale),
 *         except withdrawable, which is in collateral token units like the ledger it gates.
 */
interface IMargin {
    /* ============================================================ */
    /* ========================== Events ========================== */
    /* ============================================================ */

    /**
     * @notice Emitted when the account manager is set.
     * @param accountManager The account manager address.
     */
    event AccountManagerSet(address indexed accountManager);

    /**
     * @notice Emitted when the position manager is set.
     * @param positionManager The position manager address.
     */
    event PositionManagerSet(address indexed positionManager);

    /**
     * @notice Emitted when the market registry is set.
     * @param marketRegistry The market registry address.
     */
    event MarketRegistrySet(address indexed marketRegistry);

    /* ============================================================ */
    /* ========================== Errors ========================== */
    /* ============================================================ */

    /// @notice Thrown when the subaccount read is not OPEN.
    error InactiveSubaccount();
    /// @notice Thrown when a held market has no risk parameters in the registry.
    error UnknownMarket(uint16 marketId);
    /// @notice Thrown when the quotes are not strictly ascending by marketId.
    error UnsortedBundle();
    /// @notice Thrown when a held market has no quote in the bundle, or a held position reads as size 0.
    error MissingMark();
    /// @notice Thrown when the entry of a held market carries fx = 0.
    error ZeroFx(uint16 marketId);
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Sets the account manager.
     * @dev Owner only. Reverts ZeroAddress on address(0).
     * @param accountManager The account manager address.
     */
    function setAccountManager(address accountManager) external;

    /**
     * @notice Sets the position manager.
     * @dev Owner only. Reverts ZeroAddress on address(0).
     * @param positionManager The position manager address.
     */
    function setPositionManager(address positionManager) external;

    /**
     * @notice Sets the market registry.
     * @dev Owner only. Reverts ZeroAddress on address(0).
     * @param marketRegistry The market registry address.
     */
    function setMarketRegistry(address marketRegistry) external;

    /* ============================================================ */
    /* ====================== View Functions ====================== */
    /* ============================================================ */

    /**
     * @notice The one margin read, shared by the trading and liquidation flows: every number
     *         the doors' gates compare plus the four-state classification, computed together
     *         so no caller can mix a state with numbers from another read. Two health ratios
     *         compare by cross-multiplication (freeAfter × mmrOpenBefore vs
     *         freeBefore × mmrOpenAfter), never by division.
     * @dev Reverts InactiveSubaccount unless the account is OPEN; MissingMark if any open
     *      position's market is absent from `quotes`; UnsortedBundle unless quotes are strictly
     *      ascending by marketId. Extra quotes are inert. See MarginSnapshot for how each
     *      session contributes.
     * @param account The subaccount to read.
     * @param quotes The bundle quotes, strictly ascending by marketId.
     * @return snapshot The margin numbers and the state.
     */
    function state(bytes32 account, MarketQuote[] calldata quotes)
        external
        view
        returns (MarginSnapshot memory snapshot);

    /**
     * @notice state(account, quotes).state, for callers that only want the classification.
     * @param account The subaccount to read.
     * @param quotes The bundle quotes, strictly ascending by marketId.
     * @return The margin state.
     */
    function classify(bytes32 account, MarketQuote[] calldata quotes) external view returns (MarginState);

    /**
     * @notice min(equity − closedGains − IMR, collateral), floored at 0, in collateral token
     *         units (wad headroom floored to units). Unrealized profit can cover IMR but can
     *         never itself be withdrawn, and a closing or closed leg's profit does not even
     *         cover IMR: the same rule the trade door applies to every risk add.
     * @param account The subaccount to read.
     * @param quotes The bundle quotes, strictly ascending by marketId.
     * @return The withdrawable amount, token units.
     */
    function withdrawable(bytes32 account, MarketQuote[] calldata quotes) external view returns (uint256);

    /**
     * @notice Liquidation penalty cap: the charge never changes the outcome of the plan's cuts.
     *         A plan that restored the account (free ≥ MMR_open) stays restored; one that only
     *         improved the free/MMR ratio still strictly improves it and stays at or above
     *         BMR_open. Free equity excludes the reserve, so the penalty never eats the reserve.
     *         The part beyond the ledger balance takes it negative.
     * @param rawPenalty The plan's pre-cap penalty.
     * @param freeBefore Free equity before the liquidation.
     * @param mmrOpenBefore Open-leg MMR before the liquidation.
     * @param freeAfterCuts Free equity after the reductions, before the penalty.
     * @param mmrOpenAfter Open-leg MMR after the reductions.
     * @param bmrOpenAfter Open-leg BMR after the reductions.
     * @return The capped penalty, 1e18.
     */
    function capPenalty(
        uint256 rawPenalty,
        int256 freeBefore,
        uint256 mmrOpenBefore,
        int256 freeAfterCuts,
        uint256 mmrOpenAfter,
        uint256 bmrOpenAfter
    ) external pure returns (uint256);
}
