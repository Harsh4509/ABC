// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {rollUpdate} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry book accounting: updateBook, settleBook, applyMark and bookValue.
contract MarketRegistryBookTest is MarketRegistryTestBase {
    function test_updateBook_whenDeltasApplied_shouldTrackEachSideIndependently() public {
        uint16 id = _list();

        vm.startPrank(positionManager);
        _updateOi(id, 10e18, 0, MARK);
        _updateOi(id, -3e18, 0, MARK);
        _updateOi(id, 0, 4e18, MARK);
        _updateOi(id, 0, 2e18, MARK);
        vm.stopPrank();

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 7e18);
        assertEq(shortOi, 6e18);
    }

    function test_updateBook_whenDeltaZero_shouldBeNoOp() public {
        uint16 id = _list();

        vm.prank(positionManager);
        _updateOi(id, 0, 0, MARK);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 0);
        assertEq(shortOi, 0);
    }

    function test_updateBook_whenNotionalExactlyAtCap_shouldPass() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);

        // 10 units × $2,000 == the cap exactly: the check is strictly greater-than
        vm.prank(positionManager);
        _updateOi(id, 10e18, 0, MARK);

        (uint128 longOi,) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 10e18);
    }

    function test_updateBook_whenNotionalExceedsCap_shouldRevert() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);

        vm.startPrank(positionManager);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, 10e18 + 1, 0, MARK);

        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, 0, 10e18 + 1, MARK);
        vm.stopPrank();
    }

    function test_updateBook_whenNegativeDelta_shouldNeverCheckCap() public {
        uint16 id = _list();
        vm.prank(positionManager);
        _updateOi(id, 10e18, 0, MARK);

        // lowering the cap below current exposure never traps positions
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 1e18, 1e18);

        vm.prank(positionManager);
        _updateOi(id, -4e18, 0, MARK);
        (uint128 longOi,) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 6e18);
    }

    function test_updateBook_whenAfterForwardSplit_shouldKeepNotionalCapInvariant() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);
        vm.prank(positionManager);
        _updateOi(id, 8e18, 0, MARK); // $16,000 of $20,000

        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18); // 16 current units; post-split mark halves
        uint256 halfMark = MARK / 2;

        // deltas arrive in base units: 2 base = 4 current units at $1,000
        vm.startPrank(positionManager);
        _updateOi(id, 2e18, 0, halfMark); // +$4,000 → exactly at cap
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, 0.5e18, 0, halfMark); // +$1,000
        vm.stopPrank();
    }

    function test_updateBook_whenAfterReverseSplit_shouldKeepNotionalCapInvariant() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);
        vm.prank(positionManager);
        _updateOi(id, 8e18, 0, MARK); // $16,000 of $20,000

        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.25e18); // 4-to-1 reverse split; post-split mark quadruples
        uint256 quadMark = MARK * 4;

        // deltas arrive in base units: 2 base = 0.5 current units at $8,000
        vm.startPrank(positionManager);
        _updateOi(id, 2e18, 0, quadMark); // +$4,000 → exactly at cap
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, 2e18, 0, quadMark);
        vm.stopPrank();
    }

    function test_updateBook_whenUnevenSplitThenCapCheck_shouldFloorUnitsAndNotional() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);
        vm.prank(positionManager);
        _updateOi(id, 8e18, 0, MARK); // $16,000 of $20,000

        vm.prank(operator);
        marketRegistry.pushSplit(id, 333_333_333_333_333_333); // one third
        uint256 tripleMark = MARK * 3; // $6,000

        // 10 base × 0.333… = 3.333…3 current units, floored; × $6,000 floors to just under $20,000
        vm.startPrank(positionManager);
        _updateOi(id, 2e18, 0, tripleMark);
        // 10.001 base × 0.333… × $6,000 = $20,002
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, 0.001e18, 0, tripleMark);
        vm.stopPrank();
    }

    function test_updateBook_whenBothSidesInOneCall_shouldApplyBothAndCapTheGrowingSide() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, 20_000e18, 20_000e18);
        vm.startPrank(positionManager);
        _updateOi(id, 8e18, 9e18, MARK); // $16,000 long, $18,000 short

        // a reverse: the long side drains, the short side grows past its cap
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, id));
        _updateOi(id, -8e18, 2e18, MARK); // short $22,000

        // the same reverse within the cap
        _updateOi(id, -8e18, 1e18, MARK);
        vm.stopPrank();

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 0);
        assertEq(shortOi, 10e18);
    }

    function test_updateBook_whenDeltaPushesOiBelowZero_shouldRevert() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        _updateOi(id, 5e18, 5e18, MARK);

        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.NegativeOpenInterest.selector, id));
        _updateOi(id, -6e18, 0, MARK);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.NegativeOpenInterest.selector, id));
        _updateOi(id, 0, -6e18, MARK);

        // draining to exactly zero is fine
        _updateOi(id, -5e18, -5e18, MARK);
        vm.stopPrank();

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 0);
        assertEq(shortOi, 0);
    }

    // settleBook

    function test_settleBook_whenCallerNotPositionManager_shouldRevert() public {
        uint16 id = _list();
        vm.prank(makeAddr("rando"));
        vm.expectRevert(IMarketRegistry.NotPositionManager.selector);
        marketRegistry.settleBook(id, _delta(0, 0, 0, 0, 0));
    }

    function test_settleBook_whenMarketUnknown_shouldRevert() public {
        vm.prank(positionManager);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, 99));
        marketRegistry.settleBook(99, _delta(0, 0, 0, 0, 0));
    }

    /// A settle never adds base units: a delta that would is not a settle.
    function test_settleBook_whenDeltaAddsBase_shouldRevert() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.SettleAddsBase.selector, id));
        marketRegistry.settleBook(id, _delta(1, 0, 0, 0, 0));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.SettleAddsBase.selector, id));
        marketRegistry.settleBook(id, _delta(0, 1, 0, 0, 0));
        vm.stopPrank();
    }

    /// The accrual part of a settle moves bookValue at the live indices exactly as a touch
    /// would, with no mark applied: the stored mark, fx and timestamp stay as they were.
    function test_settleBook_whenAccrualBasisMoves_shouldMoveBookValueWithoutRefresh() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        _updateBook(id, _delta(10e18, 0, int256(10e18) * int256(MARK), 0, 0), MARK);
        _updateBook(id, _delta(0, 4e18, -int256(4e18) * int256(MARK), 0, 0), MARK);
        vm.stopPrank();
        assertEq(marketRegistry.bookValue(), 0);
        uint64 markAt = marketRegistry.stateOf(id).markAt;

        // $3 to longs and −$3 to shorts per unit: the LP owes 30 − 12 = 18
        vm.prank(operator);
        marketRegistry.pushRoll(rollUpdate(id, 3e18));
        assertEq(marketRegistry.bookValue(), -18e18 * 1e36);
        vm.warp(vm.getBlockTimestamp() + 100);

        // the long record settles: its accrual basis moves by 10 units × 3e18
        vm.prank(positionManager);
        marketRegistry.settleBook(id, _delta(0, 0, 0, int256(10e18) * 3e18, 0));
        assertEq(marketRegistry.bookValue(), 12e18 * 1e36);

        // the short record settles: 4 units × −3e18
        vm.prank(positionManager);
        marketRegistry.settleBook(id, _delta(0, 0, 0, 0, -int256(4e18) * 3e18));
        assertEq(marketRegistry.bookValue(), 0);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.markAt, markAt);
        assertEq(s.markValue, MARK * 1e18);
        assertEq(s.openInterestLong, 10e18);
        assertEq(s.openInterestShort, 4e18);
    }

    /// Split dust shed by a settle is priced at the stored mark, like every touch's price part.
    function test_settleBook_whenDustShed_shouldValueItAtTheStoredMark() public {
        uint16 id = _list();
        _setLPEquity();
        vm.prank(positionManager);
        _updateBook(id, _delta(10e18, 0, int256(10e18) * int256(MARK), 0, 0), MARK);
        _applyMark(id, 2100e18); // 10 long from 2,000 to 2,100: the LP is down 1,000
        assertEq(marketRegistry.bookValue(), -1000e18 * 1e36);

        // one wei of base units at the 2,000 entry leaves: −1 × 2,100 + 2,000 = −100 wei of PnL
        vm.prank(positionManager);
        marketRegistry.settleBook(id, _delta(-1, 0, -int256(MARK), 0, 0));
        assertEq(marketRegistry.bookValue(), -1000e18 * 1e36 + 100 * 1e36);
        assertEq(marketRegistry.stateOf(id).openInterestLong, 10e18 - 1);
    }

    function test_updateBook_whenCallerNotPositionManager_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IMarketRegistry.NotPositionManager.selector);
        _updateOi(id, 1, 0, MARK);
    }

    function test_updateBook_whenMarketUnknown_shouldRevert() public {
        vm.prank(positionManager);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        _updateOi(9, 1, 0, MARK);
    }

    function test_updateBook_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(positionManager);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        _updateOi(id, 1, 0, MARK);
    }

    // updateBook · the book sums and the book value

    function test_updateBook_whenFirstTouch_shouldApplyTheTouchMarkAndValueAtIt() public {
        uint16 id = _list();
        _dividend(id, 0.02e18, -0.04e18);
        uint64 ts = uint64(vm.getBlockTimestamp());

        // long 10 opened at 2,100 while the touch's mark is 2,000: the market was never marked,
        // so the touch stores its mark with nothing to revalue
        vm.prank(positionManager);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MarkApplied(id, MARK, 1e18, ts);
        _touch(id, _delta(10e18, 0, 10e18 * 2100e18, 10e18 * 2e16, 0), MARK, ts);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.markValue, 2000e18 * 1e18);
        assertEq(s.markAt, ts);
        assertEq(s.openInterestLong, 10e18);
        // bought 100 above the mark, snapshot at the index: the LP is 1,000 ahead
        assertEq(_bookValueWad(), 1000e18);
        _assertBookValueMatchesState();
    }

    function test_updateBook_whenTouchMarkMoves_shouldRevalueExposureBeforeTheDelta() public {
        uint16 id = _list();
        uint64 ts = uint64(vm.getBlockTimestamp());

        // Alice long 2 at 100,100 and Bob short 1 at 99,900, both touched at a mark of 100,000
        vm.startPrank(positionManager);
        _touch(id, _delta(2e18, 0, 2e18 * 100_100e18, 0, 0), 100_000e18, ts);
        _touch(id, _delta(0, 1e18, -(1e18 * 99_900e18), 0, 0), 100_000e18, ts);
        assertEq(_bookValueWad(), 300e18);

        // Alice adds 1 at 101,050 while the mark is 101,000: the net long 1 is revalued by
        // 1,000 first, then the added unit is valued 50 above the new mark
        _touch(id, _delta(1e18, 0, 1e18 * 101_050e18, 0, 0), 101_000e18, ts + 1);
        vm.stopPrank();
        assertEq(marketRegistry.stateOf(id).markValue, 101_000e18 * 1e18);
        assertEq(marketRegistry.stateOf(id).markAt, ts + 1);
        assertEq(_bookValueWad(), -650e18);
        _assertBookValueMatchesState();

        // a later push at the same mark moves nothing
        _setLPEquity();
        _applyMarkAt(id, 101_000e18, ts + 2);
        assertEq(_bookValueWad(), -650e18);
    }

    function test_updateBook_whenTouchMarkOlderThanStored_shouldValueAtTheStoredMark() public {
        uint16 id = _list();
        _setLPEquity();
        uint64 ts = uint64(vm.getBlockTimestamp());
        _applyMarkAt(id, 2000e18, ts);
        _applyMarkAt(id, 2200e18, ts + 10);

        // a touch priced from a bundle older than the stored mark leaves the mark alone
        vm.prank(positionManager);
        _touch(id, _delta(10e18, 0, 10e18 * 2200e18, 0, 0), 2000e18, ts + 5);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.markValue, 2200e18 * 1e18);
        assertEq(s.markAt, ts + 10);
        assertEq(_bookValueWad(), 0); // bought at the stored mark
        _assertBookValueMatchesState();
    }

    function test_updateBook_whenMarketEmptiedAndReopened_shouldApplyTheTouchMarkAgain() public {
        uint16 id = _list();
        uint64 ts = uint64(vm.getBlockTimestamp());

        vm.startPrank(positionManager);
        _touch(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), 2000e18, ts);
        // the close revalues the 10 by 500 and realizes the same 500 back: nothing is left behind
        _touch(id, _delta(-10e18, 0, -(10e18 * 2000e18), 0, 0), 2500e18, ts + 1);
        assertEq(marketRegistry.bookValue(), 0);
        assertEq(marketRegistry.stateOf(id).markValue, 2500e18 * 1e18);

        // nothing to revalue on an empty book: the reopen is valued at its own mark
        _touch(id, _delta(0, 4e18, -(4e18 * 1990e18), 0, 0), 2000e18, ts + 2);
        vm.stopPrank();
        assertEq(marketRegistry.stateOf(id).markValue, 2000e18 * 1e18);
        assertEq(_bookValueWad(), 40e18); // sold 10 below the mark
        _assertBookValueMatchesState();
    }

    function test_updateBook_whenMarkApplied_shouldValueDeltaAtStoredMarkAndLiveIndices() public {
        uint16 id = _list();
        _setLPEquity();
        _dividend(id, 0.02e18, -0.04e18);

        _applyMark(id, MARK); // indices 2e16 long and −4e16 short, mark 2,000 at S = 1e18
        assertEq(marketRegistry.bookValue(), 0);

        // long 10 bought at 2,100 against the stored 2,000, snapshot at the live long index:
        // the LP is 1,000 ahead on price and even on accruals
        vm.prank(positionManager);
        _updateBook(id, _delta(10e18, 0, 10e18 * 2100e18, 10e18 * 2e16, 0), MARK);
        assertEq(_bookValueWad(), 1000e18);

        // short 4 sold at 1,900 against the same mark: the LP is 400 more ahead
        vm.prank(positionManager);
        _updateBook(id, _delta(0, 4e18, -(4e18 * 1900e18), 0, -(4e18 * 4e16)), MARK);
        assertEq(_bookValueWad(), 1400e18);
        _assertBookValueMatchesState();

        // a snapshot one cent per unit behind the live index: accrued dividend the LP owes
        vm.prank(positionManager);
        _updateBook(id, _delta(1e18, 0, 1e18 * 2000e18, 1e18 * 1e16, 0), MARK);
        assertEq(_bookValueWad(), 1400e18 - 0.01e18);
        _assertBookValueMatchesState();
    }

    function test_updateBook_whenIndicesMovedSinceStoredMark_shouldValueTheDeltaAtTheLiveIndices() public {
        uint16 id = _list();
        uint64 ts = uint64(vm.getBlockTimestamp());

        // long 10 and short 4 at 2,000 with zero indices
        vm.startPrank(positionManager);
        _touch(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), MARK, ts);
        _touch(id, _delta(0, 4e18, -(4e18 * 2000e18), 0, 0), MARK, ts);
        vm.stopPrank();
        assertEq(marketRegistry.bookValue(), 0);

        // a dividend and a borrow charge land before the next touch: longs +0.02, shorts −0.04 − 0.20,
        // charged over the open interest as they land: 10 × 0.02 owed to the longs against
        // 4 × 0.24 owed by the shorts
        _dividend(id, 0.02e18, -0.04e18);
        _borrow(id, -0.0001e18, MARK);
        assertEq(_bookValueWad(), 0.96e18 - 0.2e18);

        // a unit joining with its snapshot at the live long index adds nothing
        vm.prank(positionManager);
        _touch(id, _delta(1e18, 0, 1e18 * 2000e18, 1e18 * 2e16, 0), MARK, ts + 1);
        assertEq(_bookValueWad(), 0.96e18 - 0.2e18);
        _assertBookValueMatchesState();

        // and one whose snapshot sits a cent behind it brings that cent of owed dividend along,
        // even when its bundle is older than the stored mark
        vm.prank(positionManager);
        _touch(id, _delta(1e18, 0, 1e18 * 2000e18, 1e18 * 1e16, 0), MARK, ts);
        assertEq(_bookValueWad(), 0.96e18 - 0.2e18 - 0.01e18);
        _assertBookValueMatchesState();
    }

    // applyMark

    function test_applyMark_whenCallerNotLPEquity_shouldRevert() public {
        uint16 id = _list();
        _setLPEquity();

        vm.prank(rando);
        vm.expectRevert(IMarketRegistry.NotLPEquity.selector);
        marketRegistry.applyMark(
            id, IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
    }

    function test_applyMark_whenMarketUnknownOrDelisted_shouldRevert() public {
        uint16 id = _delist();
        _setLPEquity();

        vm.startPrank(lpEquity);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.applyMark(
            9, IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.applyMark(
            id, IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
        vm.stopPrank();
    }

    function test_applyMark_whenZeroPrice_shouldRevert() public {
        uint16 id = _list();
        _setLPEquity();

        vm.prank(lpEquity);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroPrice.selector, id));
        marketRegistry.applyMark(
            id, IMarketRegistry.Mark({price: 0, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
    }

    function test_applyMark_whenOlderThanStored_shouldSkipAndReturnFalse() public {
        uint16 id = _list();
        _setLPEquity();
        uint64 ts = uint64(vm.getBlockTimestamp());
        vm.prank(positionManager);
        _touch(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), 2000e18, ts);

        vm.startPrank(lpEquity);
        assertTrue(marketRegistry.applyMark(id, IMarketRegistry.Mark({price: 2100e18, fx: 1e18, timestamp: ts + 5})));
        // the same timestamp applies again
        assertTrue(marketRegistry.applyMark(id, IMarketRegistry.Mark({price: 2100e18, fx: 1e18, timestamp: ts + 5})));
        // a bundle older than the stored mark is skipped: the mark, the timestamp and the
        // book value stay where the fresher one put them
        assertFalse(marketRegistry.applyMark(id, IMarketRegistry.Mark({price: 1000e18, fx: 1e18, timestamp: ts + 4})));
        vm.stopPrank();

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.markValue, 2100e18 * 1e18);
        assertEq(s.markAt, ts + 5);
        assertEq(_bookValueWad(), -1000e18);
    }

    function test_applyMark_whenEmptyBook_shouldStoreMarkAndLeaveBookValueUnchanged() public {
        uint16 id = _list();
        _setLPEquity();
        uint64 ts = uint64(vm.getBlockTimestamp());

        vm.prank(lpEquity);
        vm.recordLogs();
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MarkApplied(id, MARK, 1e18, ts);
        assertTrue(marketRegistry.applyMark(id, IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: ts})));
        int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
        assertEq(values.length, 1, "an unmoved book value is still reported");
        assertEq(values[0], 0);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.markValue, 2000e18 * 1e18);
        assertEq(s.markAt, ts);
        assertEq(marketRegistry.bookValue(), 0);
    }

    function test_applyMark_whenMarkMoves_shouldRevalueNetExposure() public {
        uint16 id = _list();
        _setLPEquity();
        vm.startPrank(positionManager);
        _updateBook(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), MARK);
        _updateBook(id, _delta(0, 4e18, -(4e18 * 2000e18), 0, 0), MARK);
        vm.stopPrank();
        assertEq(marketRegistry.bookValue(), 0);

        // the traders are net long 6: a 200 rise costs the LP 1,200
        _applyMark(id, 2200e18);
        assertEq(_bookValueWad(), -1200e18);
        // and a 300 drop from there puts it 600 ahead of the entries
        _applyMark(id, 1900e18);
        assertEq(_bookValueWad(), 600e18);
        _assertBookValueMatchesState();
    }

    function test_applyMark_whenIndicesMovedSinceStoredMark_shouldRevalueThePriceTermOnly() public {
        uint16 id = _list();
        _setLPEquity();
        _openTenLongFourShort(id);

        // the entries charge the open interest as they land: 10 × 0.02 owed to the longs
        // against 4 × 0.24 owed by the shorts
        _dividend(id, 0.02e18, -0.04e18);
        _borrow(id, -0.0001e18, MARK);
        assertEq(_bookValueWad(), -0.2e18 + 0.96e18);

        // the same mark again moves nothing
        _applyMark(id, MARK);
        assertEq(_bookValueWad(), -0.2e18 + 0.96e18);

        // net long 6 × a 200 rise costs 1,200 on top
        _applyMark(id, 2200e18);
        assertEq(_bookValueWad(), -1200e18 - 0.2e18 + 0.96e18);
        _assertBookValueMatchesState();
    }

    function test_applyMark_whenOlderThanStoredAfterPush_shouldSkipWithTheEntryAlreadyInTheBook() public {
        uint16 id = _list();
        _setLPEquity();
        _openTenLongFourShort(id);
        uint64 ts = uint64(vm.getBlockTimestamp());

        // a dividend lands after the stored mark of ts
        _dividend(id, 0.02e18, -0.04e18);
        assertEq(_bookValueWad(), -0.04e18);

        // a stale bundle is skipped and the book keeps the dividend
        vm.prank(lpEquity);
        assertFalse(marketRegistry.applyMark(id, IMarketRegistry.Mark({price: 2200e18, fx: 1e18, timestamp: ts - 1})));
        assertEq(_bookValueWad(), -0.04e18);
        _assertBookValueMatchesState();
    }

    function test_applyMark_whenSplitBetweenMarks_shouldLeaveBookValueUnchanged() public {
        uint16 id = _list();
        _setLPEquity();
        vm.prank(positionManager);
        _updateBook(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), MARK);

        // 2-for-1: the same mark reads 1,000 at the new scale and values the same
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);
        _applyMark(id, 1000e18);
        assertEq(marketRegistry.stateOf(id).markValue, 1000e18 * 2e18);
        assertEq(marketRegistry.bookValue(), 0);

        // 10 base units are 20 units now: a 100 rise at the new scale costs 2,000
        _applyMark(id, 1100e18);
        assertEq(_bookValueWad(), -2000e18);
        _assertBookValueMatchesState();
    }

    /// The book value is a running total; the footprints the touches carried in are the ground
    /// truth. Every touch, mark and accrual update keeps the two equal, and an emptied book is
    /// worth nothing.
    function testFuzz_bookValue_whenTouchesMarksAndAccrualsInterleave_shouldEqualStoredTerms(uint256 seed) public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, type(uint128).max, type(uint128).max);
        _setLPEquity();

        for (uint256 i; i < 12; ++i) {
            _randomBookStep(id, uint256(keccak256(abi.encode(seed, i))));
            _assertBookValueMatchesState();
        }

        // draining the book leaves no value behind
        IMarketRegistry.MarketState memory last = marketRegistry.stateOf(id);
        Sums memory held = _sums[id];
        vm.prank(positionManager);
        _updateBook(
            id,
            _delta(
                -int256(uint256(last.openInterestLong)),
                -int256(uint256(last.openInterestShort)),
                -held.costBasis,
                -held.accrualLong,
                -held.accrualShort
            ),
            MARK
        );
        assertEq(marketRegistry.bookValue(), 0);
    }

    // book value events · one BookValueUpdated per touch, mark and accrual batch

    function test_updateBook_whenTouched_shouldEmitTheBookValueAfterTheDelta() public {
        uint16 id = _list();
        uint64 ts = uint64(vm.getBlockTimestamp());

        // long 10 opened at 2,100 at a mark of 2,000: the mark lands on an empty book, then the
        // delta puts the LP 1,000 ahead
        vm.prank(positionManager);
        vm.expectEmit(true, false, false, true, address(marketRegistry));
        emit IMarketRegistry.MarkApplied(id, MARK, 1e18, ts);
        vm.expectEmit(address(marketRegistry));
        emit IMarketRegistry.BookValueUpdated(1000e18 * 1e36);
        _touch(id, _delta(10e18, 0, 10e18 * 2100e18, 0, 0), MARK, ts);
    }

    function test_updateBook_whenMarkAndDeltaBothMove_shouldEmitTheBookValueOnce() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // net long 6 repriced 2,000 → 2,100 and a new long 1 bought 50 above the mark: the
        // mark and the delta both move the book value, reported once with the total
        int256 before = marketRegistry.bookValue();
        vm.recordLogs();
        vm.prank(positionManager);
        _touch(id, _delta(1e18, 0, 1e18 * 2150e18, 0, 0), 2100e18, uint64(vm.getBlockTimestamp()) + 1);

        int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
        assertEq(values.length, 1);
        assertEq(values[0], marketRegistry.bookValue());
        assertEq(values[0] - before, (-600e18 + 50e18) * 1e36);
    }

    function test_applyMark_whenNetExposureRepriced_shouldEmitTheBookValue() public {
        uint16 id = _list();
        _setLPEquity();
        _openTenLongFourShort(id);
        int256 before = marketRegistry.bookValue();

        // net long 6 repriced 2,000 → 2,100: the LP is 600 behind
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectEmit(address(marketRegistry));
        emit IMarketRegistry.BookValueUpdated(before - 600e18 * 1e36);
        _applyMark(id, 2100e18);
    }

    function test_applyMark_whenStale_shouldStillEmitTheBookValue() public {
        uint16 id = _list();
        _setLPEquity();
        _openTenLongFourShort(id);

        vm.recordLogs();
        vm.prank(lpEquity);
        bool applied = marketRegistry.applyMark(
            id, IMarketRegistry.Mark({price: 2100e18, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp()) - 1})
        );
        assertFalse(applied);
        int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
        assertEq(values.length, 1);
        assertEq(values[0], marketRegistry.bookValue());
    }

    function test_settleBook_whenAccrualBasisMoves_shouldEmitTheBookValue() public {
        uint16 id = _list();
        _openTenLongFourShort(id);
        _roll(id, 3e18); // the LP owes 30 − 12 = 18

        // the long record settles its 30: the LP is 12 ahead of the unsettled shorts
        vm.prank(positionManager);
        vm.expectEmit(address(marketRegistry));
        emit IMarketRegistry.BookValueUpdated(12e18 * 1e36);
        marketRegistry.settleBook(id, _delta(0, 0, 0, int256(10e18) * 3e18, 0));
    }

    function test_pushRoll_whenBatchMovesTheBook_shouldEmitTheBookValueOnce() public {
        uint16 a = _list();
        uint16 b = _list();
        _openTenLongFourShort(a);
        _openTenLongFourShort(b);
        IMarketRegistry.RollUpdate[] memory updates = new IMarketRegistry.RollUpdate[](2);
        updates[0] = IMarketRegistry.RollUpdate(a, 3e18);
        updates[1] = IMarketRegistry.RollUpdate(b, 3e18);

        vm.recordLogs();
        vm.prank(operator);
        marketRegistry.pushRoll(updates);

        // the LP owes 18 on each market, reported once for the batch
        int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
        assertEq(values.length, 1);
        assertEq(values[0], -36e18 * 1e36);
        assertEq(marketRegistry.bookValue(), -36e18 * 1e36);
    }

    function test_pushRoll_whenNoOpenInterest_shouldStillEmitTheBookValue() public {
        uint16 id = _list();
        vm.recordLogs();
        _roll(id, 3e18);
        int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
        assertEq(values.length, 1);
        assertEq(values[0], 0);
        assertEq(marketRegistry.bookValue(), 0);
    }

    /// Every touch, mark and accrual batch emits exactly one BookValueUpdated carrying the book
    /// value after it; a split or a warp emits none.
    function testFuzz_bookEvents_whenTouchesMarksAndAccrualsInterleave_shouldCarryTheBookValue(uint256 seed) public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(id, type(uint128).max, type(uint128).max);
        _setLPEquity();

        vm.recordLogs();
        for (uint256 i; i < 12; ++i) {
            int256 before = marketRegistry.bookValue();
            _randomBookStep(id, uint256(keccak256(abi.encode(seed, i))));
            int256[] memory values = _bookValueUpdates(vm.getRecordedLogs());
            int256 current = marketRegistry.bookValue();
            assertLe(values.length, 1, "at most one event per call");
            if (current != before) assertEq(values.length, 1, "book value moved without an event");
            if (values.length == 1) assertEq(values[0], current);
        }
    }

    /// @dev One random step that can move the book: a touch at some entry and mark, a warp
    ///      and a mark, or an accrual step.
    function _randomBookStep(uint16 id, uint256 r) internal {
        uint256 a = uint256(keccak256(abi.encode(r, 1)));
        uint256 b = uint256(keccak256(abi.encode(r, 2)));
        uint256 kind = r % 3;
        if (kind == 0) {
            // a position joins at some entry and mark, snapshotted near the index of its side
            IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
            int256 base = int256(bound(a, 1, 1000e18));
            int256 entry = int256(bound(b, 1e18, 10_000e18));
            bool isLong = r & 8 == 0;
            int256 snap =
                (isLong ? s.accLong : s.accShort) + bound(int256(uint256(keccak256(abi.encode(r, 3)))), -1e18, 1e18);
            uint256 mark = bound(uint256(keccak256(abi.encode(r, 4))), 1e18, 10_000e18);
            vm.prank(positionManager);
            _touch(
                id,
                isLong
                    ? _delta(base, 0, base * entry, base * snap, 0)
                    : _delta(0, base, -(base * entry), 0, base * snap),
                mark,
                uint64(vm.getBlockTimestamp())
            );
        } else if (kind == 1) {
            vm.warp(vm.getBlockTimestamp() + bound(a, 0, 1 days));
            _applyMark(id, bound(b, 1e18, 10_000e18));
        } else {
            _randomAccrualStep(id, r);
        }
    }

    /// @dev The values of the registry's BookValueUpdated events, in log order.
    function _bookValueUpdates(Vm.Log[] memory logs) internal view returns (int256[] memory values) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isBookValueUpdate(logs[i])) ++n;
        }
        values = new int256[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (_isBookValueUpdate(logs[i])) values[n++] = abi.decode(logs[i].data, (int256));
        }
    }

    function _isBookValueUpdate(Vm.Log memory log) internal view returns (bool) {
        return log.emitter == address(marketRegistry) && log.topics[0] == IMarketRegistry.BookValueUpdated.selector;
    }

    function _setLPEquity() internal {
        vm.prank(owner);
        marketRegistry.setLPEquity(lpEquity);
    }

    function _applyMark(uint16 id, uint256 mark) internal {
        _applyMarkAt(id, mark, uint64(vm.getBlockTimestamp()));
    }

    function _applyMarkAt(uint16 id, uint256 mark, uint64 ts) internal {
        vm.prank(lpEquity);
        marketRegistry.applyMark(id, IMarketRegistry.Mark({price: mark, fx: 1e18, timestamp: ts}));
    }
}
