// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "./IMarketRegistry.sol";

/**
 * @title IPositionManager
 * @notice The positions registry: every position with its version/epoch counter.
 *         Position math only, cash consequences are returned, never settled here.
 */
interface IPositionManager {
    /* ============================================================ */
    /* ===================== Structs & Enums ====================== */
    /* ============================================================ */

    /**
     * @notice A position record.
     * @param size Signed units at the current split scale, 1e18 = 1 unit.
     * @param entryPrice Size-weighted average entry, 18 decimals.
     * @param accrualSnapshot The side's accrual index at the last touch.
     * @param splitFactorSnapshot Split factor at the last touch.
     */
    struct Position {
        int128 size;
        uint128 entryPrice;
        int128 accrualSnapshot;
        uint128 splitFactorSnapshot;
    }

    /**
     * @notice A live position as it stands against the registry's current accrual state,
     *         without a touch.
     * @param marketId The market of the position.
     * @param size Signed units at the current split scale.
     * @param entryPrice Entry price at the current split scale.
     * @param pendingCashflow The accrual cash the next touch would settle.
     */
    struct OpenPosition {
        uint16 marketId;
        int256 size;
        uint256 entryPrice;
        int256 pendingCashflow;
    }

    /**
     * @notice The Executor's settlement instructions: result of every mutation.
     * @param positionId The record acted on (the new record after an open or reverse).
     * @param versionBefore Live epoch before the mutation.
     * @param versionAfter Live epoch after.
     * @param sizeAfter Size of the live record after the mutation.
     * @param entryAfter Entry price of the live record after the mutation, quote currency.
     * @param realizedPnl Realized PnL in USD, signed, 1e18: the quote-currency PnL at the fx of
     *        the touch.
     * @param accrualCashflow Accrual cash settled by this touch, signed, 1e18.
     */
    struct DeltaResult {
        bytes32 positionId;
        uint64 versionBefore;
        uint64 versionAfter;
        int128 sizeAfter;
        uint128 entryAfter;
        int256 realizedPnl;
        int256 accrualCashflow;
    }

    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted once per touch of a position record: an open, an increase, a reduce, a
     *         close or a settle of its accruals. An open has sizeDelta == sizeAfter, a close
     *         has sizeAfter == 0 and a settle has sizeDelta == 0. A reverse touches two
     *         records and emits twice: the close of the old one, then the open of the new one.
     *         A split rescales a record on its next touch, so after a split sizeAfter can differ
     *         from the previous sizeAfter plus sizeDelta, a settle included. The touch comes
     *         before its door's receipt in the log.
     * @param account The subaccount holding the position.
     * @param marketId The market of the position.
     * @param positionId The record's id.
     * @param sizeDelta The signed size change applied to the record, at the current split scale.
     * @param sizeAfter The record's size after the touch, at the current split scale.
     * @param price The price sizeDelta executed at, quote currency; 0 on a settle.
     * @param fx The fx the touch was priced at: 0 on a settle.
     * @param realizedPnl The PnL realized by the touch in USD, signed.
     * @param accrualCashflow The accrual cash settled by the touch, signed.
     */
    event PositionUpdated(
        bytes32 indexed account,
        uint16 indexed marketId,
        bytes32 indexed positionId,
        int256 sizeDelta,
        int128 sizeAfter,
        uint256 price,
        uint256 fx,
        int256 realizedPnl,
        int256 accrualCashflow
    );

    /**
     * @notice Emitted when the trade executor address is changed.
     * @param tradeExecutor The new trade executor address.
     */
    event TradeExecutorSet(address indexed tradeExecutor);

    /**
     * @notice Emitted when the liquidation executor address is changed.
     * @param liquidationExecutor The new liquidation executor address.
     */
    event LiquidationExecutorSet(address indexed liquidationExecutor);

    /**
     * @notice Emitted when the MarketRegistry address is changed.
     * @param marketRegistry The new MarketRegistry address.
     */
    event MarketRegistrySet(address indexed marketRegistry);

    /**
     * @notice Emitted when the per-account market cap is changed.
     * @param cap The new cap.
     */
    event MaxMarketsPerAccountSet(uint8 cap);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the caller is not the trade executor.
    error NotTradeExecutor();
    /// @notice Thrown when the caller is not the liquidation executor.
    error NotLiquidationExecutor();
    /// @notice Thrown when the market was never listed or is delisted.
    error MarketNotListed(uint16 marketId);
    /// @notice Thrown on any user operation targeting a paused market.
    error MarketPaused(uint16 marketId);
    /// @notice Thrown when fresh risk targets a market that is not ACTIVE.
    error MarketNotOpenForRisk(uint16 marketId);
    /// @notice Thrown when a main account (subId 0) would carry a position.
    error InvalidAccount(bytes32 account);
    /// @notice Thrown when no live position exists for the account and market.
    error NoPosition(bytes32 account, uint16 marketId);
    /// @notice Thrown when the size delta is zero.
    error ZeroDelta();
    /// @notice Thrown when a liquidation delta does not strictly reduce or crosses zero.
    error NotStrictReduction(bytes32 account, uint16 marketId);
    /// @notice Thrown when an open would exceed maxMarketsPerAccount.
    error TooManyMarkets(bytes32 account);
    /**
     * @notice Thrown when a size change is not a multiple of the market's step size and does
     *         not close the position.
     */
    error SizeOffStep(uint16 marketId, int256 sizeDelta, uint96 stepSize);
    /**
     * @notice Thrown when a size change would leave a position smaller than the market's min
     *         size.
     */
    error BelowMinSize(uint16 marketId, int256 sizeAfter, uint96 minSize);
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();
    /// @notice Thrown when maxMarketsPerAccount would be set to zero.
    error ZeroCap();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Applies a resolved size delta to an existing or new position. The position
     *         settles against the registry's current accrual state, and the market's book is
     *         refreshed at the mark and its bundle timestamp.
     * @param account The subaccount trading.
     * @param marketId The market traded.
     * @param sizeDelta Signed size change; direction is the sign.
     * @param execPrice The price the delta executes at.
     * @param mark The signed mark, fx and bundle timestamp the touch was priced at.
     * @return The settlement instructions for the Executor.
     */
    function applyDelta(
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        IMarketRegistry.Mark calldata mark
    ) external returns (DeltaResult memory);

    /**
     * @notice Settles a live position's pending cashflow without touching its size: the
     *         position settles against the registry's current accrual state, catches up on
     *         pending splits and re-anchors, and the market's book absorbs the change of its
     *         accrual basis.
     * @param account The subaccount holding the position.
     * @param marketId The market of the position.
     * @return The settlement instructions for the Executor: only accrualCashflow is cash.
     */
    function settle(bytes32 account, uint16 marketId) external returns (DeltaResult memory);

    /**
     * @notice Liquidation leg: strict reduce at execPrice. The position settles against the
     *         registry's current accrual state, and the market's book is refreshed at the
     *         mark and its bundle timestamp.
     * @dev Unlike applyDelta it also works on PAUSED markets.
     * @param account The subaccount liquidated.
     * @param marketId The market of the liquidated position.
     * @param sizeDelta Signed size change.
     * @param execPrice The price the reduction executes at.
     * @param mark The signed mark, fx and bundle timestamp the touch was priced at.
     * @return The settlement instructions for the Executor.
     */
    function liquidate(
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        IMarketRegistry.Mark calldata mark
    ) external returns (DeltaResult memory);

    /**
     * @notice Backstop-liquidation leg: settle accruals, realize the whole position at the
     *         mark, and refresh the market's book at the mark and its bundle timestamp.
     * @param account The subaccount liquidated.
     * @param marketId The market of the closed position.
     * @param mark The signed mark the close executes at, with its fx and bundle timestamp.
     * @return The settlement instructions for the Executor.
     */
    function closeAtMark(bytes32 account, uint16 marketId, IMarketRegistry.Mark calldata mark)
        external
        returns (DeltaResult memory);

    /**
     * @notice Sets the trade executor, the only caller of applyDelta.
     * @param tradeExecutor The new trade executor address.
     */
    function setTradeExecutor(address tradeExecutor) external;

    /**
     * @notice Sets the liquidation executor, the only caller of liquidate and closeAtMark.
     * @param liquidationExecutor The new liquidation executor address.
     */
    function setLiquidationExecutor(address liquidationExecutor) external;

    /**
     * @notice Sets the MarketRegistry.
     * @param registry The new MarketRegistry address.
     */
    function setMarketRegistry(address registry) external;

    /**
     * @notice Sets the per-account market cap. Risk admin only.
     * @param cap The new cap.
     */
    function setMaxMarketsPerAccount(uint8 cap) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice Returns the position stored under a position id.
     * @param positionId The id to query.
     * @return The position record.
     */
    function getPosition(bytes32 positionId) external view returns (Position memory);

    /**
     * @notice Returns the live-epoch position of an account in a market.
     * @param account The subaccount to query.
     * @param marketId The market to query.
     * @return pos The position record.
     * @return positionId The live epoch's position id.
     */
    function positionOf(bytes32 account, uint16 marketId)
        external
        view
        returns (Position memory pos, bytes32 positionId);

    /**
     * @notice Values a split-pending position without a touch:
     *         size × S_now / splitFactorSnapshot and entry × splitFactorSnapshot / S_now.
     * @param account The subaccount to query.
     * @param marketId The market to query.
     * @return size The size at the current split scale.
     * @return entryPrice The entry price at the current split scale.
     */
    function splitAdjustedPosition(bytes32 account, uint16 marketId)
        external
        view
        returns (int256 size, uint256 entryPrice);

    /**
     * @notice Previews the accrual cash the next touch would settle against the registry's
     *         current accrual state.
     * @param account The subaccount to query.
     * @param marketId The market to query.
     * @return Pending cash, signed.
     */
    function pendingCashflow(bytes32 account, uint16 marketId) external view returns (int256);

    /**
     * @notice Returns the live epoch of an account in a market.
     * @param account The subaccount to query.
     * @param marketId The market to query.
     * @return The live epoch.
     */
    function liveVersion(bytes32 account, uint16 marketId) external view returns (uint64);

    /**
     * @notice Computes the position id for an account, market and version.
     * @param account The subaccount.
     * @param marketId The market.
     * @param version The epoch.
     * @return The position id.
     */
    function positionIdOf(bytes32 account, uint16 marketId, uint64 version) external pure returns (bytes32);

    /**
     * @notice Returns the markets where the account has a live position.
     * @param account The subaccount to query.
     * @return The market ids.
     */
    function openMarketsOf(bytes32 account) external view returns (uint16[] memory);

    /**
     * @notice Returns every live position of the account in one call: splitAdjustedPosition
     *         and pendingCashflow for each market of openMarketsOf, in that order.
     * @param account The subaccount to query.
     * @return The live positions.
     */
    function openPositionsOf(bytes32 account) external view returns (OpenPosition[] memory);

    /**
     * @notice Returns the number of markets where the account has a live position.
     * @param account The subaccount to query.
     * @return The market count.
     */
    function countOf(bytes32 account) external view returns (uint256);

    /**
     * @notice Checks whether the account has any live position.
     * @param account The subaccount to query.
     * @return True if at least one position is live.
     */
    function hasOpenPositions(bytes32 account) external view returns (bool);
}
