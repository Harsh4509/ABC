// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";

/// @notice PositionManager step and minimum size rules on trades and liquidations.
contract PositionManagerSizeRulesTest is PositionManagerTestBase {
    function test_applyDelta_whenOpenOffStep_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, int256(0.075e18), uint96(0.01e18))
        );
        _open(ALICE_SUB_1, MKT, 0.075e18, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, -int256(0.075e18), uint96(0.01e18))
        );
        _open(ALICE_SUB_1, MKT, -0.075e18, MARK);
    }

    function test_applyDelta_whenOpenBelowMinSize_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(0.04e18), uint96(0.05e18))
        );
        _open(ALICE_SUB_1, MKT, 0.04e18, MARK);

        // exactly the min opens
        IPositionManager.DeltaResult memory r = _open(ALICE_SUB_1, MKT, 0.05e18, MARK);
        assertEq(r.sizeAfter, 0.05e18);
    }

    function test_applyDelta_whenIncreaseOrReduceOffStep_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);
        _open(ALICE_SUB_1, MKT, 1e18, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, int256(0.015e18), uint96(0.01e18))
        );
        _delta(ALICE_SUB_1, MKT, 0.015e18, MARK, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, -int256(0.015e18), uint96(0.01e18))
        );
        _delta(ALICE_SUB_1, MKT, -0.015e18, MARK, MARK);

        // one step either way is fine
        assertEq(_delta(ALICE_SUB_1, MKT, 0.01e18, MARK, MARK).sizeAfter, 1.01e18);
        assertEq(_delta(ALICE_SUB_1, MKT, -0.02e18, MARK, MARK).sizeAfter, 0.99e18);
    }

    function test_applyDelta_whenReduceLeavesBelowMinSize_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);
        _open(ALICE_SUB_1, MKT, 0.1e18, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(0.04e18), uint96(0.05e18))
        );
        _delta(ALICE_SUB_1, MKT, -0.06e18, MARK, MARK);

        // down to exactly the min, then flat
        assertEq(_delta(ALICE_SUB_1, MKT, -0.05e18, MARK, MARK).sizeAfter, 0.05e18);
        assertEq(_delta(ALICE_SUB_1, MKT, -0.05e18, MARK, MARK).versionAfter, 2);
    }

    function test_applyDelta_whenReversalLandsBelowMinSizeOrOffStep_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);
        _open(ALICE_SUB_1, MKT, 0.1e18, MARK);

        // long 0.1 -> short 0.03
        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, -int256(0.03e18), uint96(0.05e18))
        );
        _delta(ALICE_SUB_1, MKT, -0.13e18, MARK, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, -int256(0.155e18), uint96(0.01e18))
        );
        _delta(ALICE_SUB_1, MKT, -0.155e18, MARK, MARK);

        // long 0.1 -> short 0.05
        assertEq(_delta(ALICE_SUB_1, MKT, -0.15e18, MARK, MARK).sizeAfter, -0.05e18);
    }

    function test_applyDelta_whenFullCloseOffStepAndBelowMinSize_shouldClose() public {
        // the rules tighten under a live position: it is off the step and below the min
        _open(ALICE_SUB_1, MKT, 0.0731849e18, MARK);
        _setSizeRules(MKT, 0.01e18, 0.1e18);

        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -0.0731849e18, MARK, MARK);
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
    }

    function test_applyDelta_whenPositionOffStepAfterSplit_shouldHoldDeltaToCurrentStep() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);
        _open(ALICE_SUB_1, MKT, 0.05e18, MARK);
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 1.5e18); // 0.05 units -> 0.075 units, off the 0.01 step

        // a delta that would land back on the step is itself off it
        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, int256(0.005e18), uint96(0.01e18))
        );
        _delta(ALICE_SUB_1, MKT, 0.005e18, MARK, MARK);

        // steps apply to the delta: the position stays off the step until it is closed
        assertEq(_delta(ALICE_SUB_1, MKT, 0.01e18, MARK, MARK).sizeAfter, 0.085e18);
        assertEq(_delta(ALICE_SUB_1, MKT, -0.085e18, MARK, MARK).versionAfter, 2);
    }

    function test_applyDelta_whenNoStepSize_shouldHoldOnlyTheMinSize() public {
        _setSizeRules(MKT, 0, 0.05e18);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(0.04e18), uint96(0.05e18))
        );
        _open(ALICE_SUB_1, MKT, 0.04e18, MARK);
        assertEq(_open(ALICE_SUB_1, MKT, 0.0731849e18, MARK).sizeAfter, 0.0731849e18);
    }

    function test_liquidate_whenReductionOffStepOrLeavesBelowMinSize_shouldRevert() public {
        _setSizeRules(MKT, 0.01e18, 0.05e18);
        _open(ALICE_SUB_1, MKT, 0.1e18, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, -int256(0.0331849e18), uint96(0.01e18))
        );
        _liquidate(ALICE_SUB_1, MKT, -0.0331849e18, MARK, MARK);

        vm.expectRevert(
            abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(0.04e18), uint96(0.05e18))
        );
        _liquidate(ALICE_SUB_1, MKT, -0.06e18, MARK, MARK);

        // down to exactly the min
        assertEq(_liquidate(ALICE_SUB_1, MKT, -0.05e18, MARK, MARK).sizeAfter, 0.05e18);
    }

    function test_liquidate_whenFullCloseOffStepAndBelowMinSize_shouldClose() public {
        // the rules tighten under a live position: it is off the step and below the min
        _open(ALICE_SUB_1, MKT, 0.0731849e18, MARK);
        _setSizeRules(MKT, 0.01e18, 0.1e18);

        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -0.0731849e18, MARK, MARK);
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
    }

    function _setSizeRules(uint16 mkt, uint96 stepSize, uint96 minSize) internal {
        vm.prank(riskAdmin);
        marketRegistry.setSizeRules(mkt, stepSize, minSize);
    }
}
