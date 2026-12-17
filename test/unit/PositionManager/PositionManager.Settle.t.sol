// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";

/// @notice PositionManager.settle: accruals paid without moving the size.
contract PositionManagerSettleTest is PositionManagerTestBase {
    function test_settle_whenCallerNotExecutor_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        vm.prank(rando);
        vm.expectRevert(IPositionManager.NotTradeExecutor.selector);
        positionManager.settle(ALICE_SUB_1, MKT);
    }

    function test_settle_whenNoPosition_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NoPosition.selector, ALICE_SUB_1, MKT));
        _settle(ALICE_SUB_1, MKT);
    }

    function test_settle_whenMarketPaused_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushRoll(MKT, 3e18);
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(MKT));

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _settle(ALICE_SUB_1, MKT);
    }

    function test_settle_whenMarketReduceOnly_shouldApply() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushRoll(MKT, 3e18);
        vm.prank(riskAdmin);
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        assertEq(_settle(ALICE_SUB_1, MKT).accrualCashflow, 30e18);
    }

    function test_settle_whenNothingPending_shouldSettleZero() public {
        IPositionManager.DeltaResult memory open = _open(ALICE_SUB_1, MKT, 10e18, MARK);
        IPositionManager.DeltaResult memory r = _settle(ALICE_SUB_1, MKT);
        assertEq(r.accrualCashflow, 0);
        assertEq(r.realizedPnl, 0);
        assertEq(r.positionId, open.positionId);
        assertEq(r.versionBefore, 1);
        assertEq(r.versionAfter, 1);
        assertEq(r.sizeAfter, 10e18);
        assertEq(r.entryAfter, uint128(MARK));
    }

    /// A settle is the first half of every touch on its own: the accruals land, the record
    /// re-anchors, and nothing else about it or the market's open interest moves.
    function test_settle_whenAccrualsPending_shouldSettleAndReanchorWithoutMovingSize() public {
        IPositionManager.DeltaResult memory aliceOpen = _open(ALICE_SUB_1, MKT, 10e18, MARK);
        IPositionManager.DeltaResult memory bobOpen = _open(BOB_SUB_1, MKT, -4e18, MARK);
        _pushRoll(MKT, 3e18); // $3 to longs, −$3 to shorts per unit
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay, shorts receive $0.20 per unit
        _pushBorrow(MKT, -0.0001e18, MARK); // shorts pay $0.20 per unit
        int256 bookBefore = marketRegistry.bookValue();

        // alice, 10 long: 10 × ($3 − $0.20); size and entry untouched
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, aliceOpen.positionId, 0, 10e18, 0, 0, 0, 28e18);
        IPositionManager.DeltaResult memory r = _settle(ALICE_SUB_1, MKT);
        assertEq(r.accrualCashflow, 28e18);
        assertEq(r.realizedPnl, 0);
        assertEq(r.sizeAfter, 10e18);
        assertEq(r.entryAfter, uint128(MARK));
        assertEq(r.versionAfter, 1);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        IPositionManager.Position memory alicePos = positionManager.getPosition(aliceOpen.positionId);
        assertEq(alicePos.size, 10e18);
        assertEq(alicePos.entryPrice, uint128(MARK));
        assertEq(alicePos.accrualSnapshot, 2.8e18);

        // the book no longer owes alice's 28; bob's −12 is still pending
        assertEq(marketRegistry.bookValue(), bookBefore + 28e18 * 1e36);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -12e18);

        // bob, 4 short: 4 × (−$3 + $0.20 − $0.20)
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(BOB_SUB_1, MKT, bobOpen.positionId, 0, -4e18, 0, 0, 0, -12e18);
        assertEq(_settle(BOB_SUB_1, MKT).accrualCashflow, -12e18);
        assertEq(marketRegistry.bookValue(), bookBefore + 28e18 * 1e36 - 12e18 * 1e36);

        // open interest never moved; the book equals the records
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 10e18);
        assertEq(state.openInterestShort, 4e18);
        _assertBookEqualsRecords([ALICE_SUB_1, BOB_SUB_1, ALICE_SUB_2]);

        // a second settle finds nothing
        assertEq(_settle(ALICE_SUB_1, MKT).accrualCashflow, 0);
    }

    function test_settle_whenSplitPending_shouldRescaleAndSettleAccruals() public {
        IPositionManager.DeltaResult memory open = _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushRoll(MKT, 3e18); // 30 at the old scale
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);

        IPositionManager.DeltaResult memory r = _settle(ALICE_SUB_1, MKT);
        assertEq(r.accrualCashflow, 30e18);
        assertEq(r.sizeAfter, 20e18);
        assertEq(r.entryAfter, uint128(MARK / 2));
        IPositionManager.Position memory pos = positionManager.getPosition(open.positionId);
        assertEq(pos.size, 20e18);
        assertEq(pos.entryPrice, uint128(MARK / 2));
        assertEq(pos.splitFactorSnapshot, 2e18);
        assertEq(pos.accrualSnapshot, 3e18);

        // base units are unchanged; the next entry is per current unit, $1 on each of 20
        assertEq(marketRegistry.stateOf(MKT).openInterestLong, 10e18);
        _pushRoll(MKT, 1e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 20e18);
        _assertBookEqualsRecords([ALICE_SUB_1, ALICE_SUB_2, BOB_SUB_1]);
    }

    function test_settle_shouldNotRefreshTheMark() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushRoll(MKT, 3e18);
        IMarketRegistry.MarketState memory before = marketRegistry.stateOf(MKT);
        vm.warp(vm.getBlockTimestamp() + 100);

        _settle(ALICE_SUB_1, MKT);

        IMarketRegistry.MarketState memory after_ = marketRegistry.stateOf(MKT);
        assertEq(after_.markAt, before.markAt);
        assertEq(after_.markValue, before.markValue);
        assertEq(after_.unrealizedPnl, before.unrealizedPnl);
    }

    function _settle(bytes32 acct, uint16 mkt) internal returns (IPositionManager.DeltaResult memory r) {
        vm.prank(executor);
        r = positionManager.settle(acct, mkt);
    }
}
