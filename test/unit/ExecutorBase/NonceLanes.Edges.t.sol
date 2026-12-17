// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";

/// @notice NonceLanes edge: a lane cancel takes effect exactly the cancel delay after the call,
///         at any block time, including times whose low bits overlap the delay's.
contract NonceLanesEdgesTest is FullStackTestBase {
    function testFuzz_invalidateLane_shouldTakeEffectExactlyTheDelayLater(uint64 nowSeed, uint192 lane) public {
        uint64 nowTs = uint64(bound(nowSeed, vm.getBlockTimestamp(), type(uint32).max));
        vm.warp(nowTs);
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        assertEq(tradeExecutor.laneOf(alice, lane).invalidFrom, nowTs + CANCEL_DELAY);
    }

    /// @dev 0x...FF has every low bit set: `now | delay` and `now ^ delay` both differ from the sum.
    function test_invalidateLane_whenLowBitsOverlapTheDelay_shouldStillAdd() public {
        uint64 nowTs = uint64(vm.getBlockTimestamp() | 0xFF);
        vm.warp(nowTs);
        vm.prank(alice);
        tradeExecutor.invalidateLane(7);
        assertEq(tradeExecutor.laneOf(alice, 7).invalidFrom, nowTs + CANCEL_DELAY);
    }
}
