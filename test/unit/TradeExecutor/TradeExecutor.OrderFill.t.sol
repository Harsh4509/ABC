// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {INonceLanes} from "src/interfaces/INonceLanes.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    ITradeExecutor,
    OrderType,
    SignedTradeIntent,
    TimeInForce,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";
import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorOrdersTestBase} from "../../base/TradeExecutorOrdersTestBase.sol";

/// @notice TradeExecutor._sizeFill and _recordSequence: the signed fill size, fills across
///         splits, and what IOC and GTC intents do with an unfilled remainder.
contract TradeExecutorOrderFillTest is TradeExecutorOrdersTestBase {
    using NonceLib for uint256;

    // ── the signed fill size ──

    function test_executeTradeIntent_whenFillSizeZero_shouldRevert() public {
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 0, 1e18));
        _execAt(_marketIntent({sizeDelta: 1e18}), MARK, 0);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 0, 1e18));
        _execAt(_limitIntent({sizeDelta: 1e18, limit: 2000e18}), MARK, 0);
    }

    function test_executeTradeIntent_whenFillExceedsFillable_shouldRevert() public {
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 1e18 + 1, 1e18));
        _execAt(_marketIntent({sizeDelta: 1e18}), MARK, 1e18 + 1);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 1e18 + 1, 1e18));
        _execAt(_intent({sizeDelta: 1e18}), MARK, 1e18 + 1);
    }

    function test_executeTradeIntent_whenReduceOnlyClampsFillable_shouldBoundFill() public {
        // a stop-loss for -15 on a 10-long may fill 10 at most
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory stopLoss = _stopLossIntent({sizeDelta: -15e18, trigger: 1900e18});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 11e18, 10e18));
        _execAt(stopLoss, 1900e18, 11e18);

        _execAt(stopLoss, 1900e18, 10e18);
        assertEq(_positionSize(), 0);
    }

    function test_executeTradeIntent_whenReduceOnlyWouldIncrease_shouldRevert() public {
        // a mis-signed TP carrying a same-direction delta dies in sizing
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        vm.expectRevert(ITradeExecutor.ReduceOnlyViolation.selector);
        _exec(
            _signAs(TRADER_PK, _takeProfitIntent({sizeDelta: 2e18, trigger: 2100e18, limit: 2100e18})),
            _bundle({mark: MARK, exec: MARK}),
            2e18
        );
    }

    function test_executeTradeIntent_whenReduceOnlyOnEmptyBook_shouldRevert() public {
        // orphaned SL: the position is already gone
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})), _bundle({mark: MARK, exec: MARK}), 10e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 10e18, 0));
        _exec(
            _signAs(TRADER_PK, _stopLossIntent({sizeDelta: -10e18, trigger: 1900e18})),
            _bundle({mark: 1800e18, exec: 1800e18}),
            10e18
        );
    }

    function test_executeTradeIntent_whenCloseAllOnFlatPosition_shouldRevert() public {
        TradeIntent memory closeAll = _intent({sizeDelta: CLOSE_ALL});
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), closeAll, 1e18);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 1e18, 0));
        _execSigned(_signAs(TRADER_PK, closeAll), b);
    }

    function test_executeTradeIntent_whenSplitFactorAtCreationZero_shouldRevert() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        o.sAtCreation = 0;
        vm.expectRevert(ITradeExecutor.ZeroSplitFactor.selector);
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    // ── every valid type, filled whole and partially ──
    function test_executeTradeIntent_whenEveryValidTypeIsFilledWholeAndPartially_shouldFollowTifAndPartialFlag()
        public
    {
        _fund(alice, 1_000_000e6); // one fresh book per fill
        for (uint8 t; t < TYPES; ++t) {
            Shape memory s = _shapeOf(OrderType(t));
            for (uint8 tif; tif < 2; ++tif) {
                if (tif == uint8(TimeInForce.IOC) ? !s.iocOk : !s.gtcOk) continue;
                for (uint8 fillMode; fillMode < 2; ++fillMode) {
                    _checkWholeFill(OrderType(t), TimeInForce(tif), fillMode == 1);
                    _checkPartialFill(OrderType(t), TimeInForce(tif), fillMode == 1);
                }
            }
        }
    }

    // ── the fill at the current split scale ──

    function test_executeTradeIntent_whenCloseAllSpansSplit_shouldFlatten() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL}));
        marketRegistry.pushSplit(MKT, 4e18); // 10 units @ 2,000 -> 40 units @ 500

        _exec(si, _bundle({mark: 500e18, exec: 500e18}), 40e18);
        assertEq(_positionSize(), 0);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
    }

    function test_executeTradeIntent_whenIncreaseSpansSplit_shouldTranslateDelta() public {
        // delta = sizeDelta × sNow / sAtCreation: +2 signed at 1e18 applies as +8 at 4e18,
        // the same economic exposure the trader signed for
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: 2e18}));
        marketRegistry.pushSplit(MKT, 4e18); // 10 units -> 40 units

        _exec(si, _bundle({mark: 500e18, exec: 500e18}), 8e18);
        assertEq(_positionSize(), 48e18); // 48e18 = 40e18 + 2e18 * 4e18 / 1e18
    }

    function test_executeTradeIntent_whenReduceSpansReverseSplit_shouldTranslateDelta() public {
        // reverse direction: -8 signed at 1e18 applies as -2 at 0.25e18
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: -8e18}));
        marketRegistry.pushSplit(MKT, 0.25e18); // 10 units -> 2.5 units

        _exec(si, _bundle({mark: 8000e18, exec: 8000e18}), 2e18);
        assertEq(_positionSize(), 0.5e18); // 0.5e18 = 2.5e18 - 8e18 * 0.25e18 / 1e18
    }

    function test_executeTradeIntent_whenTranslationTruncatesToZero_shouldRevert() public {
        // translation truncates toward zero: 3 wei × 0.25 = 0
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: 3}));
        marketRegistry.pushSplit(MKT, 0.25e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 3, 0));
        _exec(si, _bundle({mark: 8000e18, exec: 8000e18}), 3);
    }

    function test_executeTradeIntent_whenReduceOnlySpansSplit_shouldClampAtCurrentScale() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedTradeIntent memory si = _signAs(TRADER_PK, _stopLossIntent({sizeDelta: -12e18, trigger: 2100e18}));
        marketRegistry.pushSplit(MKT, 4e18); // 10 units -> 40 units

        _exec(si, _bundle({mark: 500e18, exec: 500e18}), 40e18);
        assertEq(_positionSize(), 0); // 0 = 40e18 - (12e18 * 4e18 / 1e18, clamped to 40)
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
    }

    // ── IOC: the remainder is dropped ──

    function test_executeTradeIntent_whenIocFilledPartially_shouldDropRemainderAndAdvanceLane() public {
        _fundSub(3000e6);
        TradeIntent memory market = _marketIntent({sizeDelta: 10e18});
        uint192 lane = market.nonce.getLane();

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, market.nonce, true, 4e18);
        _execAt(market, MARK, 4e18);
        assertEq(_positionSize(), 4e18);

        // the intent is complete: the lane moved on, nothing is held
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 1);
        assertEq(l.filled, 0);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, market.nonce, 1));
        _execAt(market, MARK, 6e18);
    }

    // ── GTC: a partially filled intent holds its seq with its progress (_recordSequence) ──

    function test_executeTradeIntent_whenGtcFilledPartially_shouldHoldSeqWithProgress() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, false, 4e18);
        _execAt(limit, MARK, 4e18);
        assertEq(_positionSize(), 4e18);

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 0); // the seq is still the lane's next
        assertEq(l.filled, 4e18);
        assertEq(tradeExecutor.inProgress(alice, lane), _digestOf(limit));
    }

    function test_executeTradeIntent_whenGtcContinued_shouldFillRemainderAndRelease() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();

        _execAt(limit, MARK, 4e18);
        _execAt(limit, MARK, 3e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 7e18);

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, true, 10e18);
        _execAt(limit, MARK, 3e18);
        assertEq(_positionSize(), 10e18);

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 1);
        assertEq(l.filled, 0);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, limit.nonce, 1));
        _execAt(limit, MARK, 1e18);
    }

    function test_executeTradeIntent_whenGtcFilledWholeAtOnce_shouldWriteNoProgress() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, true, 10e18);
        _execAt(limit, MARK, 10e18);

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 1);
        assertEq(l.filled, 0);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
    }

    function test_executeTradeIntent_whenGtcContinuationExceedsRemainder_shouldRevert() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        _execAt(limit, MARK, 4e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 7e18, 6e18));
        _execAt(limit, MARK, 7e18);
    }

    function test_executeTradeIntent_whenSeqHeldByAnotherIntent_shouldRevert() public {
        // a bracket: the entry at seq 0, a take-profit and a stop-loss both at seq 1
        TradeIntent memory entry = _fundedIntent({sizeDelta: 10e18, collateral: 3000e6});
        uint192 lane = entry.nonce.getLane();
        TradeIntent memory takeProfit =
            _inLane(_takeProfitIntent({sizeDelta: -10e18, trigger: 2100e18, limit: 2100e18}), lane, 1);
        TradeIntent memory stopLoss = _inLane(_stopLossIntent({sizeDelta: -10e18, trigger: 1900e18}), lane, 1);
        _execAt(entry, MARK, 10e18);

        // the take-profit starts filling: the seq is its until it is complete
        _execAt(takeProfit, 2100e18, 4e18);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SeqInProgress.selector, stopLoss.nonce));
        _execAt(stopLoss, 1900e18, 6e18);

        // complete: the seq is consumed, the stop-loss is dead
        _execAt(takeProfit, 2100e18, 6e18);
        assertEq(_positionSize(), 0);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, stopLoss.nonce, 2));
        _execAt(stopLoss, 1900e18, 6e18);
    }

    function test_executeTradeIntent_whenLaneInvalidated_shouldStopPartialGtc() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        _execAt(limit, MARK, 4e18);

        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _execAt(limit, MARK, 6e18);
        assertEq(_positionSize(), 4e18);
    }

    function test_keeperCancelNonces_whenGtcPartiallyFilled_shouldReleaseItsSeq() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        uint64 seq = limit.nonce.getSeq();
        _execAt(limit, MARK, 4e18);
        assertTrue(tradeExecutor.inProgress(alice, lane) != bytes32(0));

        _keeperCancel(alice, limit.nonce);
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, seq + 1);
        assertEq(l.filled, 0);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, limit.nonce, seq + 1));
        _execAt(limit, MARK, 6e18);
        assertEq(_positionSize(), 4e18);
    }

    function test_executeTradeIntent_whenGtcAtLastSeqCompletes_shouldCloseTheLane() public {
        _fundSub(3000e6);
        uint64 last = type(uint64).max;
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        limit = _inLane(limit, lane, last);
        _keeperCancel(alice, NonceLib.pack(lane, last - 1));

        // partial fills hold the last seq like any other
        _execAt(limit, MARK, 4e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 4e18);
        assertEq(tradeExecutor.laneOf(alice, lane).invalidFrom, 0);

        // completing it closes the lane, without a LaneInvalidated
        vm.recordLogs();
        _execAt(limit, MARK, 6e18);
        assertEq(_positionSize(), 10e18);
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.filled, 0);
        assertEq(l.invalidFrom, vm.getBlockTimestamp());
    }

    function test_executeTradeIntent_whenGtcPositionClosedElsewhere_shouldHoldLaneUntilCanceled() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory stopLoss = _stopLossLimitIntent({sizeDelta: -10e18, trigger: 1900e18, limit: 1880e18});
        uint192 lane = stopLoss.nonce.getLane();
        _execAt(stopLoss, 1900e18, 4e18);
        assertEq(_positionSize(), 6e18);

        // the trader closes the rest by hand: the stop has nothing left to reduce
        _execAt(_intent({sizeDelta: CLOSE_ALL}), 1900e18, 6e18);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 6e18, 0));
        _execAt(stopLoss, 1900e18, 6e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 4e18);

        // the lane is freed by canceling it
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _execAt(stopLoss, 1900e18, 6e18);
    }

    function test_executeTradeIntent_whenCloseAllGtcFilledPartially_shouldHoldUntilFlat() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory takeProfit = _takeProfitIntent({sizeDelta: CLOSE_ALL, trigger: 2100e18, limit: 2050e18});
        uint192 lane = takeProfit.nonce.getLane();

        _execAt(takeProfit, 2100e18, 4e18);
        assertEq(_positionSize(), 6e18);
        assertEq(tradeExecutor.inProgress(alice, lane), _digestOf(takeProfit));

        // size added later is covered too: CLOSE_ALL completes when the position is flat
        _execAt(_intent({sizeDelta: 2e18}), 2100e18, 2e18);
        PriceBundle memory tooLarge = _withFill(_bundle({mark: 2100e18, exec: 2100e18}), takeProfit, 9e18);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 9e18, 8e18));
        _execSigned(_signAs(TRADER_PK, takeProfit), tooLarge);
        _execAt(takeProfit, 2100e18, 8e18);
        assertEq(_positionSize(), 0);
        assertEq(tradeExecutor.laneOf(alice, lane).next, 1);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
    }

    // ── every fill is a full execution: price and margin are checked again ──

    function test_executeTradeIntent_whenGtcContinuationOutsideBand_shouldRevert() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        _execAt(limit, MARK, 4e18);

        vm.expectRevert(
            abi.encodeWithSelector(ITradeExecutor.PriceOutsideBand.selector, uint192(2001e18), uint192(2000e18))
        );
        _execAt(limit, 2001e18, 6e18);
        _execAt(limit, 1990e18, 6e18);
        assertEq(_positionSize(), 10e18);
    }

    function test_executeTradeIntent_whenGtcContinuationBreaksMargin_shouldRevert() public {
        // 2,000 of collateral carries exactly 10 units at 10% IMR
        _fundSub(2000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 11e18, limit: 2000e18});
        _execAt(limit, MARK, 10e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _execAt(limit, MARK, 1e18);
        assertEq(_positionSize(), 10e18);
    }

    // ── progress is kept in the intent's own units ──

    function test_executeTradeIntent_whenGtcProgressSpansSplit_shouldConvertUnits() public {
        // buy 10 signed at 1e18; a 2:1 split between fills doubles the current units
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();

        _execAt(limit, MARK, 4e18); // 4 of 10
        marketRegistry.pushSplit(MKT, 2e18); // 4 units @ 2,000 -> 8 units @ 1,000

        // 12 current units are left; 5 of them consume ceil(2.5) = 2.5 signed units
        _execAt(limit, 1000e18, 5e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 6.5e18);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 8e18, 7e18));
        _execAt(limit, 1000e18, 8e18);

        // the last 7 current units complete the signed 10 exactly
        _execAt(limit, 1000e18, 7e18);
        assertEq(_positionSize(), 20e18); // 8 + 5 + 7
        assertEq(tradeExecutor.laneOf(alice, lane).next, 1);
    }

    function test_executeTradeIntent_whenGtcRemainderIsDust_shouldComplete() public {
        // after the split 12 current units are left; filling all but one wei consumes
        // ceil((12e18 - 1) / 2) = 6 signed units, all that is left: the wei of dust is
        // unfillable and cannot hold the lane
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        _execAt(limit, MARK, 4e18);
        marketRegistry.pushSplit(MKT, 2e18);

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, true, 10e18);
        _execAt(limit, 1000e18, 12e18 - 1);
        assertEq(_positionSize(), 20e18 - 1);
        assertEq(tradeExecutor.laneOf(alice, lane).next, 1);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 0);
    }

    function test_executeTradeIntent_whenReverseSplitRoundingLeavesDust_shouldComplete() public {
        // after a 2:5 reverse split 10 signed units are 4 current units; filling all but one wei
        // records ceil((4e18 - 1) × 2.5) = 10e18 - 2 signed units, and the 2 wei left are below
        // one current unit: nothing could ever fill again, so the intent completes
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        marketRegistry.pushSplit(MKT, 0.4e18);

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, true, 10e18 - 2);
        _execAt(limit, 5000e18, 4e18 - 1);
        assertEq(_positionSize(), 4e18 - 1);
        assertEq(tradeExecutor.laneOf(alice, lane).next, 1);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 0);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
    }

    function test_executeTradeIntent_whenReverseSplitLeavesUnfillableRemainder_shouldRevert() public {
        // 3 wei signed, 2 filled; after a 4:1 reverse split the last wei is below one current unit
        _fundSub(100e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 3, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        _execAt(limit, MARK, 2);
        marketRegistry.pushSplit(MKT, 0.25e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 1, 0));
        _execAt(limit, 8000e18, 1);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 2);
    }

    function _assertLane(TradeIntent memory o, uint64 next, uint128 filled, string memory label) internal view {
        LaneState memory l = tradeExecutor.laneOf(alice, o.nonce.getLane());
        assertEq(l.next, next, label);
        assertEq(l.filled, filled, label);
    }

    // ── fill matrix ──

    /// @dev The canonical intent for two units, under the given time in force and partial flag.
    function _sized(OrderType t, bytes32 account, TimeInForce tif, bool allowPartial)
        internal
        returns (TradeIntent memory o)
    {
        o = _canonical(t, account);
        o.sizeDelta *= 2;
        o.timeInForce = tif;
        o.allowPartial = allowPartial;
    }

    function _checkWholeFill(OrderType t, TimeInForce tif, bool allowPartial) internal {
        bytes32 account = _freshBook(10e18);
        TradeIntent memory o = _sized(t, account, tif, allowPartial);
        string memory label = string.concat(_label(t, tif, allowPartial), ": whole fill");

        _assertResult(_tryExecAt(o, MARK, 2e18), 0, label);
        assertEq(_positionSizeOf(account), 10e18 + o.sizeDelta, label);
        _assertLane(o, 1, 0, label); // complete: the lane moved on
    }

    function _checkPartialFill(OrderType t, TimeInForce tif, bool allowPartial) internal {
        bytes32 account = _freshBook(10e18);
        TradeIntent memory o = _sized(t, account, tif, allowPartial);
        string memory label = string.concat(_label(t, tif, allowPartial), ": partial fill");

        if (!allowPartial) {
            _assertResult(_tryExecAt(o, MARK, 1e18), ITradeExecutor.InvalidFill.selector, label);
            assertEq(_positionSizeOf(account), 10e18, label);
            return;
        }
        _assertResult(_tryExecAt(o, MARK, 1e18), 0, label);
        assertEq(_positionSizeOf(account), 10e18 + o.sizeDelta / 2, label);
        if (tif == TimeInForce.IOC) {
            // the remainder is dropped: the lane moved on, the intent is spent
            _assertLane(o, 1, 0, label);
            _assertResult(_tryExecAt(o, MARK, 1e18), INonceLanes.NonceOutOfSequence.selector, label);
        } else {
            // the remainder is carried: the intent holds its seq with its progress
            _assertLane(o, 0, 1e18, label);
            assertEq(tradeExecutor.inProgress(alice, o.nonce.getLane()), _digestOf(o), label);
            _assertResult(_tryExecAt(o, MARK, 1e18), 0, label);
            assertEq(_positionSizeOf(account), 10e18 + o.sizeDelta, label);
            _assertLane(o, 1, 0, label);
        }
    }
}
