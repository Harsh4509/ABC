// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager position views and the delist gate on live positions.
contract PositionManagerViewsTest is PositionManagerTestBase {
    // livePositionsOf

    function test_livePositionsOf_whenPositionsOpenAndClose_shouldTrackLiveCount() public {
        assertEq(marketRegistry.livePositionsOf(MKT), 0);

        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _open(BOB_SUB_1, MKT, -4e18, MARK);
        _open(ALICE_SUB_1, MKT2, 1e18, MARK2);
        assertEq(marketRegistry.livePositionsOf(MKT), 2);
        assertEq(marketRegistry.livePositionsOf(MKT2), 1);

        // increase and partial reduce keep the record live
        _delta(ALICE_SUB_1, MKT, 5e18, MARK, MARK);
        _delta(ALICE_SUB_1, MKT, -3e18, MARK, MARK);
        assertEq(marketRegistry.livePositionsOf(MKT), 2);

        // a reversal closes one record and opens another
        _delta(BOB_SUB_1, MKT, 10e18, MARK, MARK);
        assertEq(marketRegistry.livePositionsOf(MKT), 2);

        // full closes through each door
        _delta(ALICE_SUB_1, MKT, -12e18, MARK, MARK);
        assertEq(marketRegistry.livePositionsOf(MKT), 1);
        _liquidate(BOB_SUB_1, MKT, -6e18, MARK, MARK);
        assertEq(marketRegistry.livePositionsOf(MKT), 0);
        _closeAtMark(ALICE_SUB_1, MKT2, MARK2);
        assertEq(marketRegistry.livePositionsOf(MKT2), 0);
    }

    function test_setStatusDelisted_whenLivePositions_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketHasPositions.selector, MKT, uint256(1)));
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.DELISTED);
    }

    function test_setStatusDelisted_whenSplitRoundsPositions_shouldLeaveNoOiAndDelist() public {
        _open(ALICE_SUB_1, MKT, 1e18 + 1, MARK);
        _open(BOB_SUB_1, MKT, 1e18 + 1, MARK);
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.5e18); // 1:2 reverse; each record catches up with its own floor

        // each close subtracts exactly the base units its record held: the sum drains to zero
        _closeAtMark(ALICE_SUB_1, MKT, MARK);
        _closeAtMark(BOB_SUB_1, MKT, MARK);
        assertEq(marketRegistry.stateOf(MKT).openInterestLong, 0);
        assertEq(marketRegistry.livePositionsOf(MKT), 0);

        vm.prank(riskAdmin);
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.DELISTED);
        assertEq(uint8(marketRegistry.statusOf(MKT)), uint8(IMarketRegistry.MarketStatus.DELISTED));
    }

    // splitAdjustedPosition

    function test_splitAdjustedPosition_whenSleeper_shouldValueAtCurrentScale() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);

        // 2-for-1 split: valued correctly without a touch
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);
        (int256 size, uint256 entry) = positionManager.splitAdjustedPosition(ALICE_SUB_1, MKT);
        assertEq(size, 20e18);
        assertEq(entry, 1170e18);

        // an 8:1 reverse split on top (S 2 → 0.25): still the open-time notional
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.125e18);
        (size, entry) = positionManager.splitAdjustedPosition(ALICE_SUB_1, MKT);
        assertEq(size, 2.5e18); // 10 × 0.25
        assertEq(entry, 9360e18); // 2340 / 0.25

        // a fresh position at the current scale reads back as stored
        _open(BOB_SUB_1, MKT, -4e18, 9360e18);
        (size, entry) = positionManager.splitAdjustedPosition(BOB_SUB_1, MKT);
        assertEq(size, -4e18);
        assertEq(entry, 9360e18);
    }

    function test_splitAdjustedPosition_whenNoPosition_shouldReturnZeroStruct() public {
        // never opened
        (int256 size, uint256 entry) = positionManager.splitAdjustedPosition(ALICE_SUB_1, MKT);
        assertEq(size, 0);
        assertEq(entry, 0);

        // opened and closed: the dead epoch reads zero too
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);
        _delta(ALICE_SUB_1, MKT, -10e18, 2340e18, MARK);
        (size, entry) = positionManager.splitAdjustedPosition(ALICE_SUB_1, MKT);
        assertEq(size, 0);
        assertEq(entry, 0);
    }

    // openPositionsOf

    function test_openPositionsOf_whenNoPosition_shouldReturnEmpty() public {
        assertEq(positionManager.openPositionsOf(ALICE_SUB_1).length, 0);

        // opened and closed: nothing live
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);
        _delta(ALICE_SUB_1, MKT, -10e18, 2340e18, MARK);
        assertEq(positionManager.openPositionsOf(ALICE_SUB_1).length, 0);
    }

    function test_openPositionsOf_whenSeveralMarkets_shouldMatchTheSingleMarketViews() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);
        _open(ALICE_SUB_1, MKT2, -4e18, 361e18);
        _open(BOB_SUB_1, MKT, -10e18, 2340e18);

        // accruals on both markets and a split the positions have not caught up on
        _pushRoll(MKT, 3e18);
        _pushRoll(MKT2, 1e18);
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);

        IPositionManager.OpenPosition[] memory open = positionManager.openPositionsOf(ALICE_SUB_1);
        uint16[] memory ids = positionManager.openMarketsOf(ALICE_SUB_1);
        assertEq(open.length, 2);
        for (uint256 i; i < 2; ++i) {
            (int256 size, uint256 entry) = positionManager.splitAdjustedPosition(ALICE_SUB_1, ids[i]);
            assertEq(open[i].marketId, ids[i]);
            assertEq(open[i].size, size);
            assertEq(open[i].entryPrice, entry);
            assertEq(open[i].pendingCashflow, positionManager.pendingCashflow(ALICE_SUB_1, ids[i]));
        }

        assertEq(open[0].marketId, MKT);
        assertEq(open[0].size, 20e18);
        assertEq(open[0].entryPrice, 1170e18);
        assertEq(open[0].pendingCashflow, 30e18);
        assertEq(open[1].marketId, MKT2);
        assertEq(open[1].size, -4e18);
        assertEq(open[1].pendingCashflow, -4e18);
    }

    function test_openPositionsOf_whenAMarketCloses_shouldDropIt() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);
        _open(ALICE_SUB_1, MKT2, -4e18, 361e18);
        _delta(ALICE_SUB_1, MKT, -10e18, 2340e18, MARK);

        IPositionManager.OpenPosition[] memory open = positionManager.openPositionsOf(ALICE_SUB_1);
        assertEq(open.length, 1);
        assertEq(open[0].marketId, MKT2);
        assertEq(open[0].size, -4e18);
        assertEq(open[0].entryPrice, 361e18);
    }

    // positionOf & getPosition

    function test_positionOf_whenEpochTurnsOver_shouldResolveTheLiveRecord() public {
        // no position yet
        (IPositionManager.Position memory pos, bytes32 id) = positionManager.positionOf(ALICE_SUB_1, MKT);
        assertEq(id, positionManager.positionIdOf(ALICE_SUB_1, MKT, 1));
        assertEq(pos.size, 0);

        // open position
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        (pos, id) = positionManager.positionOf(ALICE_SUB_1, MKT);
        assertEq(pos.size, 10e18);
        assertEq(pos.entryPrice, 2341e18);

        // close existing position
        bytes32 deadId = id;
        _delta(ALICE_SUB_1, MKT, -10e18, 2341e18, MARK);

        // open new position in same market
        _open(ALICE_SUB_1, MKT, -3e18, 2400e18);
        (pos, id) = positionManager.positionOf(ALICE_SUB_1, MKT);
        assertEq(id, positionManager.positionIdOf(ALICE_SUB_1, MKT, 2));
        assertEq(pos.size, -3e18);
        assertEq(pos.entryPrice, 2400e18);

        assertEq(positionManager.getPosition(deadId).size, 0);
        assertEq(positionManager.getPosition(id).size, -3e18);
    }

    // liveVersion & positionIdOf

    function test_liveVersion_whenNeverOpened_shouldReadOneAndPredictFirstId() public {
        // version starts at 1
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), 1);

        bytes32 predicted = positionManager.positionIdOf(ALICE_SUB_1, MKT, 1);
        IPositionManager.DeltaResult memory r = _open(ALICE_SUB_1, MKT, 10e18, MARK);
        assertEq(r.positionId, predicted);
        assertEq(positionManager.liveVersion(ALICE_SUB_1, MKT), 1); // an open does not bump
    }

    // openMarketsOf, countOf & hasOpenPositions

    function test_openMarketsOf_whenLifecycleRuns_shouldTrackLiveSet() public {
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
        assertEq(positionManager.countOf(ALICE_SUB_1), 0);

        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _open(ALICE_SUB_1, MKT2, -5e18, MARK);
        assertTrue(positionManager.hasOpenPositions(ALICE_SUB_1));
        assertEq(positionManager.countOf(ALICE_SUB_1), 2);
        assertEq(positionManager.openMarketsOf(ALICE_SUB_1).length, 2);

        // a close drops the market from the set
        _delta(ALICE_SUB_1, MKT, -10e18, MARK, MARK);
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);
        assertEq(positionManager.openMarketsOf(ALICE_SUB_1)[0], MKT2);

        // a reverse keeps it live through the epoch bump
        _delta(ALICE_SUB_1, MKT2, 8e18, MARK, MARK); // -5 → +3
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);
        assertEq(positionManager.openMarketsOf(ALICE_SUB_1)[0], MKT2);

        // a full liquidation drops it
        _liquidate(ALICE_SUB_1, MKT2, -3e18, MARK, MARK);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
        assertEq(positionManager.countOf(ALICE_SUB_1), 0);

        // closeAtMark drops it too
        _open(ALICE_SUB_1, MKT, 2e18, MARK);
        _closeAtMark(ALICE_SUB_1, MKT, MARK);
        assertFalse(positionManager.hasOpenPositions(ALICE_SUB_1));
        assertEq(positionManager.openMarketsOf(ALICE_SUB_1).length, 0);
    }
}
