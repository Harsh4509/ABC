// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager.applyDelta closing a position: OI drained, record deleted, PnL realized.
contract PositionManagerCloseTest is PositionManagerTestBase {
    // applyDelta · close

    function test_applyDelta_whenClosed_shouldDrainOiAndDeleteRecord() public {
        // a long on MKT and a short on MKT2
        IPositionManager.DeltaResult memory aliceLong = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IPositionManager.DeltaResult memory aliceShort = _open(ALICE_SUB_1, MKT2, -10e18, 361e18);
        assertEq(positionManager.countOf(ALICE_SUB_1), 2);

        // close the long: epoch bumps, record dies, OI drains
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceLong.positionId, -10e18, 0, 2390e18, 1e18, 490e18, 0
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -10e18, 2390e18, MARK);
        assertEq(r.positionId, aliceLong.positionId);
        assertEq(r.sizeAfter, 0);
        assertEq(r.realizedPnl, 490e18); // 10 × (2390 − 2341)
        assertEq(r.versionBefore, 1);
        assertEq(r.versionAfter, 2);
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
        assertEq(positionManager.getPosition(aliceLong.positionId).size, 0);
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), 2);
        // the other market stays live
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);
        assertTrue(positionManager.hasOpenPositions(ALICE_SUB_1));

        // close the short
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT2, aliceShort.positionId, 10e18, 0, 355e18, 1e18, 60e18, 0
        );
        r = _delta(ALICE_SUB_1, MKT2, 10e18, 355e18, MARK2);
        assertEq(r.positionId, aliceShort.positionId);
        assertEq(r.sizeAfter, 0);
        assertEq(r.realizedPnl, 60e18); // 10 × (361 − 355)
        assertEq(r.versionBefore, 1);
        assertEq(r.versionAfter, 2);
        state = marketRegistry.stateOf(MKT2);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
        assertEq(positionManager.getPosition(aliceShort.positionId).size, 0);
        assertEq(positionManager.countOf(ALICE_SUB_1), 0);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
    }

    function test_applyDelta_whenClosed_shouldAccrualCashflowsFirst() public {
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
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -10e18, MARK, MARK);
        assertEq(r.realizedPnl, 0); // exec at entry
        assertEq(r.accrualCashflow, 28e18);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, 4e18, MARK, MARK);
        assertEq(rBob.realizedPnl, 0); // exec at entry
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

        // the next dividend reaches neither account
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);
    }

    function test_applyDelta_whenClosedWhileOiCapExceeded_shouldNotBlock() public {
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 8e18, MARK); // long $16,000
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -4e18, MARK); // short $8,000

        // caps drop below the exposure already on the books
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, 1000e18, 1000e18);

        // closes still flow on both sides
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -8e18, MARK, MARK);
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);
        assertEq(positionManager.hasOpenPositions(ALICE_SUB_1), false);
        r = _delta(BOB_SUB_1, MKT, 4e18, MARK, MARK);
        assertEq(r.sizeAfter, 0);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);
        assertEq(positionManager.hasOpenPositions(BOB_SUB_1), false);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 0);
    }

    function test_applyDelta_whenClosedAtProfitAndLoss_shouldRealizeSignedPnl() public {
        // long closed at a profit: 2.5 × (49e18 + 1) = 122.5e18 + 2.5 → credit floors down
        _open(ALICE_SUB_1, MKT, 2.5e18, 2341e18);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -2.5e18, 2390e18 + 1, MARK);
        assertEq(r.realizedPnl, 122_500_000_000_000_000_002);
        assertEq(r.versionAfter, 2);

        // long closed at a loss: 2.5 × -(44e18 + 1) = -(110e18 + 2.5) → charge rounds up
        _open(ALICE_SUB_1, MKT, 2.5e18, 2341e18);
        r = _delta(ALICE_SUB_1, MKT, -2.5e18, 2297e18 - 1, MARK);
        assertEq(r.realizedPnl, -110_000_000_000_000_000_003);
        assertEq(r.versionAfter, 3);

        // short closed at a profit: 2.5 × (41e18 + 1) = 102.5e18 + 2.5 → credit floors down
        _open(BOB_SUB_1, MKT, -2.5e18, 2341e18);
        r = _delta(BOB_SUB_1, MKT, 2.5e18, 2300e18 - 1, MARK);
        assertEq(r.realizedPnl, 102_500_000_000_000_000_002);
        assertEq(r.versionAfter, 2);

        // short closed at a loss: 2.5 × -(39e18 + 1) = -(97.5e18 + 2.5) → charge rounds up
        _open(BOB_SUB_1, MKT, -2.5e18, 2341e18);
        r = _delta(BOB_SUB_1, MKT, 2.5e18, 2380e18 + 1, MARK);
        assertEq(r.realizedPnl, -97_500_000_000_000_000_003);
        assertEq(r.versionAfter, 3);
    }

    function test_applyDelta_whenCloseSpansSplits_shouldRescaleAndSettleAccruals() public {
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

        // alice closes right after the forward split: rescale 16 → 64, then realize the whole side
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -64e18, 0, aliceCloseMark, 1e18, 9600e18, 0.8e18
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -64e18, aliceCloseMark, aliceCloseMark);
        assertEq(r.sizeAfter, 0);
        assertEq(r.realizedPnl, 9600e18); // 64 × (650 − 500)
        assertEq(r.accrualCashflow, 0.8e18); // 16 base × (7e16 − 2e16)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(aliceOpen.positionId).size, 0);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.accLong, 7e16);
        assertEq(state.accShort, -14e16);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125

        // bob slept through both splits: his record still holds the open-time values
        IPositionManager.Position memory bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.size, -8e18);
        assertEq(bobPos.entryPrice, 2000e18);
        assertEq(bobPos.accrualSnapshot, -4e16);
        assertEq(bobPos.splitFactorSnapshot, 1e18);

        // a dividend per current unit at the merged scale reaches base units at half
        // accLong: 7e16 + 0.092e18 × 0.5 = 11.6e16
        // accShort: -14e16 - 0.184e18 × 0.5 = -23.2e16
        _pushDividend(MKT, 0.092e18, -0.184e18);
        uint256 bobCloseMark = 4400e18;

        // the close catches bob up over the composed factor (1 → 4 → 0.5): -8 → -4, entry 2000 → 4000
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, bobCloseMark, 1e18, -1600e18, -1.536e18
        );
        r = _delta(BOB_SUB_1, MKT, 4e18, bobCloseMark, bobCloseMark);
        assertEq(r.sizeAfter, 0);
        assertEq(r.realizedPnl, -1600e18); // 4 × (4000 − 4400)
        assertEq(r.accrualCashflow, -1.536e18); // 8 base × (-23.2e16 + 4e16)
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.getPosition(bobOpen.positionId).size, 0);
        assertFalse(positionManager.hasOpenPositions(BOB_SUB_1));

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);
        assertEq(state.accLong, 11.6e16);
        assertEq(state.accShort, -23.2e16);
    }

    /// @dev Closing the first of three markets keeps exactly the other two listed.
    function test_close_whenFirstOfThreeMarkets_shouldKeepExactlyTheOtherTwo() public {
        uint16 mkt3 = _list();
        _open(ALICE_SUB_1, MKT, 1e18, MARK);
        _open(ALICE_SUB_1, MKT2, 2e18, MARK);
        _open(ALICE_SUB_1, mkt3, 3e18, MARK);

        _delta(ALICE_SUB_1, MKT, -1e18, MARK, MARK);

        IPositionManager.OpenPosition[] memory open = positionManager.openPositionsOf(ALICE_SUB_1);
        assertEq(open.length, 2);
        bool sawMkt2;
        bool sawMkt3;
        for (uint256 i; i < open.length; ++i) {
            if (open[i].marketId == MKT2) sawMkt2 = true;
            if (open[i].marketId == mkt3) sawMkt3 = true;
        }
        assertTrue(sawMkt2 && sawMkt3, "a live market dropped out of the list");
    }
}
