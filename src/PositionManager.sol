// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {RoleBase} from "./RoleBase.sol";
import {IMarketRegistry, SPLIT_ONE} from "./interfaces/IMarketRegistry.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {AccountLib} from "./libraries/AccountLib.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {PositionBookLib} from "./libraries/PositionBookLib.sol";

/**
 * @notice The position ledger: one position per subaccount and market, under an epoch that
 *         advances on every full close. The trade executor and the liquidation executor are
 *         its only writers. A touch of a live position first settles its accruals and pending
 *         splits against the market registry, then changes size and entry, and reports the
 *         change of the position's footprint to the registry's book. It holds no funds: it
 *         returns the realized PnL and the accrual cash for the caller to settle.
 */
contract PositionManager is IPositionManager, RoleBase {
    using AccountLib for bytes32;
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // market registry
    IMarketRegistry public marketRegistry;
    // trade executor: applyDelta
    address public tradeExecutor;
    // per-account cap on markets with a live position
    uint8 public maxMarketsPerAccount;
    // liquidation executor: liquidate, closeAtMark
    address public liquidationExecutor;
    // position records
    mapping(bytes32 positionId => Position position) internal _positions;
    // the live epoch of an account in a market
    mapping(bytes32 account => mapping(uint16 marketId => uint64 version)) internal _version;
    // the markets in which an account has a live position
    mapping(bytes32 account => uint16[] marketIds) internal _openMarkets;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    /// @dev Restricts the function to the trade executor.
    modifier onlyTradeExecutor() {
        _checkTradeExecutor();
        _;
    }

    /// @dev Restricts the function to the liquidation executor.
    modifier onlyLiquidationExecutor() {
        _checkLiquidationExecutor();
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
     * @notice Initializes the PositionManager.
     * @param owner_ The owner.
     * @param marketRegistry_ The market registry.
     * @param maxMarketsPerAccount_ The per-account cap on markets with a live position; nonzero.
     */
    function initialize(address owner_, address marketRegistry_, uint8 maxMarketsPerAccount_) external initializer {
        __RoleBase_init(owner_);
        if (marketRegistry_ == address(0)) revert ZeroAddress();
        if (maxMarketsPerAccount_ == 0) revert ZeroCap();
        marketRegistry = IMarketRegistry(marketRegistry_);
        maxMarketsPerAccount = maxMarketsPerAccount_;
        emit MarketRegistrySet(marketRegistry_);
        emit MaxMarketsPerAccountSet(maxMarketsPerAccount_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IPositionManager
    function setTradeExecutor(address tradeExecutor_) external onlyOwner {
        if (tradeExecutor_ == address(0)) revert ZeroAddress();
        tradeExecutor = tradeExecutor_;
        emit TradeExecutorSet(tradeExecutor_);
    }

    /// @inheritdoc IPositionManager
    function setLiquidationExecutor(address liquidationExecutor_) external onlyOwner {
        if (liquidationExecutor_ == address(0)) revert ZeroAddress();
        liquidationExecutor = liquidationExecutor_;
        emit LiquidationExecutorSet(liquidationExecutor_);
    }

    /// @inheritdoc IPositionManager
    function setMarketRegistry(address registry_) external onlyOwner {
        if (registry_ == address(0)) revert ZeroAddress();
        marketRegistry = IMarketRegistry(registry_);
        emit MarketRegistrySet(registry_);
    }

    /// @inheritdoc IPositionManager
    function setMaxMarketsPerAccount(uint8 cap) external onlyRiskAdmin {
        if (cap == 0) revert ZeroCap();
        maxMarketsPerAccount = cap;
        emit MaxMarketsPerAccountSet(cap);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc IPositionManager
    function applyDelta(
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        IMarketRegistry.Mark calldata mark
    ) external onlyTradeExecutor returns (DeltaResult memory result) {
        if (sizeDelta == 0) revert ZeroDelta();
        if (account.isMain()) revert InvalidAccount(account);
        IMarketRegistry.MarketStatus status = marketRegistry.statusOf(marketId);
        if (status == IMarketRegistry.MarketStatus.PAUSED) revert MarketPaused(marketId);
        if (status == IMarketRegistry.MarketStatus.NONE || status == IMarketRegistry.MarketStatus.DELISTED) {
            revert MarketNotListed(marketId);
        }
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(marketId);

        result.versionBefore = _currentVersion(account, marketId);
        result.versionAfter = result.versionBefore;
        result.positionId = positionIdOf(account, marketId, result.versionBefore);
        Position storage pos = _positions[result.positionId];
        PositionBookLib.Footprint memory before = PositionBookLib.footprintOf(pos);

        if (pos.size == 0) {
            if (status != IMarketRegistry.MarketStatus.ACTIVE) revert MarketNotOpenForRisk(marketId);
            _requireSizeRules(marketId, sizeDelta, sizeDelta);
            _openPosition(result, account, marketId, sizeDelta, execPrice, mark.fx, accrual);
        } else {
            // live position: settle-then-mutate
            _settlePosition(result, pos, accrual);
            int256 newSize = int256(pos.size) + sizeDelta;
            _requireSizeRules(marketId, sizeDelta, newSize);

            if ((sizeDelta > 0) == (pos.size > 0)) {
                if (status != IMarketRegistry.MarketStatus.ACTIVE) revert MarketNotOpenForRisk(marketId);
                _increasePosition(result, pos, account, marketId, sizeDelta, execPrice, mark.fx);
            } else if (newSize == 0) {
                _closePosition(result, pos, account, marketId, execPrice, mark.fx);
            } else if ((newSize > 0) == (pos.size > 0)) {
                _reducePosition(result, pos, account, marketId, sizeDelta, execPrice, mark.fx);
            } else {
                if (status != IMarketRegistry.MarketStatus.ACTIVE) revert MarketNotOpenForRisk(marketId);
                _closePosition(result, pos, account, marketId, execPrice, mark.fx);
                _openPosition(result, account, marketId, newSize, execPrice, mark.fx, accrual);
            }
        }
        _syncBook(marketId, before, result.positionId, mark);
    }

    /// @inheritdoc IPositionManager
    function settle(bytes32 account, uint16 marketId) external onlyTradeExecutor returns (DeltaResult memory result) {
        IMarketRegistry.MarketStatus status = marketRegistry.statusOf(marketId);
        if (status == IMarketRegistry.MarketStatus.PAUSED) revert MarketPaused(marketId);
        (Position storage pos, bytes32 id, uint64 vBefore) = _requireLive(account, marketId);
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(marketId);

        result.positionId = id;
        result.versionBefore = vBefore;
        result.versionAfter = vBefore;
        PositionBookLib.Footprint memory before = PositionBookLib.footprintOf(pos);

        _settlePosition(result, pos, accrual);
        result.sizeAfter = pos.size;
        result.entryAfter = pos.entryPrice;
        emit PositionUpdated(account, marketId, id, 0, result.sizeAfter, 0, 0, 0, result.accrualCashflow);

        PositionBookLib.Footprint memory after_ = PositionBookLib.footprintOf(pos);
        marketRegistry.settleBook(marketId, PositionBookLib.diff(before, after_));
    }

    /// @inheritdoc IPositionManager
    function liquidate(
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        IMarketRegistry.Mark calldata mark
    ) external onlyLiquidationExecutor returns (DeltaResult memory result) {
        if (sizeDelta == 0) revert ZeroDelta();
        (Position storage pos, bytes32 id, uint64 vBefore) = _requireLive(account, marketId);
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(marketId);

        result.positionId = id;
        result.versionBefore = vBefore;
        result.versionAfter = vBefore;
        PositionBookLib.Footprint memory before = PositionBookLib.footprintOf(pos);

        _settlePosition(result, pos, accrual);

        // strict reduce against the settled size: opposite sign, never past zero
        int256 newSize = int256(pos.size) + sizeDelta;
        if ((sizeDelta > 0) == (pos.size > 0) || (newSize != 0 && (newSize > 0) != (pos.size > 0))) {
            revert NotStrictReduction(account, marketId);
        }
        _requireSizeRules(marketId, sizeDelta, newSize);

        if (newSize == 0) {
            _closePosition(result, pos, account, marketId, execPrice, mark.fx);
        } else {
            _reducePosition(result, pos, account, marketId, sizeDelta, execPrice, mark.fx);
        }
        _syncBook(marketId, before, id, mark);
    }

    /// @inheritdoc IPositionManager
    function closeAtMark(bytes32 account, uint16 marketId, IMarketRegistry.Mark calldata mark)
        external
        onlyLiquidationExecutor
        returns (DeltaResult memory result)
    {
        (Position storage pos, bytes32 id, uint64 vBefore) = _requireLive(account, marketId);
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(marketId);

        result.positionId = id;
        result.versionBefore = vBefore;
        PositionBookLib.Footprint memory before = PositionBookLib.footprintOf(pos);
        _settlePosition(result, pos, accrual);
        _closePosition(result, pos, account, marketId, mark.price, mark.fx);
        _syncBook(marketId, before, id, mark);
    }

    /* ============================================================ */
    /* ====================== View Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IPositionManager
    function getPosition(bytes32 positionId) external view returns (Position memory) {
        return _positions[positionId];
    }

    /// @inheritdoc IPositionManager
    function positionOf(bytes32 account, uint16 marketId)
        external
        view
        returns (Position memory pos, bytes32 positionId)
    {
        positionId = positionIdOf(account, marketId, _currentVersion(account, marketId));
        pos = _positions[positionId];
    }

    /// @inheritdoc IPositionManager
    function splitAdjustedPosition(bytes32 account, uint16 marketId)
        external
        view
        returns (int256 size, uint256 entryPrice)
    {
        Position storage pos = _positions[positionIdOf(account, marketId, _currentVersion(account, marketId))];
        if (pos.size == 0) return (0, 0);
        return _splitAdjusted(pos, marketRegistry.splitFactorOf(marketId));
    }

    /// @inheritdoc IPositionManager
    function pendingCashflow(bytes32 account, uint16 marketId) external view returns (int256) {
        Position storage pos = _positions[positionIdOf(account, marketId, _currentVersion(account, marketId))];
        if (pos.size == 0) return 0;
        return _accrued(pos, marketRegistry.accrualOf(marketId));
    }

    /// @inheritdoc IPositionManager
    function liveVersion(bytes32 account, uint16 marketId) external view returns (uint64) {
        return _currentVersion(account, marketId);
    }

    /// @inheritdoc IPositionManager
    function openMarketsOf(bytes32 account) external view returns (uint16[] memory ids) {
        ids = _openMarkets[account];
    }

    /// @inheritdoc IPositionManager
    function openPositionsOf(bytes32 account) external view returns (OpenPosition[] memory open) {
        uint16[] memory ids = _openMarkets[account];
        uint256 n = ids.length;
        if (n == 0) return open;

        IMarketRegistry.Accrual[] memory accruals = marketRegistry.accrualsOf(ids);
        open = new OpenPosition[](n);
        for (uint256 i; i < n; ++i) {
            uint16 marketId = ids[i];
            Position storage pos = _positions[positionIdOf(account, marketId, _currentVersion(account, marketId))];
            OpenPosition memory entry = open[i];
            entry.marketId = marketId;
            (entry.size, entry.entryPrice) = _splitAdjusted(pos, accruals[i].splitFactor);
            entry.pendingCashflow = _accrued(pos, accruals[i]);
        }
    }

    /// @inheritdoc IPositionManager
    function countOf(bytes32 account) external view returns (uint256) {
        return _openMarkets[account].length;
    }

    /// @inheritdoc IPositionManager
    function hasOpenPositions(bytes32 account) external view returns (bool) {
        return _openMarkets[account].length != 0;
    }

    /// @inheritdoc IPositionManager
    function positionIdOf(bytes32 account, uint16 marketId, uint64 version) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(account, marketId, version));
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /// @dev Reverts unless the caller is the trade executor.
    function _checkTradeExecutor() internal view {
        if (msg.sender != tradeExecutor) revert NotTradeExecutor();
    }

    /// @dev Reverts unless the caller is the liquidation executor.
    function _checkLiquidationExecutor() internal view {
        if (msg.sender != liquidationExecutor) revert NotLiquidationExecutor();
    }

    /**
     * @notice Returns the live epoch of an account in a market. Epochs are 1-based;
     *         stored 0 reads as 1.
     * @param account The subaccount to resolve.
     * @param marketId The market to resolve.
     * @return v The live epoch.
     */
    function _currentVersion(bytes32 account, uint16 marketId) internal view returns (uint64 v) {
        v = _version[account][marketId];
        if (v == 0) v = 1;
    }

    /**
     * @notice Loads the live-epoch position and reverts if none exists.
     * @param account The subaccount to load.
     * @param marketId The market to load.
     * @return pos The live position.
     * @return id The position id.
     * @return v The live epoch.
     */
    function _requireLive(bytes32 account, uint16 marketId)
        internal
        view
        returns (Position storage pos, bytes32 id, uint64 v)
    {
        v = _currentVersion(account, marketId);
        id = positionIdOf(account, marketId, v);
        pos = _positions[id];
        if (pos.size == 0) revert NoPosition(account, marketId);
    }

    /**
     * @notice Holds a size change to the market's size rules: the delta is a multiple of the
     *         step size and the position it leaves is at least the min size. A delta that
     *         closes the position is exempt from both.
     * @param marketId The market of the position.
     * @param sizeDelta The signed size change.
     * @param newSize The signed position size after the change.
     */
    function _requireSizeRules(uint16 marketId, int256 sizeDelta, int256 newSize) internal view {
        if (newSize == 0) return;
        (uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(marketId);
        if (stepSize != 0 && SignedMath.abs(sizeDelta) % stepSize != 0) {
            revert SizeOffStep(marketId, sizeDelta, stepSize);
        }
        if (SignedMath.abs(newSize) < minSize) revert BelowMinSize(marketId, newSize, minSize);
    }

    /**
     * @notice Pushes the change of a record's footprint across a mutation to the market's
     *         book: the footprint of the live record under `positionId` after the touch
     *         minus the one read before it. A deleted record has an empty footprint. The
     *         touch's mark and its bundle timestamp go along so the registry can refresh the
     *         market at the mark the touch was priced at.
     * @param marketId The market of the position.
     * @param before The footprint read before the update.
     * @param positionId The record holding the position after the update.
     * @param mark The signed mark, fx and bundle timestamp the touch was priced at.
     */
    function _syncBook(
        uint16 marketId,
        PositionBookLib.Footprint memory before,
        bytes32 positionId,
        IMarketRegistry.Mark calldata mark
    ) internal {
        PositionBookLib.Footprint memory after_ = PositionBookLib.footprintOf(_positions[positionId]);
        marketRegistry.updateBook(marketId, PositionBookLib.diff(before, after_), mark);
    }

    /**
     * @notice Fresh open at the live epoch
     * @param result The mutation result being filled.
     * @param account The subaccount opening.
     * @param marketId The market opened.
     * @param size Signed size of the fresh position.
     * @param execPrice The entry price.
     * @param fx The USD value of one quote-currency unit, 1e18.
     * @param accrual The market's accrual state the record anchors at.
     */
    function _openPosition(
        DeltaResult memory result,
        bytes32 account,
        uint16 marketId,
        int256 size,
        uint256 execPrice,
        uint256 fx,
        IMarketRegistry.Accrual memory accrual
    ) internal {
        uint16[] storage openMarkets = _openMarkets[account];
        if (openMarkets.length >= maxMarketsPerAccount) revert TooManyMarkets(account);
        result.positionId = positionIdOf(account, marketId, result.versionAfter);
        result.sizeAfter = size.toInt128();
        result.entryAfter = execPrice.toUint128();

        Position storage pos = _positions[result.positionId];
        pos.size = result.sizeAfter;
        pos.entryPrice = result.entryAfter;
        _snapshotAccrual(pos, accrual);

        openMarkets.push(marketId);
        emit PositionUpdated(account, marketId, result.positionId, size, result.sizeAfter, execPrice, fx, 0, 0);
    }

    /**
     * @notice Settles a position's accruals against the market's accrual state, catches it up on pending
     *         splits and re-anchors it. Runs before any size or entry mutation.
     * @param result The mutation result receiving the settled cash.
     * @param pos The live position.
     * @param accrual The market's accrual state.
     */
    function _settlePosition(DeltaResult memory result, Position storage pos, IMarketRegistry.Accrual memory accrual)
        internal
    {
        result.accrualCashflow = _accrued(pos, accrual);

        if (accrual.splitFactor != pos.splitFactorSnapshot) {
            (int256 size, uint256 entryPrice) = _splitAdjusted(pos, accrual.splitFactor);
            pos.size = size.toInt128();
            pos.entryPrice = entryPrice.toUint128();
        }
        _snapshotAccrual(pos, accrual);
    }

    /**
     * @notice Increase: re-average entry, grow size, same epoch.
     * @param result The mutation result being filled.
     * @param pos The live position.
     * @param account The subaccount increasing.
     * @param marketId The market of the position.
     * @param sizeDelta Signed size change, same sign as the position.
     * @param execPrice The price the increase executes at.
     * @param fx The USD value of one quote-currency unit, 1e18.
     */
    function _increasePosition(
        DeltaResult memory result,
        Position storage pos,
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        uint256 fx
    ) internal {
        result.entryAfter = _reaverage(pos, sizeDelta, execPrice);
        pos.size = (int256(pos.size) + sizeDelta).toInt128();
        result.sizeAfter = pos.size;
        emit PositionUpdated(
            account, marketId, result.positionId, sizeDelta, result.sizeAfter, execPrice, fx, 0, result.accrualCashflow
        );
    }

    /**
     * @notice Partial reduce: realize pro-rata at execPrice, entry and epoch unchanged.
     * @param result The mutation result being filled.
     * @param pos The live position.
     * @param account The subaccount reducing.
     * @param marketId The market of the position.
     * @param sizeDelta Signed size change, opposite sign to the position.
     * @param execPrice The price the reduction executes at.
     * @param fx The USD value of one quote-currency unit, 1e18.
     */
    function _reducePosition(
        DeltaResult memory result,
        Position storage pos,
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        uint256 fx
    ) internal {
        result.realizedPnl = _realize(-sizeDelta, execPrice, pos.entryPrice, fx);
        pos.size = (int256(pos.size) + sizeDelta).toInt128();
        result.sizeAfter = pos.size;
        result.entryAfter = pos.entryPrice;
        emit PositionUpdated(
            account,
            marketId,
            result.positionId,
            sizeDelta,
            result.sizeAfter,
            execPrice,
            fx,
            result.realizedPnl,
            result.accrualCashflow
        );
    }

    /**
     * @notice Full close: realize the whole side at execPrice (the mark, in a
     *         backstop close), bump the epoch, delete the record.
     * @param result The mutation result being filled.
     * @param pos The live position.
     * @param account The subaccount closing.
     * @param marketId The market of the position.
     * @param execPrice The price the close executes at.
     * @param fx The USD value of one quote-currency unit, 1e18.
     */
    function _closePosition(
        DeltaResult memory result,
        Position storage pos,
        bytes32 account,
        uint16 marketId,
        uint256 execPrice,
        uint256 fx
    ) internal {
        int256 size = pos.size;
        result.realizedPnl = _realize(size, execPrice, pos.entryPrice, fx);
        result.versionAfter = _bumpAndDelete(account, marketId, result.positionId, result.versionBefore);
        emit PositionUpdated(
            account, marketId, result.positionId, -size, 0, execPrice, fx, result.realizedPnl, result.accrualCashflow
        );
    }

    /**
     * @notice Ends an epoch: bump the live version by exactly 1, delete the old
     *         record and drop it from the market's live-position count.
     * @param account The subaccount whose epoch ends.
     * @param marketId The market of the position.
     * @param id The record to delete.
     * @param vBefore The epoch being ended.
     * @return vAfter The new live epoch.
     */
    function _bumpAndDelete(bytes32 account, uint16 marketId, bytes32 id, uint64 vBefore)
        internal
        returns (uint64 vAfter)
    {
        vAfter = vBefore + 1;
        _version[account][marketId] = vAfter;
        delete _positions[id];
        // the id is in the list: the last id takes its place unless it is the last itself
        uint16[] storage openMarkets = _openMarkets[account];
        uint256 last = openMarkets.length - 1;
        for (uint256 i = 0; i < last; ++i) {
            if (openMarkets[i] != marketId) continue;
            openMarkets[i] = openMarkets[last];
            break;
        }
        openMarkets.pop();
    }

    /**
     * @notice Cash a position has accrued since its snapshot: baseUnits × (index − snapshot) / 1e18,
     *         rounded toward −∞ by CashLib.cash, with baseUnits the size at its snapshot scale.
     *         Signed, positive credits the trader.
     * @param pos The position.
     * @param accrual The market's accrual state.
     * @return Accrued cash.
     */
    function _accrued(Position storage pos, IMarketRegistry.Accrual memory accrual) internal view returns (int256) {
        uint256 baseUnits = SignedMath.abs(pos.size) * SPLIT_ONE / pos.splitFactorSnapshot;
        int256 delta = _sideIndex(accrual, pos.size) - pos.accrualSnapshot;
        return CashLib.cash(baseUnits.toInt256(), delta);
    }

    /**
     * @notice A position's size and entry price rescaled from its snapshot split factor
     *         to the given one.
     * @param pos The position.
     * @param splitFactor The split factor to rescale to.
     * @return size Signed size at the given scale.
     * @return entryPrice Entry price at the given scale.
     */
    function _splitAdjusted(Position storage pos, uint128 splitFactor)
        internal
        view
        returns (int256 size, uint256 entryPrice)
    {
        uint128 sSnap = pos.splitFactorSnapshot;
        size = int256(pos.size) * int256(uint256(splitFactor)) / int256(uint256(sSnap));
        entryPrice = uint256(pos.entryPrice) * sSnap / splitFactor;
    }

    /**
     * @notice Snapshots a position's accrual index and split factor from the market's accrual state.
     * @param pos The position to snapshot, with its size already set.
     * @param accrual The market's accrual state.
     */
    function _snapshotAccrual(Position storage pos, IMarketRegistry.Accrual memory accrual) internal {
        pos.accrualSnapshot = _sideIndex(accrual, pos.size).toInt128();
        pos.splitFactorSnapshot = accrual.splitFactor;
    }

    /**
     * @notice The index for the side of a signed size.
     * @param accrual The market's accrual state.
     * @param size The signed position size.
     * @return The long index for a positive size, the short index otherwise.
     */
    function _sideIndex(IMarketRegistry.Accrual memory accrual, int256 size) internal pure returns (int256) {
        return size > 0 ? accrual.indexLong : accrual.indexShort;
    }

    /**
     * @notice Re-averages entry: (|s|·e + |d|·exec) / (|s| + |d|), rounded against
     *         the trader — up for longs, down for shorts.
     * @param pos The position to re-average.
     * @param sizeDelta The added size.
     * @param execPrice The price of the added size.
     * @return entryAfter The new entry price.
     */
    function _reaverage(Position storage pos, int256 sizeDelta, uint256 execPrice)
        internal
        returns (uint128 entryAfter)
    {
        uint256 s = SignedMath.abs(pos.size);
        uint256 d = SignedMath.abs(sizeDelta);
        uint256 notional = s * pos.entryPrice + d * execPrice;
        entryAfter = (pos.size > 0 ? Math.ceilDiv(notional, s + d) : notional / (s + d)).toUint128();
        pos.entryPrice = entryAfter;
    }

    /**
     * @notice realized = closedUnits × (price − entry) / 1e18 in the quote currency, floored,
     *         then × fx / 1e18 into USD, floored again: a gain rounds down and a loss rounds up
     *         in magnitude at both steps. The fx is the one signed with the price, never the
     *         fx at position entry. Margin values an open leg with the same two CashLib calls,
     *         so a close at the mark realizes exactly the UPnL the margin read reported.
     * @param closedUnits The closed units; the sign is the position's side.
     * @param price The price the units close at, quote currency.
     * @param entry The entry price, quote currency.
     * @param fx The USD value of one quote-currency unit, 1e18.
     * @return Realized PnL in USD, signed.
     */
    function _realize(int256 closedUnits, uint256 price, uint256 entry, uint256 fx) internal pure returns (int256) {
        return CashLib.toUsd(CashLib.cash(closedUnits, price.toInt256() - entry.toInt256()), fx);
    }
}
