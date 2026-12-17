// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Commission, IExecutorBase} from "./IExecutorBase.sol";
import {PriceBundle} from "./IPricingBase.sol";

/**
 * @title ILiquidationExecutor
 * @notice The keeper-triggered liquidation door: normal and backstop liquidations, force
 *         closes of a market being wound down and closes of dust positions.
 */
interface ILiquidationExecutor is IExecutorBase {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted once per successful liquidation.
     * @param opSeq This door's operation sequence number.
     * @param account The liquidated subaccount.
     * @param equityBefore Equity before the liquidation.
     * @param mmrOpenBefore Open-leg MMR before the liquidation.
     * @param equityAfter Equity after reductions, the penalty and the commission.
     * @param mmrOpenAfter Open-leg MMR after the liquidation.
     * @param reserve The reserve held aside for closed legs.
     * @param notionalClosed The total USD notional closed by the plan, at the exec prices.
     * @param penaltyTotal The total penalty charged.
     * @param restored True if free equity ended at or above the open-leg MMR (RESTRICTED or
     *        better); false if the liquidation only strictly improved the health ratio.
     */
    event Liquidated(
        uint64 indexed opSeq,
        bytes32 indexed account,
        int256 equityBefore,
        uint256 mmrOpenBefore,
        int256 equityAfter,
        uint256 mmrOpenAfter,
        uint256 reserve,
        uint256 notionalClosed,
        uint256 penaltyTotal,
        bool restored
    );

    /**
     * @notice Emitted once per backstop liquidation.
     * @param opSeq This door's operation sequence number.
     * @param account The liquidated subaccount.
     * @param equityAtSeizure Equity before the backstop liquidation.
     */
    event BackstopLiquidated(uint64 indexed opSeq, bytes32 indexed account, int256 equityAtSeizure);

    /**
     * @notice Emitted once per force close.
     * @param opSeq This door's operation sequence number.
     * @param account The subaccount whose position was closed.
     * @param marketId The closed market.
     */
    event ForceClosed(uint64 indexed opSeq, bytes32 indexed account, uint16 indexed marketId);

    /**
     * @notice Emitted once per dust close.
     * @param opSeq This door's operation sequence number.
     * @param account The subaccount whose position was closed.
     * @param marketId The closed market.
     */
    event DustClosed(uint64 indexed opSeq, bytes32 indexed account, uint16 indexed marketId);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when no quote in the bundle carries a fill: the plan has no legs.
    error EmptyPlan();
    /// @notice Thrown when a leg exceeds the position's available size.
    error ExcessiveReduction(uint16 marketId, uint256 requested, uint256 available);
    /// @notice Thrown when no live position exists for a planned leg.
    error ForeignPosition(uint16 marketId);
    /// @notice Thrown when account is not liquidatable.
    error NotLiquidatable(int256 free, uint256 mmrOpen);
    /// @notice Thrown when free < BMR_open. Account is below the backstop line.
    error UseBackstop(int256 free, uint256 bmrOpen);
    /// @notice Thrown when free >= BMR_open. Account is above the backstop line.
    error AboveBackstop(int256 free, uint256 bmrOpen);
    /// @notice Thrown when a 100%-closed book leaves no open leg to close.
    error NothingToBackstop();
    /// @notice Thrown when a force close targets a market that is not REDUCE_ONLY or PAUSED.
    error MarketNotWindingDown(uint16 marketId);
    /// @notice Thrown when a dust close targets a position that is at least the market's min size.
    error NotDust(uint16 marketId, uint256 size, uint96 minSize);
    /**
     * @notice Thrown when a liquidation neither restored free >= MMR_open nor improved the
     *         margin ratio.
     */
    error HealthNotImproved(int256 free, uint256 mmrOpen);

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Initializes the liquidation door.
     * @param owner_ The owner.
     * @param margin_ The Margin risk engine.
     * @param accountManager_ The account manager.
     * @param positionManager_ The position manager.
     * @param marketRegistry_ The market registry.
     * @param pricingSigner_ The initial allowed price signer.
     * @param maxBundleAge_ The bundle freshness window, seconds.
     */
    function initialize(
        address owner_,
        address margin_,
        address accountManager_,
        address positionManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_
    ) external;

    /**
     * @notice Normal liquidation.
     * @dev The penalty goes to the LP and is capped by the account's headroom; the
     *      commission is then charged out of whatever headroom is left, so it never lowers the
     *      penalty and its amount never makes the liquidation fail. Often nothing is left and
     *      the commission is zero. A rate above a cap or an invalid recipient reverts, like any
     *      bad keeper input. A backstop liquidation and a force close charge no commission.
     *      The plan is in the bundle: every quote with a nonzero fillDelta is a leg, reduced
     *      by exactly that at the quote's exec. The pricing engine signs each leg's size and
     *      side with its price, as it does for a trade. A leg must reduce the position, by at
     *      most its size; a quote with no fill only prices its market.
     * @param account The subaccount to liquidate.
     * @param bundle The price bundle: a quote with mark and fx for every held market, and on
     *        the reduced ones the exec price and the signed fill.
     * @param commission The commission on the liquidated notional at the exec price, before
     *        the cap: the rate at most every reduced market's cap, the shares as on a trade.
     */
    function liquidate(bytes32 account, PriceBundle calldata bundle, Commission calldata commission) external;

    /**
     * @notice Backstop liquidation: closes the open legs at the mark price and seizes the balance left.
     * @dev A loss beyond the balance takes it negative; the negative balance is written off onto
     *      the LP as bad debt only if no closed leg remains to repay it.
     * @param account The subaccount to liquidate.
     * @param bundle The price bundle containing the marks for the markets.
     */
    function backstopLiquidate(bytes32 account, PriceBundle calldata bundle) external;

    /**
     * @notice Force-closes one account's position in a market being wound down (REDUCE_ONLY
     *         or PAUSED) at the mark, so the market can be emptied and delisted.
     * @dev No margin gate and no penalty: the close is protocol-driven, not a liquidation.
     *      Only the wound-down market needs a quote in the bundle, and it must be an open session.
     *      A loss beyond the balance takes it negative, repaid by the account's other legs; it
     *      is written off as bad debt, absorbed by the LP, only if the close left no position.
     * @param account The subaccount to close.
     * @param marketId The market being wound down.
     * @param bundle The price bundle containing the market's mark.
     * @param priceIndex The index of the market's quote in the bundle.
     */
    function forceClose(bytes32 account, uint16 marketId, PriceBundle calldata bundle, uint32 priceIndex) external;

    /**
     * @notice Closes one account's dust position at the mark: a position smaller than the
     *         market's min size. A market without a min size has no dust.
     * @dev No margin gate, no penalty and no commission, on a market of any status. Only the
     *      position's market needs a quote in the bundle, and it must be an open session. A loss
     *      beyond the balance takes it negative, repaid by the account's other legs; it is
     *      written off as bad debt, absorbed by the LP, only if the close left no position.
     * @param account The subaccount to close.
     * @param marketId The market of the dust position.
     * @param bundle The price bundle containing the market's mark.
     * @param priceIndex The index of the market's quote in the bundle.
     */
    function closeDust(bytes32 account, uint16 marketId, PriceBundle calldata bundle, uint32 priceIndex) external;
}
