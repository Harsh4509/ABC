// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

/// @notice NonceLib against a plain reference: packing round-trips, consuming moves the lane
///         past the seq and clears progress, the last seq cancels the lane for good, a cancel
///         through a seq below the head or on a canceled lane does nothing, and a lane is
///         invalidated at most once.
contract NonceLibFuzzTest is Test {
    LaneState internal lane;

    function testFuzz_pack_shouldRoundTrip(uint192 laneId, uint64 seq) public pure {
        uint256 n = NonceLib.pack(laneId, seq);
        assertEq(NonceLib.getLane(n), laneId);
        assertEq(NonceLib.getSeq(n), seq);
        assertEq(n, uint256(laneId) * 2 ** 64 + seq);
    }

    function testFuzz_consume_shouldMovePastTheSeqAndClearProgress(uint64 next, uint64 seq, uint128 filled) public {
        seq = uint64(bound(seq, 0, type(uint64).max - 1));
        lane = LaneState({next: next, invalidFrom: 0, filled: filled});
        NonceLib.consume(lane, seq);
        assertEq(lane.next, seq + 1);
        assertEq(lane.filled, 0);
        assertEq(lane.invalidFrom, 0);
    }

    function testFuzz_consume_whenLastSeq_shouldCancelTheLaneNow(uint64 next, uint128 filled, uint64 nowTs) public {
        nowTs = uint64(bound(nowTs, 1, type(uint64).max));
        vm.warp(nowTs);
        lane = LaneState({next: next, invalidFrom: 0, filled: filled});
        NonceLib.consume(lane, type(uint64).max);
        assertEq(lane.next, next, "the head does not move");
        assertEq(lane.filled, 0);
        assertEq(lane.invalidFrom, nowTs);
        assertTrue(NonceLib.isInvalid(lane));
    }

    function testFuzz_cancelThrough_shouldMatchTheReference(
        uint64 next,
        uint64 invalidFrom,
        uint128 filled,
        uint64 seq,
        uint64 nowTs
    ) public {
        nowTs = uint64(bound(nowTs, 1, type(uint64).max));
        vm.warp(nowTs);
        lane = LaneState({next: next, invalidFrom: invalidFrom, filled: filled});
        bool invalid = invalidFrom != 0 && nowTs >= invalidFrom;
        bool expected = seq >= next && !invalid;

        bool got = NonceLib.cancelThrough(lane, seq);

        assertEq(got, expected);
        if (!expected) {
            assertEq(lane.next, next);
            assertEq(lane.invalidFrom, invalidFrom);
            assertEq(lane.filled, filled);
        } else if (seq == type(uint64).max) {
            assertEq(lane.invalidFrom, nowTs);
            assertEq(lane.filled, 0);
        } else {
            assertEq(lane.next, seq + 1);
            assertEq(lane.filled, 0);
        }
    }

    function testFuzz_isInvalid_shouldBeInclusiveFromItsTime(uint64 invalidFrom, uint64 nowTs) public {
        nowTs = uint64(bound(nowTs, 1, type(uint64).max));
        vm.warp(nowTs);
        lane.invalidFrom = invalidFrom;
        assertEq(NonceLib.isInvalid(lane), invalidFrom != 0 && nowTs >= invalidFrom);
    }

    function testFuzz_invalidate_shouldTakeOnlyOnce(uint64 first, uint64 second) public {
        first = uint64(bound(first, 1, type(uint64).max));
        assertTrue(NonceLib.invalidate(lane, first));
        assertEq(lane.invalidFrom, first);
        assertFalse(NonceLib.invalidate(lane, second), "a second invalidation took effect");
        assertEq(lane.invalidFrom, first);
    }
}
