// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager.liquidate: strict reductions at exec, status gates and accruals.
contract PositionManagerLiquidateTest is PositionManagerTestBase {
    function test_liquidate_whenCallerNotExecutor_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(IPositionManager.NotLiquidationExecutor.selector);
        positionManager.liquidate(ALICE_SUB_1, MKT, -1e18, MARK, _mark(MARK));
    }

    function test_liquidate_whenMarketPaused_shouldStillLiquidate() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(MKT));

        // liquidations still go through
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -4e18, 2341e18, MARK);
        assertEq(r.sizeAfter, 6e18);
        r = _liquidate(ALICE_SUB_1, MKT, -6e18, 2341e18, MARK);
        assertEq(r.versionAfter, 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
    }

    function test_liquidate_whenMarketReduceOnly_shouldStillLiquidate() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        vm.prank(riskAdmin);
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        // liquidations still go through
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -4e18, 2341e18, MARK);
        assertEq(r.sizeAfter, 6e18);
        r = _liquidate(ALICE_SUB_1, MKT, -6e18, 2341e18, MARK);
        assertEq(r.versionAfter, 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
    }

    function test_liquidate_whenMarketDelisted_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _forceDelist(MKT);

        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, MKT));
        _liquidate(ALICE_SUB_1, MKT, -5e18, MARK, MARK);
    }

    function test_liquidate_whenDeltaNotStrictReduce_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);

        // same-sign delta would ADD risk
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NotStrictReduction.selector, ALICE_SUB_1, MKT));
        _liquidate(ALICE_SUB_1, MKT, 4e18, 2341e18, MARK);
        // crossing zero would reverse — a liquidation never does either
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NotStrictReduction.selector, ALICE_SUB_1, MKT));
        _liquidate(ALICE_SUB_1, MKT, -16e18, 2341e18, MARK);
    }

    function test_liquidate_whenShortAndDeltaSameSide_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, -10e18, 2341e18);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NotStrictReduction.selector, ALICE_SUB_1, MKT));
        _liquidate(ALICE_SUB_1, MKT, -4e18, 2341e18, MARK);
    }

    function test_liquidate_whenNoPositionOrZeroDelta_shouldRevert() public {
        vm.expectRevert(IPositionManager.ZeroDelta.selector);
        _liquidate(ALICE_SUB_1, MKT, 0, MARK, MARK);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NoPosition.selector, ALICE_SUB_1, MKT));
        _liquidate(ALICE_SUB_1, MKT, -1e18, MARK, MARK);
    }

    function test_liquidate_whenPartial_shouldRealizeAtExecAndKeepEpoch() public {
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -10e18, 2341e18);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -4e18, 6e18, 2300e18, 1e18, -164e18, 0
        );
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -4e18, 2300e18, MARK);
        assertEq(r.realizedPnl, -164e18); // 4 × (2300 − 2341)
        assertEq(r.sizeAfter, 6e18);
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1); // position survives

        // the short is liquidated at a profit: the door realizes at exec, whatever its sign
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 4e18, -6e18, 2300e18, 1e18, 164e18, 0);
        r = _liquidate(BOB_SUB_1, MKT, 4e18, 2300e18, MARK);
        assertEq(r.realizedPnl, 164e18); // -4 × (2300 − 2341)
        assertEq(r.sizeAfter, -6e18);
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1);

        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 6e18);
        assertEq(state.openInterestShort, 6e18);
    }

    function test_liquidate_whenFullClose_shouldBumpEpochAndLeaveNoGhost() public {
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -10e18, 2341e18);

        // fully liquidate the long
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -10e18, 0, 2300e18, 1e18, -410e18, 0
        );
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -10e18, 2300e18, MARK);
        assertEq(r.realizedPnl, -410e18); // 10 × (2300 − 2341)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));

        // fully liquidate the short
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 10e18, 0, 2380e18, 1e18, -390e18, 0);
        r = _liquidate(BOB_SUB_1, MKT, 10e18, 2380e18, MARK);
        assertEq(r.realizedPnl, -390e18); // short pays 10 × (2380 − 2341)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);
        assertFalse(positionManager.hasOpenPositions(BOB_SUB_1));

        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);

        // a reopen lands at the new epoch's id
        r = _open(ALICE_SUB_1, MKT, 3e18, 2400e18);
        assertEq(r.positionId, positionManager.positionIdOf(ALICE_SUB_1, MKT, 2));
    }

    function test_liquidate_whenAccrualsPending_shouldAccrualCashflowsFirst() public {
        // a dividend lands before anyone opens: 2e16 / −4e16 per base unit
        _pushDividend(MKT, 0.02e18, -0.04e18);

        // opens seed the snapshots at 2e16 / -4e16
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        // a roll, a funding entry and a borrow entry land on the open positions
        _pushRoll(MKT, 3e18); // $3 to longs, −$3 to shorts per unit
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay, shorts receive $0.20 per unit
        _pushBorrow(MKT, -0.0001e18, MARK); // shorts pay $0.20 per unit

        // alice, 10 long: 10 × ($3 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, aliceOpen.positionId, -5e18, 5e18, MARK, 1e18, 0, 28e18);
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -5e18, MARK, MARK);
        assertEq(r.accrualCashflow, 28e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 2e18, -2e18, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _liquidate(BOB_SUB_1, MKT, 2e18, MARK, MARK);
        assertEq(rBob.accrualCashflow, -12e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);

        // the market's indices hold every push
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 5e18);
        assertEq(state.openInterestShort, 2e18);
        assertEq(state.accLong, 2.82e18);
        assertEq(state.accShort, -3.04e18);

        // both records re-anchored at the stored indices
        IPositionManager.Position memory alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.accrualSnapshot, 2.82e18);
        IPositionManager.Position memory bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.accrualSnapshot, -3.04e18);

        // the next dividend lands on the liquidated-down sizes (5 long, 2 short)
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.1e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.08e18);
    }

    function test_liquidate_whenOiCapExceeded_shouldNotBlock() public {
        _open(ALICE_SUB_1, MKT, 8e18, MARK); // long $16,000
        _open(BOB_SUB_1, MKT, -4e18, MARK); // short $8,000

        // caps drop below the exposure already on the books
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, 1000e18, 1000e18);

        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -1e18, MARK, MARK);
        r = _liquidate(BOB_SUB_1, MKT, 1e18, MARK, MARK);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 7e18); // $14,000 still above cap
        assertEq(shortOi, 3e18); // $6,000 still above cap
    }

    function test_liquidate_whenSpansSplits_shouldRescaleAndSettleAccruals() public {
        // a dividend lands before anyone opens: 2e16 / −4e16 per base unit
        _pushDividend(MKT, 0.02e18, -0.04e18);

        // open positions
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 16e18, MARK); // alice long
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -8e18, MARK); // bob short

        // a dividend at the old scale, then a 4× split: S = 4
        // accLong: 2e16 + 2.4e16 = 4.4e16
        // accShort: -4e16 - 4.8e16 = -8.8e16
        _pushDividend(MKT, 0.024e18, -0.048e18);
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 4e18);
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 16e18); // base units: a split moves nothing
        assertEq(state.openInterestShort, 8e18);

        // funding and a borrow at the new scale with the price at 650: the positive rate
        // credits longs and debits shorts 0.00001 × 650 × 4 = 2.6e16 per base unit, and the
        // borrow debits shorts the same again
        // accLong: 4.4e16 + 2.6e16 = 7e16
        // accShort: -8.8e16 - 2.6e16 - 2.6e16 = -14e16
        uint256 aliceLiqMark = 650e18;
        _pushFunding(MKT, 0.00001e18, aliceLiqMark);
        _pushBorrow(MKT, -0.00001e18, aliceLiqMark);

        // the liquidation delta is sized against the RESCALED 64, not the stored 16
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -24e18, 40e18, 460e18, 1e18, -960e18, 0.8e18
        );
        IPositionManager.DeltaResult memory r = _liquidate(ALICE_SUB_1, MKT, -24e18, 460e18, aliceLiqMark);
        assertEq(r.sizeAfter, 40e18); // 16x4 -24
        assertEq(r.entryAfter, 500e18); // 2000 × 1/4
        assertEq(r.realizedPnl, -960e18); // 24 × (460 − 500)
        assertEq(r.accrualCashflow, 0.8e18); // 16 base × (7e16 − 2e16)
        assertEq(r.versionAfter, 1);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18); // 40 current / 4
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125

        // a dividend per current unit at the merged scale reaches base units at half
        // accLong: 7e16 + 0.092e18 × 0.5 = 11.6e16
        // accShort: -14e16 - 0.184e18 × 0.5 = -23.2e16
        _pushDividend(MKT, 0.092e18, -0.184e18);
        uint256 bobLiqMark = 4400e18;

        // the strict-reduce gate runs on the SETTLED size: +6 fits bob's stale -8 but
        // crosses zero against the rescaled -4
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NotStrictReduction.selector, BOB_SUB_1, MKT));
        _liquidate(BOB_SUB_1, MKT, 6e18, bobLiqMark, bobLiqMark);

        // the sleeper's full liquidation catches up over the composed factor (1 → 4 → 0.5)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, 4300e18, 1e18, -1200e18, -1.536e18
        );
        r = _liquidate(BOB_SUB_1, MKT, 4e18, 4300e18, bobLiqMark);
        assertEq(r.sizeAfter, 0);
        assertEq(r.realizedPnl, -1200e18); // 4 × (4000 − 4300)
        assertEq(r.accrualCashflow, -1.536e18); // 8 base × (-23.2e16 + 4e16)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18); // alice's remainder 40 current / 4
        assertEq(state.openInterestShort, 0);
        assertEq(state.accLong, 11.6e16);
        assertEq(state.accShort, -23.2e16);
    }
}
