// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {Test} from "forge-std/Test.sol";

import {TradeExecutor} from "src/TradeExecutor.sol";

import {TradeLaneHandler} from "./handlers/TradeLaneHandler.sol";

/// @notice The trade door's sequencing under random partial fills, splits and cancels: no intent
///         fills beyond the size it was signed for, measured in its own units across every
///         split; a finished or canceled intent never fills again; lanes only move forward and
///         a cancel is never undone; the held-intent view agrees with the lane; and every
///         successful fill carries exactly one operation sequence number.
contract TradeLaneInvariantsTest is Test {
    TradeLaneHandler internal handler;
    TradeExecutor internal door;

    function setUp() public {
        handler = new TradeLaneHandler();
        door = TradeExecutor(handler.door());
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.sign.selector;
        selectors[1] = handler.sign.selector;
        selectors[2] = handler.fill.selector;
        selectors[3] = handler.fillHead.selector;
        selectors[4] = handler.fillHead.selector;
        selectors[5] = handler.split.selector;
        selectors[6] = handler.keeperCancel.selector;
        selectors[7] = handler.invalidate.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariant_noRecordedViolation() public view {
        assertFalse(handler.violated(), handler.violationReason());
    }

    function invariant_noIntentFillsBeyondItsSignedSize() public view {
        uint256 n = handler.ghostCount();
        for (uint256 i; i < n; ++i) {
            TradeLaneHandler.Ghost memory g = handler.ghost(i);
            assertLe(g.filledExactE18, SignedMath.abs(g.intent.sizeDelta) * 1e18, "an intent overfilled");
        }
    }

    function invariant_opSeqCountsEveryFillOnce() public view {
        assertEq(door.opSeq(), handler.expectedOpSeq());
    }

    function afterInvariant() external view {
        // the run must exercise the interesting paths, not only refusals
        if (handler.ghostCount() > 8) assertGt(handler.fillsDone(), 0, "no fill ever landed");
    }
}
