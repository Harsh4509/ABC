// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager.applyDelta reducing a position: pro-rata realized PnL at the kept
///         entry, accruals settled first, splits.
contract PositionManagerReduceTest is PositionManagerTestBase {
    // applyDelta · reduce

    function test_applyDelta_whenReduce_shouldRealizeProRataAndKeepEntry() public {
        // reduce a long position
        IPositionManager.DeltaResult memory r = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 0);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, r.positionId, -4e18, 6e18, 2390e18, 1e18, 196e18, 0);
        IPositionManager.DeltaResult memory r2 = _delta(ALICE_SUB_1, MKT, -4e18, 2390e18, MARK);
        assertEq(r2.positionId, r.positionId);
        assertEq(r2.sizeAfter, 6e18);
        assertEq(r2.entryAfter, 2341e18); // entry never moves on a reduce
        assertEq(r2.realizedPnl, 196e18); // 4 × (2390 − 2341)
        assertEq(r2.versionAfter, 1); // same epoch
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 6e18);
        assertEq(state.openInterestShort, 0);

        // reduce a short position
        IPositionManager.DeltaResult memory r3 = _open(ALICE_SUB_1, MKT2, -10e18, 361e18);
        state = marketRegistry.stateOf(MKT2);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 10e18);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT2, r3.positionId, 4e18, -6e18, 355e18, 1e18, 24e18, 0);
        IPositionManager.DeltaResult memory r4 = _delta(ALICE_SUB_1, MKT2, 4e18, 355e18, MARK2);
        assertEq(r4.positionId, r3.positionId);
        assertEq(r4.sizeAfter, -6e18);
        assertEq(r4.entryAfter, 361e18);
        assertEq(r4.realizedPnl, 24e18); // 4 × (361 − 355)
        assertEq(r4.versionAfter, 1);
        state = marketRegistry.stateOf(MKT2);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 6e18);
    }

    function test_applyDelta_whenReduce_shouldAccrualCashflowsFirst() public {
        // a dividend lands before anyone opens: 2e16 / −4e16 per base unit
        _pushDividend(MKT, 0.02e18, -0.04e18);

        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short, same market

        // opens seed the snapshots at the indices already pushed
        IPositionManager.Position memory alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.accrualSnapshot, 2e16);
        assertEq(alicePos.splitFactorSnapshot, 1e18);
        IPositionManager.Position memory bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.accrualSnapshot, -4e16);
        assertEq(bobPos.splitFactorSnapshot, 1e18);

        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 4e18);
        assertEq(state.accLong, 2e16);
        assertEq(state.accShort, -4e16);

        // a roll, a funding entry and a borrow entry land on the open positions
        _pushRoll(MKT, 3e18); // $3 to longs, −$3 to shorts per unit
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay, shorts receive $0.20 per unit
        _pushBorrow(MKT, -0.0001e18, MARK); // shorts pay $0.20 per unit

        // alice, 10 long: 10 × ($3 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, aliceOpen.positionId, -4e18, 6e18, MARK, 1e18, 0, 28e18);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -4e18, MARK, MARK);
        assertEq(r.accrualCashflow, 28e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 2e18, -2e18, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, 2e18, MARK, MARK);
        assertEq(rBob.accrualCashflow, -12e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);

        // the market's indices hold every push
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 6e18);
        assertEq(state.openInterestShort, 2e18);
        assertEq(state.accLong, 2.82e18);
        assertEq(state.accShort, -3.04e18);

        // both records re-anchored at the stored indices
        alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.accrualSnapshot, 2.82e18);
        assertEq(alicePos.splitFactorSnapshot, 1e18);
        bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.accrualSnapshot, -3.04e18);
        assertEq(bobPos.splitFactorSnapshot, 1e18);

        // the next dividend lands on the reduced sizes (6 long, 2 short)
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.12e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.08e18);
    }

    function test_applyDelta_whenReduceSpansSplits_shouldRescaleAndSettleAccruals() public {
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
        assertEq(state.accLong, 4.4e16);
        assertEq(state.accShort, -8.8e16);
        assertEq(state.splitFactor, 4e18);

        // funding and a borrow at the new scale with the price at 650: the positive rate
        // credits longs and debits shorts 0.00001 × 650 × 4 = 2.6e16 per base unit, and the
        // borrow debits shorts the same again
        // accLong: 4.4e16 + 2.6e16 = 7e16
        // accShort: -8.8e16 - 2.6e16 - 2.6e16 = -14e16
        uint256 firstReduceMark = 650e18;
        _pushFunding(MKT, 0.00001e18, firstReduceMark);
        _pushBorrow(MKT, -0.00001e18, firstReduceMark);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -24e18, 40e18, firstReduceMark, 1e18, 3600e18, 0.8e18
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -24e18, firstReduceMark, firstReduceMark);
        assertEq(r.sizeAfter, 40e18); // 16x4 -24
        assertEq(r.entryAfter, 500e18); // 2000 × 1/4
        assertEq(r.realizedPnl, 3600e18); // 24 × (650 − 500)
        assertEq(r.accrualCashflow, 0.8e18); // 16 base × (7e16 − 2e16)

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 12e18, -20e18, firstReduceMark, 1e18, -1800e18, -0.8e18
        );
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, 12e18, firstReduceMark, firstReduceMark);
        assertEq(rBob.sizeAfter, -20e18); // -8x4 + 12
        assertEq(rBob.entryAfter, 500e18); // 2000 × 1/4
        assertEq(rBob.realizedPnl, -1800e18); // 12 × (500 − 650)
        assertEq(rBob.accrualCashflow, -0.8e18); // 8 base × (-14e16 + 4e16)

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18); // 40 current / 4
        assertEq(state.openInterestShort, 5e18); // 20 current / 4
        assertEq(state.accLong, 7e16);
        assertEq(state.accShort, -14e16);

        IPositionManager.Position memory alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.size, 40e18);
        assertEq(alicePos.entryPrice, 500e18);
        assertEq(alicePos.accrualSnapshot, 7e16);
        assertEq(alicePos.splitFactorSnapshot, 4e18);
        IPositionManager.Position memory bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.size, -20e18);
        assertEq(bobPos.entryPrice, 500e18);
        assertEq(bobPos.accrualSnapshot, -14e16);
        assertEq(bobPos.splitFactorSnapshot, 4e18);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 5e18);
        assertEq(state.accLong, 7e16);
        assertEq(state.accShort, -14e16);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125

        // a dividend per current unit at the merged scale reaches base units at half
        // accLong: 7e16 + 0.092e18 × 0.5 = 11.6e16
        // accShort: -14e16 - 0.184e18 × 0.5 = -23.2e16
        _pushDividend(MKT, 0.092e18, -0.184e18);
        uint256 secondReduceMark = 4400e18;

        // the reduce settles the dividend and rescales 8->1 before shrinking
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -1e18, 4e18, secondReduceMark, 1e18, 400e18, 0.46e18
        );
        r = _delta(ALICE_SUB_1, MKT, -1e18, secondReduceMark, secondReduceMark);
        assertEq(r.sizeAfter, 4e18); // 40/8 - 1
        assertEq(r.entryAfter, 4000e18); // 500 × 8
        assertEq(r.realizedPnl, 400e18); // 1 × (4400 − 4000)
        assertEq(r.accrualCashflow, 4.6e17); // 10 base × (11.6e16 − 7e16)

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 0.5e18, -2e18, secondReduceMark, 1e18, -200e18, -0.46e18
        );
        rBob = _delta(BOB_SUB_1, MKT, 0.5e18, secondReduceMark, secondReduceMark);
        assertEq(rBob.sizeAfter, -2e18); // -20/8 + 0.5
        assertEq(rBob.entryAfter, 4000e18); // 500 × 8
        assertEq(rBob.realizedPnl, -200e18); // 0.5 × (4000 − 4400)
        assertEq(rBob.accrualCashflow, -4.6e17); // 5 base × (-23.2e16 - -14e16)

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 8e18); // 4 current / 0.5
        assertEq(state.openInterestShort, 4e18); // 2 current / 0.5
        assertEq(state.accLong, 11.6e16);
        assertEq(state.accShort, -23.2e16);

        alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.size, 4e18);
        assertEq(alicePos.entryPrice, 4000e18);
        assertEq(alicePos.accrualSnapshot, 11.6e16);
        assertEq(alicePos.splitFactorSnapshot, 0.5e18);
        bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.size, -2e18);
        assertEq(bobPos.entryPrice, 4000e18);
        assertEq(bobPos.accrualSnapshot, -23.2e16);
        assertEq(bobPos.splitFactorSnapshot, 0.5e18);
    }

    function test_applyDelta_whenReduceWhileOiCapExceeded_shouldNotBlock() public {
        _open(ALICE_SUB_1, MKT, 8e18, MARK); // long $16,000
        _open(BOB_SUB_1, MKT, -4e18, MARK); // short $8,000

        // caps drop below the exposure already on the books
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, 1000e18, 1000e18);

        // reduces still flow on both sides
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -3e18, MARK, MARK);
        assertEq(r.sizeAfter, 5e18);
        r = _delta(BOB_SUB_1, MKT, 2e18, MARK, MARK);
        assertEq(r.sizeAfter, -2e18);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 5e18);
        assertEq(shortOi, 2e18);
    }

    function test_applyDelta_whenReducedAtProfitAndLoss_shouldRealizeSignedPnl() public {
        // open +10 MKT at 2,341
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);

        // TP fires: reduce 4 at 2,390 → realized +196; entry unchanged
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -4e18, 2390e18, MARK);
        assertEq(r.realizedPnl, 196e18); // 4 × (2390 − 2341)
        assertEq(r.sizeAfter, 6e18); // 10 - 4
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1);

        // SL fires: reduce 4 at 2,297 → realized −176; entry and epoch unchanged
        r = _delta(ALICE_SUB_1, MKT, -4e18, 2297e18, MARK);
        assertEq(r.realizedPnl, -176e18); // 4 × (2297 − 2341)
        assertEq(r.sizeAfter, 2e18); // 6 - 4
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1);

        // the short mirror: open −10 at 2,341
        _open(BOB_SUB_1, MKT, -10e18, 2341e18);

        // TP fires: buyback 4 at 2,300 → realized +164; entry unchanged
        r = _delta(BOB_SUB_1, MKT, 4e18, 2300e18, MARK);
        assertEq(r.realizedPnl, 164e18); // 4 × (2341 − 2300)
        assertEq(r.sizeAfter, -6e18); // -10 + 4
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1);

        // SL fires: buyback 4 at 2,380 → realized −156; entry and epoch unchanged
        r = _delta(BOB_SUB_1, MKT, 4e18, 2380e18, MARK);
        assertEq(r.realizedPnl, -156e18); // 4 × (2341 − 2380)
        assertEq(r.sizeAfter, -2e18); // -6 + 4
        assertEq(r.entryAfter, 2341e18);
        assertEq(r.versionAfter, 1);
    }

    function test_applyDelta_whenRealizingOddLots_shouldRoundAgainstTheUser() public {
        _open(ALICE_SUB_1, MKT, 0.5e18, 2341e18);
        // 1-wei price gain on half a unit = 0.5 wei of cash → credit floors to 0
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -0.5e18, 2341e18 + 1, MARK);
        assertEq(r.realizedPnl, 0);

        _open(ALICE_SUB_1, MKT, 0.5e18, 2341e18);
        // 1-wei price loss → charge rounds UP in magnitude to 1 wei
        r = _delta(ALICE_SUB_1, MKT, -0.5e18, 2341e18 - 1, MARK);
        assertEq(r.realizedPnl, -1);

        _open(ALICE_SUB_1, MKT, -0.5e18, 2341e18);
        // short mirror: 1-wei price drop = 0.5 wei gain → credit floors to 0
        r = _delta(ALICE_SUB_1, MKT, 0.5e18, 2341e18 - 1, MARK);
        assertEq(r.realizedPnl, 0);

        _open(ALICE_SUB_1, MKT, -0.5e18, 2341e18);
        // 1-wei price rise → charge rounds UP in magnitude to 1 wei
        r = _delta(ALICE_SUB_1, MKT, 0.5e18, 2341e18 + 1, MARK);
        assertEq(r.realizedPnl, -1);
    }
}
