// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";

/// @notice PositionManager.closeAtMark: force closes at the mark.
contract PositionManagerCloseAtMarkTest is PositionManagerTestBase {
    // closeAtMark

    function test_closeAtMark_whenNoPosition_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NoPosition.selector, ALICE_SUB_1, MKT));
        _closeAtMark(ALICE_SUB_1, MKT, MARK);
    }

    function test_closeAtMark_whenMarketDelisted_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _forceDelist(MKT);

        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, MKT));
        _closeAtMark(ALICE_SUB_1, MKT, MARK);
    }

    function test_closeAtMark_whenCallerNotExecutor_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(IPositionManager.NotLiquidationExecutor.selector);
        positionManager.closeAtMark(ALICE_SUB_1, MKT, _mark(MARK));
    }

    function test_closeAtMark_whenClosed_shouldRealizeAtMarkAndBumpEpoch() public {
        // the long closes at a loss
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -10e18, 2341e18);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -10e18, 0, 2300e18, 1e18, -410e18, 0
        );
        IPositionManager.DeltaResult memory r = _closeAtMark(ALICE_SUB_1, MKT, 2300e18);
        assertEq(r.realizedPnl, -410e18); // 10 × (2300 − 2341)
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));

        // the short closes at a profit at the same mark
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 10e18, 0, 2300e18, 1e18, 410e18, 0);
        r = _closeAtMark(BOB_SUB_1, MKT, 2300e18);
        assertEq(r.realizedPnl, 410e18); // 10 × (2341 − 2300)
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);
        assertFalse(positionManager.hasOpenPositions(BOB_SUB_1));

        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
    }

    function test_closeAtMark_whenAccrualsPending_shouldAccrualCashflowsFirst() public {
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
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, aliceOpen.positionId, -10e18, 0, MARK, 1e18, 0, 28e18);
        IPositionManager.DeltaResult memory r = _closeAtMark(ALICE_SUB_1, MKT, MARK);
        assertEq(r.realizedPnl, 0); // mark = entry
        assertEq(r.accrualCashflow, 28e18);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _closeAtMark(BOB_SUB_1, MKT, MARK);
        assertEq(rBob.realizedPnl, 0);
        assertEq(rBob.accrualCashflow, -12e18);

        // the market's indices hold every push
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
        assertEq(state.accLong, 2.82e18);
        assertEq(state.accShort, -3.04e18);

        // the records are gone: the cashflow materialized exactly once
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);
    }

    function test_closeAtMark_whenMarketPausedOrReduceOnly_shouldStillClose() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _open(BOB_SUB_1, MKT2, -10e18, 2341e18);

        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(MKT));
        IPositionManager.DeltaResult memory r = _closeAtMark(ALICE_SUB_1, MKT, 2300e18);
        assertEq(r.versionAfter, 2);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));

        vm.prank(riskAdmin);
        marketRegistry.setStatus(MKT2, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        r = _closeAtMark(BOB_SUB_1, MKT2, 2300e18);
        assertEq(r.versionAfter, 2);
        assertFalse(positionManager.hasOpenPositions(BOB_SUB_1));
    }

    function test_closeAtMark_whenSpansSplits_shouldRescaleAndSettleAccruals() public {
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
        uint256 aliceCloseMark = 650e18;
        _pushFunding(MKT, 0.00001e18, aliceCloseMark);
        _pushBorrow(MKT, -0.00001e18, aliceCloseMark);

        // alice's close rescales 16 → 64 first, then realizes the whole side at the mark
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -64e18, 0, aliceCloseMark, 1e18, 9600e18, 0.8e18
        );
        IPositionManager.DeltaResult memory r = _closeAtMark(ALICE_SUB_1, MKT, aliceCloseMark);
        assertEq(r.realizedPnl, 9600e18); // 64 × (650 − 500)
        assertEq(r.accrualCashflow, 0.8e18); // 16 base × (7e16 − 2e16)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 8e18);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125

        // a dividend per current unit at the merged scale reaches base units at half
        // accLong: 7e16 + 0.092e18 × 0.5 = 11.6e16
        // accShort: -14e16 - 0.184e18 × 0.5 = -23.2e16
        _pushDividend(MKT, 0.092e18, -0.184e18);
        uint256 bobCloseMark = 4400e18;

        // bob slept through both splits: the close catches up over the composed factor
        // (1 → 4 → 0.5): -8 → -4, entry 2000 → 4000, realized at the merged-scale mark
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, bobCloseMark, 1e18, -1600e18, -1.536e18
        );
        r = _closeAtMark(BOB_SUB_1, MKT, bobCloseMark);
        assertEq(r.realizedPnl, -1600e18); // 4 × (4000 − 4400)
        assertEq(r.accrualCashflow, -1.536e18); // 8 base × (-23.2e16 + 4e16)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
        assertEq(state.accLong, 11.6e16);
        assertEq(state.accShort, -23.2e16);
    }
}
