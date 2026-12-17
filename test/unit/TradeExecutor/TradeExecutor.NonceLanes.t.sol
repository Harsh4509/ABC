// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {INonceLanes, NonceCancel} from "src/interfaces/INonceLanes.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {FundingIntent, ITradeExecutor, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice TradeExecutor nonce lanes: in-order execution, invalidateLane, keeperCancelNonces
///         and the cancel delay.
contract TradeExecutorNonceLanesTest is TradeExecutorTestBase {
    using NonceLib for uint256;

    // ── lanes: _verifySequence ──

    function test_executeTradeIntent_whenNonceReplayed_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        uint192 lane = si.intent.nonce.getLane();
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(tradeExecutor.nextSeq(alice, lane), 1);
        assertEq(tradeExecutor.laneOf(alice, lane).next, 1);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, si.intent.nonce, 1));
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenSeqAheadOfLane_shouldRevert() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        _inLane(o, o.nonce.getLane(), 1);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, 0));
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenLaneExecutedInOrder_shouldAdvanceOnlyThatLane() public {
        TradeIntent memory first = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        SignedTradeIntent memory firstSigned = _signAs(TRADER_PK, first);
        uint192 lane = first.nonce.getLane();
        TradeIntent memory second = _inLane(_fundedIntent({sizeDelta: 1e18, collateral: 500e6}), lane, 1);
        SignedTradeIntent memory secondSigned = _signAs(TRADER_PK, second);

        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, second.nonce, 0));
        _exec(secondSigned, b, 1e18);

        _exec(firstSigned, b, 1e18);
        _exec(secondSigned, b, 1e18);
        assertEq(tradeExecutor.nextSeq(alice, lane), 2);
        assertEq(_positionSize(), 2e18);
    }

    function test_executeTradeIntent_whenBracketSharesSeq_shouldGateOnEntryAndFillOnlyOneLeg() public {
        TradeIntent memory entry = _fundedIntent({sizeDelta: 10e18, collateral: 3000e6});
        uint192 lane = entry.nonce.getLane();
        TradeIntent memory tp =
            _inLane(_takeProfitIntent({sizeDelta: -10e18, trigger: 2150e18, limit: 2150e18}), lane, 1);
        TradeIntent memory sl = _inLane(_stopLossIntent({sizeDelta: -10e18, trigger: 1950e18}), lane, 1);
        SignedTradeIntent memory tpSigned = _signAs(TRADER_PK, tp);
        SignedTradeIntent memory slSigned = _signAs(TRADER_PK, sl);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, tp.nonce, 0));
        _exec(tpSigned, _bundle({mark: 2200e18, exec: 2200e18}), 10e18);

        _exec(_signAs(TRADER_PK, entry), _bundle({mark: MARK, exec: MARK}), 10e18);
        _exec(tpSigned, _bundle({mark: 2200e18, exec: 2200e18}), 10e18);
        assertEq(_positionSize(), 0);

        // only one of the two can be executed because they share the same seq in that lane
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, sl.nonce, 2));
        _exec(slSigned, _bundle({mark: 1900e18, exec: 1900e18}), 10e18);
    }

    function test_executeTradeIntent_whenCancelPending_shouldKeepExecutingInOrder() public {
        TradeIntent memory first = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = first.nonce.getLane();
        TradeIntent memory second = _inLane(_intent({sizeDelta: 1e18}), lane, 1);
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);

        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY - 1);
        _exec(_signAs(TRADER_PK, first), _bundle({mark: MARK, exec: MARK}), 1e18);
        _exec(_signAs(TRADER_PK, second), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 2e18);

        // execution never clears the cancel
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 2);
        assertEq(l.invalidFrom, vm.getBlockTimestamp() + 1);
    }

    function test_executeTradeIntent_whenLaneInvalidated_shouldRevertForEverySeq() public {
        TradeIntent memory first = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = first.nonce.getLane();
        TradeIntent memory second = _inLane(_intent({sizeDelta: 1e18}), lane, 1);
        _exec(_signAs(TRADER_PK, first), _bundle({mark: MARK, exec: MARK}), 1e18);
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);

        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(_signAs(TRADER_PK, second), _bundle({mark: MARK, exec: MARK}), 1e18);

        // a later seq of the same lane is dead too
        TradeIntent memory later = _inLane(_intent({sizeDelta: 1e18}), lane, 5);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(_signAs(TRADER_PK, later), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(tradeExecutor.nextSeq(alice, lane), 1);
    }

    function test_invalidateLane_whenCalled_shouldScheduleCancel() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + CANCEL_DELAY);
        vm.expectEmit(true, true, true, true);
        emit INonceLanes.LaneInvalidated(alice, 42, deadline);
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);

        LaneState memory l = tradeExecutor.laneOf(alice, 42);
        assertEq(l.next, 0);
        assertEq(l.invalidFrom, deadline);
    }

    function test_invalidateLane_whenAlreadyInvalidated_shouldRevert() public {
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);
        uint64 deadline = tradeExecutor.laneOf(alice, 42).invalidFrom;

        // pending: the deadline cannot be pushed back
        vm.warp(deadline - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneAlreadyInvalidated.selector, 42));
        tradeExecutor.invalidateLane(42);

        // effective: the lane is dead for good
        vm.warp(deadline);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneAlreadyInvalidated.selector, 42));
        tradeExecutor.invalidateLane(42);
        assertEq(tradeExecutor.laneOf(alice, 42).invalidFrom, deadline);
    }

    function test_invalidateLane_whenOtherLane_shouldNotAffectIt() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        vm.prank(alice);
        tradeExecutor.invalidateLane(o.nonce.getLane() + 1);

        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_invalidateLane_whenCalledByDelegate_shouldCancelOnlyTheDelegatesLane() public {
        address delegate = vm.addr(DELEGATE_PK);
        _grant(MAIN, true);
        TradeIntent memory o = _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0});
        uint192 lane = o.nonce.getLane();
        SignedTradeIntent memory si = _signAs(DELEGATE_PK, o);
        vm.prank(delegate);
        tradeExecutor.invalidateLane(lane);
        assertEq(tradeExecutor.laneOf(delegate, lane).invalidFrom, vm.getBlockTimestamp() + CANCEL_DELAY);
        assertEq(tradeExecutor.laneOf(alice, lane).invalidFrom, 0);

        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(si, b, 1e18);

        // the master's own intent under the same nonce is unaffected
        TradeIntent memory mine = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        mine.nonce = o.nonce;
        _exec(_signAs(TRADER_PK, mine), b, 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_keeperCancelNonces_whenCallerNotKeeper_shouldRevert() public {
        NonceCancel[] memory cancels = new NonceCancel[](1);
        cancels[0] = NonceCancel(alice, NonceLib.pack(42, 0));
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        tradeExecutor.keeperCancelNonces(cancels);
    }

    function test_keeperCancelNonces_whenDoorHalted_shouldRevert() public {
        tradeExecutor.halt();
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        tradeExecutor.keeperCancelNonces(new NonceCancel[](0));
    }

    function test_keeperCancelNonces_whenNextSeq_shouldCancelItAndKeepTheLaneLive() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        uint64 seq = o.nonce.getSeq();

        vm.expectEmit(true, true, true, true);
        emit INonceLanes.NoncesCanceled(alice, lane, seq);
        _keeperCancel(alice, o.nonce);

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, seq + 1);
        assertEq(l.invalidFrom, 0);
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, seq + 1));
        _exec(_signAs(TRADER_PK, o), b, 1e18);

        // the lane's next seq executes as usual
        _exec(_signAs(TRADER_PK, _inLane(_intent({sizeDelta: 1e18}), lane, seq + 1)), b, 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_keeperCancelNonces_whenSeqAhead_shouldCancelEveryEarlierSeq() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        TradeIntent memory earlier = _inLane(_intent({sizeDelta: 1e18}), lane, 2);
        TradeIntent memory later = _inLane(_intent({sizeDelta: 1e18}), lane, 4);

        _keeperCancel(alice, NonceLib.pack(lane, 3));
        assertEq(tradeExecutor.nextSeq(alice, lane), 4);

        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, 4));
        _exec(_signAs(TRADER_PK, o), b, 1e18);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, earlier.nonce, 4));
        _exec(_signAs(TRADER_PK, earlier), b, 1e18);
        _exec(_signAs(TRADER_PK, later), b, 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_keeperCancelNonces_whenSeqAlreadyPassed_shouldSkipWithoutEmitting() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
        _keeperCancel(alice, NonceLib.pack(lane, 3));

        // the executed nonce, a canceled one and a repeat all leave the lane as it is
        NonceCancel[] memory cancels = new NonceCancel[](3);
        cancels[0] = NonceCancel(alice, o.nonce);
        cancels[1] = NonceCancel(alice, NonceLib.pack(lane, 2));
        cancels[2] = NonceCancel(alice, NonceLib.pack(lane, 3));
        vm.recordLogs();
        vm.prank(keeper);
        tradeExecutor.keeperCancelNonces(cancels);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(tradeExecutor.nextSeq(alice, lane), 4);
    }

    function test_keeperCancelNonces_whenBatched_shouldCancelEachSignersLaneIndependently() public {
        address bob = makeAddr("bob");
        NonceCancel[] memory cancels = new NonceCancel[](4);
        cancels[0] = NonceCancel(alice, NonceLib.pack(1, 0));
        cancels[1] = NonceCancel(alice, NonceLib.pack(2, 5));
        cancels[2] = NonceCancel(bob, NonceLib.pack(1, 2));
        cancels[3] = NonceCancel(alice, NonceLib.pack(1, 0)); // a repeat in the same batch

        vm.expectEmit(true, true, true, true);
        emit INonceLanes.NoncesCanceled(alice, 1, 0);
        vm.expectEmit(true, true, true, true);
        emit INonceLanes.NoncesCanceled(alice, 2, 5);
        vm.expectEmit(true, true, true, true);
        emit INonceLanes.NoncesCanceled(bob, 1, 2);
        vm.recordLogs();
        vm.prank(keeper);
        tradeExecutor.keeperCancelNonces(cancels);
        assertEq(vm.getRecordedLogs().length, 3);

        assertEq(tradeExecutor.nextSeq(alice, 1), 1);
        assertEq(tradeExecutor.nextSeq(alice, 2), 6);
        assertEq(tradeExecutor.nextSeq(bob, 1), 3);
        assertEq(tradeExecutor.nextSeq(bob, 2), 0);
    }

    function test_keeperCancelNonces_whenLaneCanceled_shouldSkipWithoutEmitting() public {
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);

        vm.recordLogs();
        _keeperCancel(alice, NonceLib.pack(42, 3));
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(tradeExecutor.nextSeq(alice, 42), 0);
    }

    function test_keeperCancelNonces_whenLaneCancelPending_shouldAdvanceAndKeepTheCancel() public {
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);
        uint64 deadline = tradeExecutor.laneOf(alice, 42).invalidFrom;

        _keeperCancel(alice, NonceLib.pack(42, 3));
        LaneState memory l = tradeExecutor.laneOf(alice, 42);
        assertEq(l.next, 4);
        assertEq(l.invalidFrom, deadline);
    }

    function test_keeperCancelNonces_whenLastSeq_shouldCloseTheLane() public {
        uint192 lane = 42;
        uint64 last = type(uint64).max;
        uint64 nowTs = uint64(vm.getBlockTimestamp());

        vm.expectEmit(true, true, true, true);
        emit INonceLanes.NoncesCanceled(alice, lane, last);
        vm.recordLogs();
        _keeperCancel(alice, NonceLib.pack(lane, last));
        assertEq(vm.getRecordedLogs().length, 1); // NoncesCanceled only: no LaneInvalidated

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.invalidFrom, nowTs);
        assertEq(l.next, 0);

        // a repeat later leaves the close where it is
        vm.warp(vm.getBlockTimestamp() + 100);
        vm.recordLogs();
        _keeperCancel(alice, NonceLib.pack(lane, last));
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(tradeExecutor.laneOf(alice, lane).invalidFrom, nowTs);

        TradeIntent memory o = _inLane(_fundedIntent({sizeDelta: 1e18, collateral: 500e6}), lane, 0);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_keeperCancelNonces_whenLastSeqAndCancelPending_shouldBringTheCancelForward() public {
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);

        _keeperCancel(alice, NonceLib.pack(42, type(uint64).max));
        assertEq(tradeExecutor.laneOf(alice, 42).invalidFrom, vm.getBlockTimestamp());
    }

    function test_executeTradeIntent_whenLastSeqCompletes_shouldCloseTheLane() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        uint64 last = type(uint64).max;
        _keeperCancel(alice, NonceLib.pack(lane, last - 1));
        assertEq(tradeExecutor.nextSeq(alice, lane), last);

        vm.recordLogs();
        _exec(_signAs(TRADER_PK, _inLane(o, lane, last)), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertFalse(_emitted(vm.getRecordedLogs(), INonceLanes.LaneInvalidated.selector));
        assertEq(_positionSize(), 1e18);

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, last);
        assertEq(l.invalidFrom, vm.getBlockTimestamp());
        assertEq(l.filled, 0);
    }

    function test_keeperCancelNonces_whenLastSeqClosesTheLane_shouldKeepItClosedForGood() public {
        uint192 lane = 42;
        _keeperCancel(alice, NonceLib.pack(lane, 3));
        _keeperCancel(alice, NonceLib.pack(lane, type(uint64).max));

        _assertLaneClosedForGood(lane); // in the block it closed
        vm.warp(vm.getBlockTimestamp() + 365 days);
        _assertLaneClosedForGood(lane); // and any time later
    }

    function test_executeTradeIntent_whenLastSeqClosesTheLane_shouldKeepItClosedForGood() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        _keeperCancel(alice, NonceLib.pack(lane, type(uint64).max - 1));
        _exec(_signAs(TRADER_PK, _inLane(o, lane, type(uint64).max)), _bundle({mark: MARK, exec: MARK}), 1e18);

        _assertLaneClosedForGood(lane);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        _assertLaneClosedForGood(lane);
    }

    function testFuzz_keeperCancelNonces_whenLaneClosed_shouldNeverChangeIt(uint64 seqBefore, uint64 seq, uint32 dt)
        public
    {
        uint192 lane = 42;
        _keeperCancel(alice, NonceLib.pack(lane, seqBefore));
        _keeperCancel(alice, NonceLib.pack(lane, type(uint64).max));
        LaneState memory closed = tradeExecutor.laneOf(alice, lane);

        vm.warp(vm.getBlockTimestamp() + dt);
        vm.recordLogs();
        _keeperCancel(alice, NonceLib.pack(lane, seq));
        assertEq(vm.getRecordedLogs().length, 0);
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, closed.next);
        assertEq(l.invalidFrom, closed.invalidFrom);
        assertEq(l.filled, closed.filled);
    }

    function test_setCancelDelay_whenChanged_shouldGovernNewCancels() public {
        vm.prank(alice);
        tradeExecutor.invalidateLane(7);
        uint64 deadline = tradeExecutor.laneOf(alice, 7).invalidFrom;

        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.CancelDelaySet(0);
        tradeExecutor.setCancelDelay(0);
        assertEq(tradeExecutor.laneOf(alice, 7).invalidFrom, deadline);

        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        uint192 lane = o.nonce.getLane();
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        assertEq(tradeExecutor.laneOf(alice, lane).invalidFrom, vm.getBlockTimestamp());
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    /// @dev Tries every way to touch alice's closed `lane` (keeper cancels behind, at and ahead
    ///      of next and at the last seq, the signer's own cancel, trade and funding intents at
    ///      next and the last seq) and checks none of them executes, emits or changes the lane.
    function _assertLaneClosedForGood(uint192 lane) internal {
        LaneState memory closed = tradeExecutor.laneOf(alice, lane);
        assertTrue(closed.invalidFrom != 0 && closed.invalidFrom <= vm.getBlockTimestamp());
        uint64 last = type(uint64).max;

        NonceCancel[] memory cancels = new NonceCancel[](4);
        cancels[0] = NonceCancel(alice, NonceLib.pack(lane, 0));
        cancels[1] = NonceCancel(alice, NonceLib.pack(lane, closed.next));
        cancels[2] = NonceCancel(alice, NonceLib.pack(lane, last - 1));
        cancels[3] = NonceCancel(alice, NonceLib.pack(lane, last));
        vm.recordLogs();
        vm.prank(keeper);
        tradeExecutor.keeperCancelNonces(cancels);
        assertEq(vm.getRecordedLogs().length, 0);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneAlreadyInvalidated.selector, lane));
        tradeExecutor.invalidateLane(lane);

        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        TradeIntent memory t = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        FundingIntent memory f = _fundingIntent(100e6);
        uint64[2] memory seqs = [closed.next, last];
        for (uint256 i; i < seqs.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
            _exec(_signAs(TRADER_PK, _inLane(t, lane, seqs[i])), b, 1e18);
            f.nonce = NonceLib.pack(lane, seqs[i]);
            vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
            _execFunding(_signFundingAs(TRADER_PK, f), _bundle({mark: MARK, exec: 0}));
        }

        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, closed.next);
        assertEq(l.invalidFrom, closed.invalidFrom);
        assertEq(l.filled, closed.filled);
        assertEq(tradeExecutor.inProgress(alice, lane), bytes32(0));
    }
}
