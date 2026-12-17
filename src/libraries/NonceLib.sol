// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @notice The sequencing state of one of a signer's nonce lanes.
 * @param next The sequence the lane executes next.
 * @param invalidFrom 0 = live; else the timestamp from which the whole lane is canceled for good.
 * @param filled How much of the intent holding the next sequence is filled, in the intent's own
 *        units; 0 = no intent holds it.
 */
struct LaneState {
    uint64 next;
    uint64 invalidFrom;
    uint128 filled;
}

/**
 * @title NonceLib
 * @notice Two-dimensional nonces: nonce = lane(192) | seq(64). Lanes are independent and
 *         unordered; within a lane, sequences execute strictly in order. A cancel kills the whole
 *         lane once effective.
 */
library NonceLib {
    // bits of a nonce holding the seq; the lane takes the rest
    uint256 internal constant SEQ_BITS = 64;

    /**
     * @notice Packs a lane and a sequence into one nonce.
     * @param lane The lane.
     * @param seq The sequence within the lane.
     * @return The nonce: lane(192) | seq(64).
     */
    function pack(uint192 lane, uint64 seq) internal pure returns (uint256) {
        return (uint256(lane) << SEQ_BITS) | uint256(seq);
    }

    /**
     * @notice The lane of a nonce.
     * @param nonce The nonce.
     * @return The lane: the nonce's high 192 bits.
     */
    function getLane(uint256 nonce) internal pure returns (uint192) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint192(nonce >> SEQ_BITS);
    }

    /**
     * @notice The sequence of a nonce within its lane.
     * @param nonce The nonce.
     * @return The sequence: the nonce's low 64 bits.
     */
    function getSeq(uint256 nonce) internal pure returns (uint64) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(nonce);
    }

    /**
     * @notice True if the lane is canceled: a cancel is set and its effective time has been
     *         reached. A pending cancel leaves the lane executable.
     * @param laneState The lane state.
     * @return True if no sequence of the lane may execute.
     */
    function isInvalid(LaneState storage laneState) internal view returns (bool) {
        uint64 invalidFrom = laneState.invalidFrom;
        return invalidFrom != 0 && block.timestamp >= invalidFrom;
    }

    /**
     * @notice Advances the lane past a completed sequence. The caller has checked
     *         that seq is the lane's next sequence and the lane is not canceled. Completing the
     *         last sequence, type(uint64).max, leaves no sequence to advance to, so it cancels
     *         the lane from now instead; otherwise a set cancel stays in place.
     * @param laneState The lane state.
     * @param seq The completed sequence.
     */
    function consume(LaneState storage laneState, uint64 seq) internal {
        laneState.filled = 0;
        if (seq == type(uint64).max) {
            // forge-lint: disable-next-line(unsafe-typecast)
            laneState.invalidFrom = uint64(block.timestamp);
        } else {
            laneState.next = seq + 1;
        }
    }

    /**
     * @notice Cancels seq and every earlier sequence of the lane, as if seq had completed. A
     *         seq the lane is already past, or a canceled lane, is left unchanged.
     * @param laneState The lane state.
     * @param seq The sequence to cancel through.
     * @return True if the lane changed.
     */
    function cancelThrough(LaneState storage laneState, uint64 seq) internal returns (bool) {
        if (seq < laneState.next || isInvalid(laneState)) return false;
        consume(laneState, seq);
        return true;
    }

    /**
     * @notice Schedules the cancel of the whole lane. One-way: a lane already holding a cancel,
     *         pending or effective, is left unchanged.
     * @param laneState The lane state.
     * @param effectiveFrom The timestamp from which the lane is canceled; nonzero.
     * @return True if the cancel was scheduled, false if the lane already held one.
     */
    function invalidate(LaneState storage laneState, uint64 effectiveFrom) internal returns (bool) {
        if (laneState.invalidFrom != 0) return false;
        laneState.invalidFrom = effectiveFrom;
        return true;
    }
}
