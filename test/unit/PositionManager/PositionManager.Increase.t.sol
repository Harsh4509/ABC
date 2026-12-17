// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager.applyDelta increasing a position: re-averaged entry, accruals settled
///         first, splits and OI caps.
contract PositionManagerIncreaseTest is PositionManagerTestBase {
    // applyDelta · increase

    function test_applyDelta_whenIncrease_shouldAggregateAndReaverage() public {
        // open a long position
        IPositionManager.DeltaResult memory r = _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 0);

        // increase the position
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, r.positionId, 10e18, 20e18, 2351e18, 1e18, 0, 0);
        IPositionManager.DeltaResult memory r2 = _delta(ALICE_SUB_1, MKT, 10e18, 2351e18, MARK);
        assertEq(r2.positionId, r.positionId);
        assertEq(r2.sizeAfter, 20e18);
        assertEq(r2.entryAfter, 2346e18); // (10·2341 + 10·2351) / 20
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 20e18);
        assertEq(state.openInterestShort, 0);

        // open a short position
        IPositionManager.DeltaResult memory r3 = _open(ALICE_SUB_1, MKT2, -10e18, 361e18);
        state = marketRegistry.stateOf(MKT2);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 10e18);
        // increase the position
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT2, r3.positionId, -5e18, -15e18, 367e18, 1e18, 0, 0);
        IPositionManager.DeltaResult memory r4 = _delta(ALICE_SUB_1, MKT2, -5e18, 367e18, MARK2);
        assertEq(r4.positionId, r3.positionId);
        assertEq(r4.sizeAfter, -15e18);
        assertEq(r4.entryAfter, 363e18); // (10·361 + 5·367) / 15
        state = marketRegistry.stateOf(MKT2);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 15e18);
    }

    function test_applyDelta_whenIncrease_shouldAccrualCashflowsFirst() public {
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
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, 10e18, 20e18, MARK, 1e18, 0, 28e18
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, 10e18, MARK, MARK);
        assertEq(r.accrualCashflow, 28e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, -4e18, -8e18, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, -4e18, MARK, MARK);
        assertEq(rBob.accrualCashflow, -12e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);

        // the market's indices hold every push
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 20e18);
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.accLong, 2.82e18);
        assertEq(state.accShort, -3.04e18);

        // both records re-anchored at the stored indices
        alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.accrualSnapshot, 2.82e18);
        assertEq(alicePos.splitFactorSnapshot, 1e18);
        bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.accrualSnapshot, -3.04e18);
        assertEq(bobPos.splitFactorSnapshot, 1e18);

        // the next dividend lands on the increased sizes (20 long, 8 short)
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.4e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.32e18);
    }

    function test_applyDelta_whenAccrualNotExact_shouldRoundAgainstTrader() public {
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 1, MARK); // 1 wei long
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -1, MARK); // 1 wei short

        // a roll of $0.70 per unit for longs and against shorts, then funding at
        // 0.00025 × $2,000 = $0.50 per unit against longs and for shorts
        _pushRoll(MKT, 0.7e18);
        _pushFunding(MKT, -0.00025e18, MARK);

        // index deltas per base unit: long 0.7e18 − 0.5e18 = 0.2e18, short −0.7e18 + 0.5e18 = −0.2e18
        // each position holds 1 base unit and settles floor(1 × delta / 1e18): a fraction of a
        // wei, so the credit rounds down to 0 and the debit rounds down to -1

        // alice (long): floor(0.2) = 0
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, aliceOpen.positionId, 1, 2, MARK, 1e18, 0, 0);
        _delta(ALICE_SUB_1, MKT, 1, MARK, MARK);

        // bob (short): floor(-0.2) = -1
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, -1, -2, MARK, 1e18, 0, -1);
        _delta(BOB_SUB_1, MKT, -1, MARK, MARK);
    }

    function test_applyDelta_whenIncreaseSpansSplits_shouldRescaleAndSettleAccruals() public {
        // a dividend lands before anyone opens: 2e16 / −4e16 per base unit
        _pushDividend(MKT, 0.02e18, -0.04e18);

        // open positions
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 16e18, MARK); // alice long
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -8e18, MARK); // bob short

        // a 4× split: base units and indices stay put, S = 4
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 4e18);
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 16e18); // base units: a split moves nothing
        assertEq(state.openInterestShort, 8e18);
        assertEq(state.accLong, 2e16);
        assertEq(state.accShort, -4e16);
        uint256 quarterMark = MARK / 4; // $500 — the split-consistent mark

        // a dividend per current unit at S = 4 reaches base units four times over:
        // 0.01 → 4e16 and −0.02 → −8e16, so accLong 6e16 and accShort −12e16
        _pushDividend(MKT, 0.01e18, -0.02e18);

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, 16e18, 80e18, 500e18, 1e18, 0, 0.64e18
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, 16e18, 500e18, quarterMark);
        assertEq(r.sizeAfter, 80e18); // 16x4 +16
        assertEq(r.entryAfter, 500e18); // 2000 × 1/4
        assertEq(r.accrualCashflow, 0.64e18); // 16 base × (6e16 − 2e16)

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, -8e18, -40e18, 500e18, 1e18, 0, -0.64e18
        );
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, -8e18, 500e18, quarterMark);
        assertEq(rBob.sizeAfter, -40e18); // -8x4 + -8
        assertEq(rBob.entryAfter, 500e18); // 2000 × 1/4
        assertEq(rBob.accrualCashflow, -0.64e18); // 8 base × (-12e16 + 4e16)

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 20e18); // 80 current / 4
        assertEq(state.openInterestShort, 10e18); // 40 current / 4
        assertEq(state.accLong, 6e16);
        assertEq(state.accShort, -12e16);

        IPositionManager.Position memory alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.size, 80e18);
        assertEq(alicePos.entryPrice, 500e18);
        assertEq(alicePos.accrualSnapshot, 6e16);
        assertEq(alicePos.splitFactorSnapshot, 4e18);
        IPositionManager.Position memory bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.size, -40e18);
        assertEq(bobPos.entryPrice, 500e18);
        assertEq(bobPos.accrualSnapshot, -12e16);
        assertEq(bobPos.splitFactorSnapshot, 4e18);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 20e18);
        assertEq(state.openInterestShort, 10e18);
        assertEq(state.accLong, 6e16);
        assertEq(state.accShort, -12e16);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125
        uint256 mergedMark = quarterMark * 8; // $4,000

        // a dividend per current unit at S = 0.5 reaches base units at half:
        // 0.08 → 4e16 and −0.16 → −8e16, so accLong 10e16 and accShort −20e16
        _pushDividend(MKT, 0.08e18, -0.16e18);

        // the increase settles the dividend and rescales 8->1 before growing
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, 2e18, 12e18, 4000e18, 1e18, 0, 0.8e18
        );
        r = _delta(ALICE_SUB_1, MKT, 2e18, 4000e18, mergedMark);
        assertEq(r.sizeAfter, 12e18); // 80/8 + 2
        assertEq(r.entryAfter, 4000e18); // 500 × 8
        assertEq(r.accrualCashflow, 8e17); // 20 base × (10e16 − 6e16)

        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, -1e18, -6e18, 4000e18, 1e18, 0, -0.8e18
        );
        rBob = _delta(BOB_SUB_1, MKT, -1e18, 4000e18, mergedMark);
        assertEq(rBob.sizeAfter, -6e18); // -40/8 + -1
        assertEq(rBob.entryAfter, 4000e18); // 500 × 8
        assertEq(rBob.accrualCashflow, -8e17); // 10 base × (-20e16 - -12e16)

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 24e18); // 12 current / 0.5
        assertEq(state.openInterestShort, 12e18); // 6 current / 0.5
        assertEq(state.accLong, 10e16);
        assertEq(state.accShort, -20e16);

        alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.size, 12e18);
        assertEq(alicePos.entryPrice, 4000e18);
        assertEq(alicePos.accrualSnapshot, 10e16);
        assertEq(alicePos.splitFactorSnapshot, 0.5e18);
        bobPos = positionManager.getPosition(bobOpen.positionId);
        assertEq(bobPos.size, -6e18);
        assertEq(bobPos.entryPrice, 4000e18);
        assertEq(bobPos.accrualSnapshot, -20e16);
        assertEq(bobPos.splitFactorSnapshot, 0.5e18);
    }

    function test_applyDelta_whenIncreaseBreachesOiCap_shouldEnforceCapsPerSide() public {
        // asymmetric caps: $20,000 long / $10,000 short; MARK = $2,000
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, 20_000e18, 10_000e18);

        _open(ALICE_SUB_1, MKT, 8e18, MARK); // long $16,000
        _open(BOB_SUB_1, MKT, -4e18, MARK); // short $8,000

        // long increase over the long cap → blocked
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _delta(ALICE_SUB_1, MKT, 3e18, MARK, MARK); // $22,000 > $20,000

        // filling the long cap exactly passes
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, 2e18, MARK, MARK); // $20,000
        assertEq(r.sizeAfter, 10e18);

        // short increase over the short cap → blocked, even though it's the long side that is full
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _delta(BOB_SUB_1, MKT, -2e18, MARK, MARK); // $12,000 > $10,000

        // filling the short cap exactly passes
        r = _delta(BOB_SUB_1, MKT, -1e18, MARK, MARK); // $10,000
        assertEq(r.sizeAfter, -5e18);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 10e18);
        assertEq(shortOi, 5e18);
    }

    function test_applyDelta_whenIncrease_shouldReaverageAndRoundEntryAgainstTrader() public {
        // (1·100 + 2·200) / 3 = 166.6̄

        // longs round up
        _open(ALICE_SUB_1, MKT, 1e18, 100e18);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, 2e18, 200e18, MARK);
        assertEq(r.sizeAfter, 3e18);
        assertEq(r.entryAfter, 166_666_666_666_666_666_667);

        // shorts round down
        _open(BOB_SUB_1, MKT, -1e18, 100e18);
        r = _delta(BOB_SUB_1, MKT, -2e18, 200e18, MARK);
        assertEq(r.entryAfter, 166_666_666_666_666_666_666);

        // increasing at the current entry stays at the current entry
        r = _delta(ALICE_SUB_1, MKT, 5e18, 166_666_666_666_666_666_667, MARK);
        assertEq(r.entryAfter, 166_666_666_666_666_666_667);

        r = _delta(BOB_SUB_1, MKT, -5e18, 166_666_666_666_666_666_666, MARK);
        assertEq(r.entryAfter, 166_666_666_666_666_666_666);
    }

    function testFuzz_applyDelta_whenIncreased_shouldRoundEntryAgainstTrader(
        uint128 size0,
        uint128 delta,
        uint128 price0,
        uint128 price1,
        bool isLong
    ) public {
        // realistic protocol ranges keep s·e far from uint256 overflow
        uint256 s = bound(size0, 1, 1e27);
        uint256 d = bound(delta, 1, 1e27);
        uint256 e = bound(price0, 1e6, 1e27);
        uint256 x = bound(price1, 1e6, 1e27);
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);

        _open(ALICE_SUB_1, MKT, isLong ? int256(s) : -int256(s), e);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, isLong ? int256(d) : -int256(d), x, MARK);

        // bounded by the two prices
        uint256 entry = r.entryAfter;
        assertGe(entry, e < x ? e : x);
        assertLe(entry, e < x ? x : e);

        uint256 notional = s * e + d * x;
        if (isLong) {
            assertGe((s + d) * entry, notional);
            assertLt((s + d) * (entry - 1), notional);
        } else {
            assertLe((s + d) * entry, notional);
            assertGt((s + d) * (entry + 1), notional);
        }
    }
}
