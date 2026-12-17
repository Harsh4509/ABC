// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title IKeeperBase
 * @notice The keeper gate shared by every executor door: allowlist, halt and operation sequence.
 */
interface IKeeperBase {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when a keeper is added or removed.
     * @param keeper The keeper address.
     * @param allowed True if added.
     */
    event KeeperSet(address indexed keeper, bool allowed);

    /**
     * @notice Emitted when a halter is added or removed.
     * @param halter The halter address.
     * @param allowed True if added.
     */
    event HalterSet(address indexed halter, bool allowed);

    /**
     * @notice Emitted when the door halts or the halt is lifted; not on a no-op call.
     * @param by The caller.
     * @param halted True if the door is now halted.
     */
    event HaltSet(address indexed by, bool halted);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the caller is not a keeper.
    error NotKeeper();

    /// @notice Thrown when a halted door is called: by a keeper, or by the LP on the LP equity door.
    error Halted();

    /// @notice Thrown when the caller may not halt this door.
    error NotHalter();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Adds or removes a keeper. Owner only.
     * @param keeper The keeper address.
     * @param allowed True to add.
     */
    function setKeeper(address keeper, bool allowed) external;

    /**
     * @notice Adds or removes a halter. Security admin only.
     * @param halter The halter address.
     * @param allowed True to add.
     */
    function setHalter(address halter, bool allowed) external;

    /**
     * @notice Halts this door: every keeper entry point reverts with Halted until the security
     *         admin lifts it. Callable by any halter. A no-op on a halted door.
     */
    function halt() external;

    /**
     * @notice Lifts the halt on this door. Security admin only. A no-op on a door that is not halted.
     */
    function unhalt() external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice True if the address may call this door's keeper entry points.
     * @param keeper The address to query.
     * @return True if allowed.
     */
    function keepers(address keeper) external view returns (bool);

    /**
     * @notice True if the address may halt this door.
     * @param halter The address to query.
     * @return True if allowed.
     */
    function halters(address halter) external view returns (bool);

    /**
     * @notice True while this door refuses every keeper call.
     * @return True if the door is halted.
     */
    function halted() external view returns (bool);

    /**
     * @notice This door's operation sequence: one per successful keeper operation, gap-free.
     * @return The operation sequence.
     */
    function opSeq() external view returns (uint64);
}
