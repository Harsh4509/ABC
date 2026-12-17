// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager} from "./IAccountManager.sol";
import {IPricingBase, PriceBundle} from "./IPricingBase.sol";

/**
 * @title ILPEquity
 * @notice The LP's equity door: keepers push signed marks in batches, rounds certify how
 *         fresh the marks behind the registry's book value are, and the LP withdraws
 *         against its equity only on a fresh, complete round.
 */
interface ILPEquity is IPricingBase {
    /* ============================================================ */
    /* ===================== Structs & Enums ====================== */
    /* ============================================================ */

    /**
     * @notice One pricing round: the bundles pushed since it opened, until every listed
     *         market was covered or a bundle fell outside the window.
     * @param id The round number, from 1.
     * @param oldest The earliest bundle timestamp in the round; the round's freshness floor.
     * @param newest The latest bundle timestamp in the round.
     * @param covered Listed markets counted so far, each once.
     * @param complete True once covered reached the registry's listed count.
     */
    struct Round {
        uint64 id;
        uint64 oldest;
        uint64 newest;
        uint32 covered;
        bool complete;
    }

    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when a round opens.
     * @param roundId The new round.
     * @param timestamp The bundle timestamp it opened at.
     */
    event RoundStarted(uint64 indexed roundId, uint64 timestamp);

    /**
     * @notice Emitted when an open round is replaced by a bundle outside its window.
     * @param roundId The abandoned round.
     * @param covered The markets it had counted.
     */
    event RoundAbandoned(uint64 indexed roundId, uint32 covered);

    /**
     * @notice Emitted when a round has counted every listed market.
     * @param roundId The completed round.
     * @param completeAt The round's freshness floor: its oldest bundle timestamp.
     * @param covered The markets counted.
     */
    event RoundCompleted(uint64 indexed roundId, uint64 completeAt, uint32 covered);

    /**
     * @notice Emitted on every push.
     * @param opSeq This door's operation sequence.
     * @param roundId The round the push counted toward.
     * @param timestamp The bundle timestamp.
     * @param count The quotes in the bundle.
     */
    event MarksPushed(uint64 indexed opSeq, uint64 indexed roundId, uint64 timestamp, uint256 count);

    /**
     * @notice Emitted when the LP withdraws against its equity.
     * @param amount The amount paid out, token units.
     * @param equity The equity before the withdrawal, 1e18.
     */
    event LPWithdrawn(uint256 amount, int256 equity);

    /**
     * @notice Emitted when the round window is changed.
     * @param window The new window, seconds.
     */
    event WindowSet(uint64 window);

    /**
     * @notice Emitted when the maximum age of a complete round at withdrawal is changed.
     * @param maxAge The new maximum age, seconds.
     */
    event MaxAgeSet(uint64 maxAge);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the caller is not the LP address.
    error NotLP();
    /// @notice Thrown when a bundle carries no quotes.
    error EmptyBundle();
    /// @notice Thrown when a withdrawal has no complete round, or the last one is older than maxAge.
    error NoFreshRound(uint64 completeAt);
    /// @notice Thrown when a withdrawal exceeds the equity floored to token units.
    error ExceedsWithdrawable(uint256 requested, uint256 withdrawable);
    /// @notice Thrown when a withdrawal amount is zero.
    error ZeroAmount();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Applies a verified bundle's marks to the registry's book and counts the round.
     *         A bundle opens a round when none is open, when the last one completed, or when
     *         its timestamp falls outside the open round's window, which abandons that round.
     *         Every market in the bundle counts once per round, whether the registry applied
     *         the mark or kept a fresher one. The round completes when the count reaches the
     *         registry's listed count. Keepers only.
     * @param bundle The signed price bundle.
     */
    function pushMarks(PriceBundle calldata bundle) external;

    /**
     * @notice Pays collateral out of the LP account to the LP address, at most its equity
     *         floored to token units; the LP account may go negative. Requires a complete
     *         round no older than maxAge and the door not halted. LP address only.
     * @param amount The amount to withdraw, token units.
     */
    function withdraw(uint256 amount) external;

    /**
     * @notice Sets the round window: the maximum spread of bundle timestamps inside one round.
     *         Security admin only.
     * @param window The new window, seconds.
     */
    function setWindow(uint64 window) external;

    /**
     * @notice Sets the maximum age of a complete round at withdrawal. Security admin only.
     * @param maxAge The new maximum age, seconds.
     */
    function setMaxAge(uint64 maxAge) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The LP's equity: its ledger balance in wad plus the registry's book value
     *         floored to wad. Exact at the marks the registry holds.
     * @return The equity, 1e18, signed.
     */
    function equity() external view returns (int256);

    /**
     * @notice What the LP could withdraw now: its equity floored to token units, or zero
     *         without a fresh complete round or while the door is halted. The ledger balance
     *         does not bound it.
     * @return The withdrawable amount, token units.
     */
    function withdrawable() external view returns (uint256);

    /**
     * @notice The current round.
     * @return The round.
     */
    function currentRound() external view returns (Round memory);

    /**
     * @notice The freshness floor of the last complete round.
     * @return The oldest bundle timestamp of the last complete round; 0 when the current
     *         round is not complete.
     */
    function completeAt() external view returns (uint64);

    /**
     * @notice The round that last counted a market.
     * @param marketId The market to query.
     * @return The round id.
     */
    function roundSeen(uint16 marketId) external view returns (uint64);

    /**
     * @notice The round window, seconds.
     * @return The window, seconds.
     */
    function window() external view returns (uint64);

    /**
     * @notice The maximum age of a complete round at withdrawal, seconds.
     * @return The maximum age, seconds.
     */
    function maxAge() external view returns (uint64);

    /**
     * @notice The account ledger.
     * @return The AccountManager contract.
     */
    function accountManager() external view returns (IAccountManager);
}
