// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {RoleBase} from "./RoleBase.sol";
import {IKeeperBase} from "./interfaces/IKeeperBase.sol";

/**
 * @notice The keeper gate every executor door inherits: the roles, the keeper allowlist, the
 *         door's halt and its operation sequence. Inherited, so its storage carries a gap.
 *
 *         The halt is per door. Each door halts on its own and halting every door stops the
 *         deployment; the caller batches the calls. Only the halters may halt, and only the
 *         security admin lifts a halt and edits the halter list.
 */
abstract contract KeeperBase is IKeeperBase, RoleBase {
    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // allowed keepers
    mapping(address keeper => bool) public keepers;
    // this door's operation sequence: one per successful keeper operation, gap-free
    uint64 public opSeq;
    // true while this door refuses every keeper call; shares opSeq's slot, which every keeper
    // operation touches anyway, so the check is a warm read
    bool public halted;
    // addresses that may halt this door
    mapping(address halter => bool) public halters;

    uint256[47] private __gap;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    /**
     * @dev The keeper gate: an allowed keeper, on a door that is not halted. Every keeper entry
     *      point carries it, so no door can exist without the halt check.
     */
    modifier onlyKeeper() {
        _checkKeeper();
        _;
    }

    /* ============================================================ */
    /* ======================= Initializer ======================== */
    /* ============================================================ */

    /**
     * @notice Initializes the role base. The keeper allowlist and the halter list start empty.
     * @param owner_ The owner.
     */
    function __KeeperBase_init(address owner_) internal onlyInitializing {
        __RoleBase_init(owner_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IKeeperBase
    function setKeeper(address keeper, bool allowed) external onlyOwner {
        keepers[keeper] = allowed;
        emit KeeperSet(keeper, allowed);
    }

    /// @inheritdoc IKeeperBase
    function setHalter(address halter, bool allowed) external onlySecurityAdmin {
        halters[halter] = allowed;
        emit HalterSet(halter, allowed);
    }

    /// @inheritdoc IKeeperBase
    function halt() external {
        if (!halters[msg.sender]) revert NotHalter();
        // a no-op on a halted door, so a batch that halts every door succeeds whatever is halted
        if (halted) return;
        halted = true;
        emit HaltSet(msg.sender, true);
    }

    /// @inheritdoc IKeeperBase
    function unhalt() external onlySecurityAdmin {
        if (!halted) return;
        halted = false;
        emit HaltSet(msg.sender, false);
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @dev Reverts unless the caller is an allowed keeper and the door is not halted. Kept out
     *      of the modifier so the check is stored once rather than at every keeper entry point.
     */
    function _checkKeeper() internal view {
        if (!keepers[msg.sender]) revert NotKeeper();
        if (halted) revert Halted();
    }
}
