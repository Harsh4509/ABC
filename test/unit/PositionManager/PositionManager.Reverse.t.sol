// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager.applyDelta reversing a position: the old side realized and the
///         residual opened, as one net book delta.
contract PositionManagerReverseTest is PositionManagerTestBase {
    // applyDelta · reverse

    function test_applyDelta_whenReversed_shouldRealizeOldSideAndOpenResidual() public {
        // reverse a long into a short
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        bytes32 oldId = positionManager.positionIdOf(ALICE_SUB_1, MKT, 1);
        bytes32 newId = positionManager.positionIdOf(ALICE_SUB_1, MKT, 2);

        // delta −16 at exec 2,360: close leg realizes 10 × 19 = +190, residual −6 short;
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, oldId, -10e18, 0, 2360e18, 1e18, 190e18, 0);
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, newId, -6e18, -6e18, 2360e18, 1e18, 0, 0);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -16e18, 2360e18, MARK);
        assertEq(r.realizedPnl, 190e18);
        assertEq(r.versionBefore, 1);
        assertEq(r.versionAfter, 2);
        assertEq(r.sizeAfter, -6e18);
        assertEq(r.entryAfter, 2360e18);
        assertEq(r.positionId, newId);

        assertEq(positionManager.getPosition(oldId).size, 0); // old record died with its epoch
        (IPositionManager.Position memory live,) = positionManager.positionOf(ALICE_SUB_1, MKT);
        assertEq(live.size, -6e18);
        assertEq(live.entryPrice, 2360e18);
        assertTrue(positionManager.hasOpenPositions(ALICE_SUB_1)); // market stays live for the account
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);

        // the OI hand-over happens in one mutation: long side drained, short side seeded
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 6e18);

        // reverse the residual short back into a long on the same subaccount
        bytes32 newId2 = positionManager.positionIdOf(ALICE_SUB_1, MKT, 3);

        // delta +16 at exec 2,320: close leg realizes 6 × 40 = +240, residual +10 long
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, newId, 6e18, 0, 2320e18, 1e18, 240e18, 0);
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, newId2, 10e18, 10e18, 2320e18, 1e18, 0, 0);
        r = _delta(ALICE_SUB_1, MKT, 16e18, 2320e18, MARK);
        assertEq(r.realizedPnl, 240e18);
        assertEq(r.versionBefore, 2);
        assertEq(r.versionAfter, 3);
        assertEq(r.sizeAfter, 10e18);
        assertEq(r.entryAfter, 2320e18);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 0);
    }

    function test_applyDelta_whenReversed_shouldAccrualCashflowsFirst() public {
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
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -16e18, MARK, MARK);
        assertEq(r.accrualCashflow, 28e18);
        assertEq(r.sizeAfter, -6e18); // 10 - 16
        assertEq(r.versionAfter, 2);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, MARK, 1e18, 0, -12e18);
        IPositionManager.DeltaResult memory rBob = _delta(BOB_SUB_1, MKT, 6e18, MARK, MARK);
        assertEq(rBob.accrualCashflow, -12e18);
        assertEq(rBob.sizeAfter, 2e18); // -4 + 6
        assertEq(rBob.versionAfter, 2);

        // the OI handed over: alice 6 short, bob 2 long
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 2e18);
        assertEq(state.openInterestShort, 6e18);
        assertEq(state.accLong, 2.82e18);
        assertEq(state.accShort, -3.04e18);

        // the residuals start with fresh anchors on their NEW side: nothing pending at birth
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);
        IPositionManager.Position memory alicePos = positionManager.getPosition(r.positionId);
        assertEq(alicePos.accrualSnapshot, -3.04e18); // short-side anchor
        IPositionManager.Position memory bobPos = positionManager.getPosition(rBob.positionId);
        assertEq(bobPos.accrualSnapshot, 2.82e18); // long-side anchor

        // the next dividend lands on the residual side and size
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), -0.24e18); // 6 × -4e16
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0.04e18); // 2 × 2e16
    }

    function test_applyDelta_whenReverseResidualBreachesOiCap_shouldRevertWhole() public {
        // room on the long side, a tight cap on the short side
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, 100_000e18, 10_000e18);

        _open(ALICE_SUB_1, MKT, 10e18, MARK); // long $20,000
        _open(BOB_SUB_1, MKT, -4e18, MARK); // short $8,000

        // reversing 10 long into 2 short would put the short side at $12,000 > $10,000:
        // the whole reverse reverts the close leg never survives on its own
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _delta(ALICE_SUB_1, MKT, -12e18, MARK, MARK);

        // a residual that fills the cap exactly passes: 1 short → $10,000
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -11e18, MARK, MARK);
        assertEq(r.sizeAfter, -1e18);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 5e18);
    }

    function test_applyDelta_whenReversedAtMaxMarkets_shouldStillReverse() public {
        // the close leg frees the slot before the open leg re-checks the cap
        vm.prank(riskAdmin);
        positionManager.setMaxMarketsPerAccount(1);
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);

        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -16e18, 2341e18, MARK);
        assertEq(r.sizeAfter, -6e18);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);
    }

    function test_applyDelta_whenReverseSpansSplits_shouldRescaleAndSettleAccruals() public {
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
        uint256 aliceReverseMark = 650e18;
        _pushFunding(MKT, 0.00001e18, aliceReverseMark);
        _pushBorrow(MKT, -0.00001e18, aliceReverseMark);

        // alice reverses right after the forward split: rescale 16 → 64, close the whole
        // side at 650, then the residual -16 opens at the new scale
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1, MKT, aliceOpen.positionId, -64e18, 0, aliceReverseMark, 1e18, 9600e18, 0.8e18
        );
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            ALICE_SUB_1,
            MKT,
            positionManager.positionIdOf(ALICE_SUB_1, MKT, 2),
            -16e18,
            -16e18,
            aliceReverseMark,
            1e18,
            0,
            0
        );
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -80e18, aliceReverseMark, aliceReverseMark);
        assertEq(r.sizeAfter, -16e18); // (16x4 - 80) = -16
        assertEq(r.entryAfter, 650e18);
        assertEq(r.realizedPnl, 9600e18); // 64 × (650 − 500) = 9600
        assertEq(r.accrualCashflow, 0.8e18); // 16 base × (7e16 − 2e16) = 0.8e18
        assertEq(r.versionAfter, 2);

        IPositionManager.Position memory alicePos = positionManager.getPosition(r.positionId);
        assertEq(alicePos.size, -16e18);
        assertEq(alicePos.entryPrice, 650e18);
        assertEq(alicePos.accrualSnapshot, -14e16); // short-side anchor
        assertEq(alicePos.splitFactorSnapshot, 4e18);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 12e18); // bob 8 + alice residual 16 current / 4
        assertEq(state.accLong, 7e16);
        assertEq(state.accShort, -14e16);

        // an 8:1 reverse split: S 4 → 0.5, prices ×8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestShort, 12e18);
        assertEq(state.splitFactor, 0.5e18); // 4 * 0.125

        // a dividend per current unit at the merged scale reaches base units at half
        // accLong: 7e16 + 0.092e18 × 0.5 = 11.6e16
        // accShort: -14e16 - 0.184e18 × 0.5 = -23.2e16
        _pushDividend(MKT, 0.092e18, -0.184e18);
        uint256 bobReverseMark = 4400e18;

        // bob slept through both splits: the reverse catches him up over the composed
        // factor (1 → 4 → 0.5): -8 → -4, entry 2000 → 4000, then flips +2 long
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, bobOpen.positionId, 4e18, 0, bobReverseMark, 1e18, -1600e18, -1.536e18
        );
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(
            BOB_SUB_1, MKT, positionManager.positionIdOf(BOB_SUB_1, MKT, 2), 2e18, 2e18, bobReverseMark, 1e18, 0, 0
        );
        r = _delta(BOB_SUB_1, MKT, 6e18, bobReverseMark, bobReverseMark);
        assertEq(r.sizeAfter, 2e18); // -8x0.5 + 6
        assertEq(r.entryAfter, 4400e18);
        assertEq(r.realizedPnl, -1600e18); // 4 × (4000 − 4400)
        assertEq(r.accrualCashflow, -1.536e18); // 8 base × (-23.2e16 + 4e16)
        assertEq(r.versionAfter, 2);

        IPositionManager.Position memory bobPos = positionManager.getPosition(r.positionId);
        assertEq(bobPos.size, 2e18);
        assertEq(bobPos.entryPrice, 4400e18);
        assertEq(bobPos.accrualSnapshot, 11.6e16); // long-side anchor
        assertEq(bobPos.splitFactorSnapshot, 0.5e18);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 4e18); // bob's residual 2 current / 0.5
        assertEq(state.openInterestShort, 4e18); // alice's reverse short 16 current / 4
        assertEq(state.accLong, 11.6e16);
        assertEq(state.accShort, -23.2e16);
    }

    function test_applyDelta_whenReversed_shouldMatchCloseThenOpen() public {
        // a dividend before the opens and a roll after, so the equivalence covers the settle too
        _pushDividend(MKT, 0.02e18, -0.04e18);

        // alice reverses in one call; bob replays it as an explicit close then open
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _open(BOB_SUB_1, MKT, 10e18, 2341e18);
        _pushRoll(MKT, 0.05e18);

        IPositionManager.DeltaResult memory rev = _delta(ALICE_SUB_1, MKT, -16e18, 2360e18, MARK);
        IPositionManager.DeltaResult memory bobClose = _delta(BOB_SUB_1, MKT, -10e18, 2360e18, MARK);
        IPositionManager.DeltaResult memory bobOpen = _delta(BOB_SUB_1, MKT, -6e18, 2360e18, MARK);

        // one result carries both legs: the close's pnl and settle, the open's size/entry/version
        assertEq(rev.realizedPnl, bobClose.realizedPnl);
        assertEq(rev.accrualCashflow, 0.5e18); // 10 × 0.05
        assertEq(rev.accrualCashflow, bobClose.accrualCashflow);
        assertEq(rev.versionAfter, bobOpen.versionAfter);
        assertEq(rev.sizeAfter, bobOpen.sizeAfter);
        assertEq(rev.entryAfter, bobOpen.entryAfter);
        assertEq(bobOpen.accrualCashflow, 0);

        // the live records agree on every field
        (IPositionManager.Position memory alicePos,) = positionManager.positionOf(ALICE_SUB_1, MKT);
        (IPositionManager.Position memory bobPos,) = positionManager.positionOf(BOB_SUB_1, MKT);
        assertEq(alicePos.size, bobPos.size);
        assertEq(alicePos.entryPrice, bobPos.entryPrice);
        assertEq(alicePos.accrualSnapshot, bobPos.accrualSnapshot);
        assertEq(alicePos.splitFactorSnapshot, bobPos.splitFactorSnapshot);
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), positionManager.liveVersion(BOB_SUB_1, MKT));

        // identical OI contributions: 2 × 6 short, nothing long
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 12e18);
    }

    function testFuzz_applyDelta_whenReversed_shouldMatchCloseThenOpen(
        uint128 size0,
        uint128 residual,
        uint128 price0,
        uint128 price1,
        bool isLong
    ) public {
        uint256 s = bound(size0, 1, 1e27);
        uint256 n = bound(residual, 1, 1e27);
        uint256 e = bound(price0, 1e6, 1e27);
        uint256 x = bound(price1, 1e6, 1e27);
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);

        int256 open0 = isLong ? int256(s) : -int256(s);
        int256 flip = isLong ? -int256(s + n) : int256(s + n);
        int256 res = isLong ? -int256(n) : int256(n);

        _open(ALICE_SUB_1, MKT, open0, e);
        _open(BOB_SUB_1, MKT, open0, e);

        IPositionManager.DeltaResult memory rev = _delta(ALICE_SUB_1, MKT, flip, x, MARK);
        IPositionManager.DeltaResult memory bobClose = _delta(BOB_SUB_1, MKT, -open0, x, MARK);
        IPositionManager.DeltaResult memory bobOpen = _delta(BOB_SUB_1, MKT, res, x, MARK);

        assertEq(rev.realizedPnl, bobClose.realizedPnl);
        assertEq(rev.versionAfter, bobOpen.versionAfter);
        assertEq(rev.sizeAfter, bobOpen.sizeAfter);
        assertEq(rev.entryAfter, bobOpen.entryAfter);

        (IPositionManager.Position memory alicePos,) = positionManager.positionOf(ALICE_SUB_1, MKT);
        (IPositionManager.Position memory bobPos,) = positionManager.positionOf(BOB_SUB_1, MKT);
        assertEq(alicePos.size, bobPos.size);
        assertEq(alicePos.entryPrice, bobPos.entryPrice);
        assertEq(alicePos.accrualSnapshot, bobPos.accrualSnapshot);
        assertEq(alicePos.splitFactorSnapshot, bobPos.splitFactorSnapshot);
    }
}
