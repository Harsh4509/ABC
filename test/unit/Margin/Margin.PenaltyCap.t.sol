// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice capPenalty = min(raw, clamp0(freeAfterCuts − minFreeAfter)) — pure helper. The floor
/// keeps the cuts' outcome: MMR_open after a restoring plan, else the least free equity that
/// still strictly improves the free/MMR ratio (never below BMR_open); 0 for an invalid plan.
contract MarginPenaltyCapTest is MarginTestBase {
    function test_RawSmallest() public view {
        assertEq(margin.capPenalty(100e18, 500e18, 1000e18, 1000e18, 200e18, 70e18), 100e18);
    }

    function test_Restored_MmrFloorBinds() public view {
        assertEq(margin.capPenalty(900e18, 500e18, 1000e18, 1000e18, 200e18, 70e18), 800e18);
    }

    function test_ImprovedOnly_RatioFloorBinds() public view {
        // 400/600 > 500/1000: the floor is ⌊500 × 600 / 1000⌋ + 1 wei = 300e18 + 1
        assertEq(margin.capPenalty(900e18, 500e18, 1000e18, 400e18, 600e18, 100e18), 100e18 - 1);
    }

    function test_ImprovedOnly_BmrFloorBinds() public view {
        // ratio floor ⌊100 × 600 / 1000⌋ + 1 = 61 sits below BMR_open 350
        assertEq(margin.capPenalty(900e18, 100e18, 1000e18, 400e18, 600e18, 350e18), 50e18);
    }

    function test_NeitherRestoredNorImproved_Zero() public view {
        // 100/200 == 500/1000: not strictly improved
        assertEq(margin.capPenalty(100e18, 500e18, 1000e18, 100e18, 200e18, 70e18), 0);
    }

    function test_NegativeFree_Zero() public view {
        assertEq(margin.capPenalty(100e18, 500e18, 1000e18, -50e18, 0, 0), 0);
    }

    /// Full-flatten shape: mmrOpenAfter == 0 ⇒ cap = min(raw, free) — the fee takes at most
    /// what's left, so flattening always completes (free1 ≥ 0).
    function test_FullFlatten_CapIsRemainingFreeEquity() public view {
        assertEq(margin.capPenalty(500e18, 100e18, 1000e18, 220e18, 0, 0), 220e18);
    }

    function test_ExactBoundary_HeadroomEqualsRaw() public view {
        assertEq(margin.capPenalty(300e18, 500e18, 1000e18, 500e18, 200e18, 70e18), 300e18);
    }

    function testFuzz_NeverBlocksOrDowngradesAValidPlan(
        uint256 raw,
        uint256 mmrBefore,
        uint256 bmrBefore,
        uint256 freeBeforeSeed,
        int256 freeAfterCuts,
        uint256 mmrAfter,
        uint256 bmrAfter
    ) public view {
        raw = bound(raw, 0, 1e30);
        mmrBefore = bound(mmrBefore, 1, 1e30);
        bmrBefore = bound(bmrBefore, 0, mmrBefore - 1);
        int256 freeBefore = int256(bound(freeBeforeSeed, bmrBefore, mmrBefore - 1));
        freeAfterCuts = bound(freeAfterCuts, -1e30, 1e30);
        mmrAfter = bound(mmrAfter, 0, mmrBefore);
        bmrAfter = bound(bmrAfter, 0, mmrAfter);

        bool restored = freeAfterCuts >= int256(mmrAfter);
        bool valid = restored || freeAfterCuts * int256(mmrBefore) > freeBefore * int256(mmrAfter);

        uint256 capped = margin.capPenalty(raw, freeBefore, mmrBefore, freeAfterCuts, mmrAfter, bmrAfter);
        int256 freeAfter = freeAfterCuts - int256(ScaleLib.toWad(ScaleLib.toUnitsFloor(capped)));

        assertLe(capped, raw);
        if (!valid) assertEq(capped, 0);
        if (valid) {
            assertTrue(
                freeAfter >= int256(mmrAfter) || freeAfter * int256(mmrBefore) > freeBefore * int256(mmrAfter),
                "valid plan blocked"
            );
        }
        if (restored) assertGe(freeAfter, int256(mmrAfter), "restored plan downgraded");
        if (capped > 0) assertGe(freeAfter, int256(bmrAfter), "below BMR_open");
    }
}
