// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {accrualAdjustment, marketIds} from "../../helpers/AdminCalls.sol";

/// @notice MarketRegistry.adjustAccruals: security-admin corrections to the accrual indices.
contract MarketRegistryAdjustmentsTest is MarketRegistryTestBase {
    // adjustAccruals

    function test_adjustAccruals_whenApplied_shouldAddDeltasAsIsAndEmit() public {
        uint16 id = _list();

        vm.prank(securityAdmin);
        vm.expectEmit(true, true, false, true);
        emit IMarketRegistry.AccrualAdjusted(
            id, IMarketRegistry.AdjustmentTarget.DIVIDEND, -0.02e18, 0.04e18, "Revert dividends charge on 2026-11-27"
        );
        marketRegistry.adjustAccruals(
            accrualAdjustment(
                id,
                -0.02e18,
                0.04e18,
                IMarketRegistry.AdjustmentTarget.DIVIDEND,
                "Revert dividends charge on 2026-11-27"
            )
        );

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.02e18);
        assertEq(s.accShort, 0.04e18);
        _assertAccrualMatchesState(id);
    }

    function test_adjustAccruals_whenOneSideZero_shouldMoveTheOtherSideOnly() public {
        uint16 id = _list();

        _adjust(id, 0, -1, IMarketRegistry.AdjustmentTarget.BORROW);
        _adjust(id, 1, 0, IMarketRegistry.AdjustmentTarget.NONE);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 1);
        assertEq(s.accShort, -1);
    }

    function test_adjustAccruals_whenTargetNone_shouldApplyAndEmitNone() public {
        uint16 id = _list();

        vm.prank(securityAdmin);
        vm.expectEmit(true, true, false, true);
        emit IMarketRegistry.AccrualAdjusted(id, IMarketRegistry.AdjustmentTarget.NONE, 1e18, 1e18, "");
        marketRegistry.adjustAccruals(accrualAdjustment(id, 1e18, 1e18, IMarketRegistry.AdjustmentTarget.NONE, ""));

        assertEq(marketRegistry.stateOf(id).accLong, 1e18);
        assertEq(marketRegistry.stateOf(id).accShort, 1e18);
    }

    function test_adjustAccruals_whenSplitApplied_shouldNotScaleTheDeltas() public {
        uint16 id = _list();
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);

        _adjust(id, 1e18, -3, IMarketRegistry.AdjustmentTarget.ROLL);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 1e18);
        assertEq(s.accShort, -3);
    }

    function test_adjustAccruals_whenAmountFarAboveEveryCap_shouldApply() public {
        uint16 id = _list();
        // the roll and dividend caps are 1% and 5% of the 2,000 mark: 20 and 100 per unit
        _adjust(id, 1000e18, -1000e18, IMarketRegistry.AdjustmentTarget.NONE);

        assertEq(marketRegistry.stateOf(id).accLong, 1000e18);
        assertEq(marketRegistry.stateOf(id).accShort, -1000e18);
    }

    function test_adjustAccruals_whenNoMarkStored_shouldApply() public {
        uint16 id = _listFresh();

        _adjust(id, 1e18, -1e18, IMarketRegistry.AdjustmentTarget.ROLL);

        assertEq(marketRegistry.stateOf(id).accLong, 1e18);
        assertEq(marketRegistry.stateOf(id).accShort, -1e18);
    }

    function test_adjustAccruals_whenEachEntryKindNegated_shouldRestoreIndicesAndBookValue() public {
        uint16 id = _list();
        _openTenLongFourShort(id);
        _funding(id, 0.0003e18, 0.00007e18, 1999.99e18);
        _roll(id, 0.7e18);
        IMarketRegistry.MarketState memory before = marketRegistry.stateOf(id);
        int256 bookBefore = marketRegistry.bookValue();

        for (uint256 kind; kind < 4; ++kind) {
            IMarketRegistry.AdjustmentTarget target;
            if (kind == 0) {
                _funding(id, -0.00013e18, 0.00003e18, 2001.37e18);
                target = IMarketRegistry.AdjustmentTarget.FUNDING;
            } else if (kind == 1) {
                _roll(id, -1.33e18);
                target = IMarketRegistry.AdjustmentTarget.ROLL;
            } else if (kind == 2) {
                _borrow(id, -0.00017e18, 1999.99e18);
                target = IMarketRegistry.AdjustmentTarget.BORROW;
            } else {
                _dividend(id, 0.03e18, -0.07e18);
                target = IMarketRegistry.AdjustmentTarget.DIVIDEND;
            }
            IMarketRegistry.MarketState memory pushed = marketRegistry.stateOf(id);
            assertTrue(marketRegistry.bookValue() != bookBefore);

            _adjust(id, -(pushed.accLong - before.accLong), -(pushed.accShort - before.accShort), target);

            IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
            assertEq(s.accLong, before.accLong);
            assertEq(s.accShort, before.accShort);
            assertEq(marketRegistry.bookValue(), bookBefore);
            _assertBookValueMatchesState();
        }
    }

    function test_adjustAccruals_whenSplitBetweenEntryAndReversal_shouldStillRestoreExactly() public {
        uint16 id = _list();
        _openTenLongFourShort(id);
        int256 bookBefore = marketRegistry.bookValue();

        // the dividend's index deltas as its event reports them, at a split factor of 3
        vm.prank(operator);
        marketRegistry.pushSplit(id, 3e18);
        _dividend(id, 0.01e18, -0.03e18);
        IMarketRegistry.MarketState memory pushed = marketRegistry.stateOf(id);

        // a reverse split lands before the fix; the deltas are reversed as reported
        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.5e18);
        _adjust(id, -pushed.accLong, -pushed.accShort, IMarketRegistry.AdjustmentTarget.DIVIDEND);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
        assertEq(marketRegistry.bookValue(), bookBefore);
        _assertBookValueMatchesState();
    }

    function test_adjustAccruals_whenMarketsBatched_shouldApplyEachEntryAndEmit() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.AccrualAdjustment[] memory adjustments = new IMarketRegistry.AccrualAdjustment[](2);
        adjustments[0] =
            IMarketRegistry.AccrualAdjustment(idA, 1e18, -1e18, IMarketRegistry.AdjustmentTarget.ROLL, "fix roll");
        adjustments[1] =
            IMarketRegistry.AccrualAdjustment(idB, 0, 2e18, IMarketRegistry.AdjustmentTarget.BORROW, "fix borrow");
        vm.prank(securityAdmin);
        vm.expectEmit(true, true, false, true);
        emit IMarketRegistry.AccrualAdjusted(idA, IMarketRegistry.AdjustmentTarget.ROLL, 1e18, -1e18, "fix roll");
        vm.expectEmit(true, true, false, true);
        emit IMarketRegistry.AccrualAdjusted(idB, IMarketRegistry.AdjustmentTarget.BORROW, 0, 2e18, "fix borrow");
        marketRegistry.adjustAccruals(adjustments);

        assertEq(marketRegistry.stateOf(idA).accLong, 1e18);
        assertEq(marketRegistry.stateOf(idA).accShort, -1e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 0);
        assertEq(marketRegistry.stateOf(idB).accShort, 2e18);
    }

    function test_adjustAccruals_whenOpenInterestHeld_shouldMoveTheBookValue() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // 10 × 0.5 owed to the longs against 4 × 0.25 owed by the shorts
        _adjust(id, 0.5e18, -0.25e18, IMarketRegistry.AdjustmentTarget.NONE);
        assertEq(_bookValueWad(), -4e18);
        _assertBookValueMatchesState();
    }

    function test_adjustAccruals_whenMarketsBatched_shouldSumEveryEntryIntoTheBook() public {
        uint16 a = _list();
        uint16 b = _list();
        _openTenLongFourShort(a);
        vm.prank(positionManager);
        _updateBook(b, _delta(0, 2e18, -(2e18 * 2000e18), 0, 0), MARK);

        // a: 10 × 0.1 owed to the longs; b: 2 × 0.3 owed by the shorts
        IMarketRegistry.AccrualAdjustment[] memory adjustments = new IMarketRegistry.AccrualAdjustment[](2);
        adjustments[0] = IMarketRegistry.AccrualAdjustment(a, 0.1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, "");
        adjustments[1] = IMarketRegistry.AccrualAdjustment(b, 0, -0.3e18, IMarketRegistry.AdjustmentTarget.NONE, "");
        vm.prank(securityAdmin);
        marketRegistry.adjustAccruals(adjustments);
        assertEq(_bookValueWad(), -1e18 + 0.6e18);
        _assertBookValueMatchesState();
    }

    function test_adjustAccruals_whenBothDeltasZero_shouldRevert() public {
        uint16 id = _list();

        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.EmptyAdjustment.selector, id));
        marketRegistry.adjustAccruals(accrualAdjustment(id, 0, 0, IMarketRegistry.AdjustmentTarget.NONE, ""));
    }

    function test_adjustAccruals_whenAnyEntryInvalid_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.AccrualAdjustment[] memory adjustments = new IMarketRegistry.AccrualAdjustment[](2);
        adjustments[0] = IMarketRegistry.AccrualAdjustment(idA, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, "");
        adjustments[1] = IMarketRegistry.AccrualAdjustment(idB, 0, 0, IMarketRegistry.AdjustmentTarget.NONE, "");
        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.EmptyAdjustment.selector, idB));
        marketRegistry.adjustAccruals(adjustments);

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
    }

    function test_adjustAccruals_whenUnlistedMarketInBatch_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 delisted = _delist();

        IMarketRegistry.AccrualAdjustment[] memory adjustments = new IMarketRegistry.AccrualAdjustment[](2);
        adjustments[0] = IMarketRegistry.AccrualAdjustment(idA, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, "");
        adjustments[1] = IMarketRegistry.AccrualAdjustment(9, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, "");
        vm.startPrank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.adjustAccruals(adjustments);

        adjustments[1].marketId = delisted;
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, delisted));
        marketRegistry.adjustAccruals(adjustments);
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
    }

    function test_adjustAccruals_whenMarketUnknown_shouldRevert() public {
        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.adjustAccruals(accrualAdjustment(9, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, ""));
    }

    function test_adjustAccruals_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.adjustAccruals(accrualAdjustment(id, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, ""));
    }

    function test_adjustAccruals_whenMarketPausedOrReduceOnly_shouldStillApply() public {
        uint16 idA = _list();
        uint16 idB = _list();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(idA));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(idB, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        _adjust(idA, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE);
        _adjust(idB, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE);

        assertEq(marketRegistry.stateOf(idA).accLong, 1e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 1e18);
    }

    function test_adjustAccruals_whenCallerNotSecurityAdmin_shouldRevert() public {
        uint16 id = _list();
        IMarketRegistry.AccrualAdjustment[] memory adjustments =
            accrualAdjustment(id, 1e18, 0, IMarketRegistry.AdjustmentTarget.NONE, "");

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        marketRegistry.adjustAccruals(adjustments);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        marketRegistry.adjustAccruals(adjustments);

        vm.prank(operator);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        marketRegistry.adjustAccruals(adjustments);
    }

    function test_adjustAccruals_whenIndexWouldLeaveInt128_shouldRevert() public {
        uint16 id = _list();
        int256 max = int256(type(int128).max);
        _adjust(id, max, 0, IMarketRegistry.AdjustmentTarget.NONE);

        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedIntDowncast.selector, uint8(128), max + 1));
        marketRegistry.adjustAccruals(accrualAdjustment(id, 1, 0, IMarketRegistry.AdjustmentTarget.NONE, ""));
    }
}
