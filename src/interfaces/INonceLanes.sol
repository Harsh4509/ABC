// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LaneState} from "../libraries/NonceLib.sol";

/**
 * @notice A nonce a keeper cancels on a signer's behalf.
 * @param signer The nonce's signer.
 * @param nonce The nonce: lane(192) | seq(64).
 */
struct NonceCancel {
    address signer;
    uint256 nonce;
}

/**
 * @title INonceLanes
 * @notice The two-dimensional nonces a door's intents carry: nonce = lane(192) | seq(64). Each
 *         door keeps its own lanes per signer. Lanes are independent and unordered; within a
 *         lane, sequences execute strictly in order. The signer cancels a whole lane, after the
 *         door's cancel delay; a keeper cancels a nonce and every earlier sequence of its lane, at
 *         once.
 */
interface INonceLanes {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when a signer cancels a whole lane.
     * @param signer The signer who canceled.
     * @param lane The lane canceled.
     * @param effectiveFrom The timestamp from which the cancel is effective.
     */
    event LaneInvalidated(address indexed signer, uint192 indexed lane, uint64 effectiveFrom);

    /**
     * @notice Emitted when a keeper cancels a signer's nonce and every earlier sequence of its
     *         lane. Canceling the last sequence, type(uint64).max, closes the lane at once.
     * @param signer The nonce's signer.
     * @param lane The nonce's lane.
     * @param throughSeq The nonce's seq: the lane's sequences up to and including it are canceled.
     */
    event NoncesCanceled(address indexed signer, uint192 indexed lane, uint64 throughSeq);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the nonce's seq is not its lane's next sequence.
    error NonceOutOfSequence(uint256 nonce, uint64 expectedSeq);
    /// @notice Thrown when the nonce's lane is canceled: its cancel is effective.
    error LaneInvalid(uint192 lane);
    /// @notice Thrown when the lane already has a cancel, pending or effective.
    error LaneAlreadyInvalidated(uint192 lane);

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Trustless cancel of a whole lane of the caller's on this door, callable by the
     *         signer directly, even while the door is halted. Effective after the door's cancel
     *         delay: the trade door's cancelDelay, at once on the account door.
     * @param lane The lane to cancel.
     */
    function invalidateLane(uint192 lane) external;

    /**
     * @notice Cancels signers' nonces on their behalf, effective at once: the keeper's on-chain
     *         record of intents the signers canceled off chain. Each nonce is canceled with
     *         every earlier sequence of its lane, as if it had completed; the lane's later
     *         sequences stay live. A nonce its lane is already past, or on a canceled lane, is
     *         skipped, so a batch may repeat nonces.
     * @param cancels The nonces to cancel.
     */
    function keeperCancelNonces(NonceCancel[] calldata cancels) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The sequence a signer's lane executes next, unless the lane is canceled.
     * @param signer The lane's owner.
     * @param lane The lane.
     * @return The next sequence.
     */
    function nextSeq(address signer, uint192 lane) external view returns (uint64);

    /**
     * @notice The sequencing state of a signer's lane: its next sequence and its cancel, if any.
     * @param signer The lane's owner.
     * @param lane The lane.
     * @return The lane state.
     */
    function laneOf(address signer, uint192 lane) external view returns (LaneState memory);
}
