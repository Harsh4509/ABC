// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {KeeperBase} from "./KeeperBase.sol";
import {INonceLanes, NonceCancel} from "./interfaces/INonceLanes.sol";
import {LaneState, NonceLib} from "./libraries/NonceLib.sol";

/**
 * @notice The nonce lanes the intent doors (trade, account) share: the lane state per signer, the
 *         signer's own lane cancel, the keeper's nonce cancel and the lane views. A door checks
 *         and advances a lane itself as it executes an intent, and sets how long a signer's
 *         cancel waits through _laneCancelDelay. Inherited, so its storage carries a gap.
 */
abstract contract NonceLanes is KeeperBase, INonceLanes {
    using NonceLib for uint256;
    using NonceLib for LaneState;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // sequencing state of each of a signer's lanes
    mapping(address signer => mapping(uint192 lane => LaneState state)) internal _lanes;

    uint256[49] private __gap;

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc INonceLanes
    function invalidateLane(uint192 lane) external {
        uint64 effectiveFrom = (block.timestamp + _laneCancelDelay()).toUint64();
        bool scheduled = _lanes[msg.sender][lane].invalidate(effectiveFrom);
        if (!scheduled) revert LaneAlreadyInvalidated(lane);
        emit LaneInvalidated(msg.sender, lane, effectiveFrom);
    }

    /// @inheritdoc INonceLanes
    function keeperCancelNonces(NonceCancel[] calldata cancels) external onlyKeeper {
        for (uint256 i; i < cancels.length; ++i) {
            address signer = cancels[i].signer;
            uint256 nonce = cancels[i].nonce;
            uint192 lane = nonce.getLane();
            uint64 seq = nonce.getSeq();
            if (_lanes[signer][lane].cancelThrough(seq)) emit NoncesCanceled(signer, lane, seq);
        }
    }

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /// @inheritdoc INonceLanes
    function nextSeq(address signer, uint192 lane) external view returns (uint64) {
        return _lanes[signer][lane].next;
    }

    /// @inheritdoc INonceLanes
    function laneOf(address signer, uint192 lane) external view returns (LaneState memory) {
        return _lanes[signer][lane];
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice How long a signer's lane cancel waits before it takes effect on this door.
     * @return The delay, in seconds; 0 = at once.
     */
    function _laneCancelDelay() internal view virtual returns (uint64);
}
