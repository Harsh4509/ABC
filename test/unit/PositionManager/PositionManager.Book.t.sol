// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice PositionManager book consistency: base units and the registry book stay equal to the
///         records across splits, accruals, marks and touches.
contract PositionManagerBookTest is PositionManagerTestBase {
    // applyDelta · splits

    function testFuzz_applyDelta_whenSplitSequenceRuns_shouldKeepBaseUnitsInvariant(uint256 seed) public {
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);

        _open(ALICE_SUB_1, MKT, 10e18, 2340e18);
        uint256[4] memory ratios = [uint256(0.5e18), 1e18, 2e18, 4e18];

        for (uint256 i; i < 4; ++i) {
            uint256 ratio = ratios[(seed >> (i * 8)) % 4];
            vm.prank(operator);
            marketRegistry.pushSplit(MKT, ratio);
            vm.warp(vm.getBlockTimestamp() + 100);
            // settle via a size-neutral reduce-then-increase at the current entry
            (, uint256 entryNow) = positionManager.splitAdjustedPosition(ALICE_SUB_1, MKT);
            _delta(ALICE_SUB_1, MKT, -0.1e18, entryNow, MARK);
            _delta(ALICE_SUB_1, MKT, 0.1e18, entryNow, MARK);

            (IPositionManager.Position memory pos,) = positionManager.positionOf(ALICE_SUB_1, MKT);
            assertEq(uint256(int256(pos.size)) * 1e18 / pos.splitFactorSnapshot, 10e18); // baseUnits invariant
            assertEq(uint256(int256(pos.size)) * pos.entryPrice, uint256(10e18) * 2340e18); // notional invariant
        }
    }

    /// Uneven ratios round each record's catch-up on its own. The registry never rounds a sum:
    /// a split moves nothing, and every touch pushes exactly the change of its record's
    /// footprint, so the book equals what the live records hold after every step.
    function testFuzz_applyDelta_whenUnevenSplitSequenceRuns_shouldKeepBookEqualToRecords(uint256 seed) public {
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);

        bytes32[3] memory accts = [ALICE_SUB_1, BOB_SUB_1, ALICE_SUB_2];
        _open(ALICE_SUB_1, MKT, 1.5e18, 2340e18);
        _open(BOB_SUB_1, MKT, -0.7e18, 2340e18);
        _open(ALICE_SUB_2, MKT, 3e18 + 1, 2340e18);
        uint256[4] memory ratios = [uint256(333_333_333_333_333_333), 3e18, 0.7e18, 1.5e18];

        for (uint256 i; i < 4; ++i) {
            vm.prank(operator);
            marketRegistry.pushSplit(MKT, ratios[(seed >> (i * 8)) % 4]);
            vm.warp(vm.getBlockTimestamp() + 100);
            _assertBookEqualsRecords(accts); // untouched records and the sums agree: nothing moved

            // one record catches up through a size-neutral reduce-then-increase at its entry
            bytes32 acct = accts[(seed >> (i * 8 + 4)) % 3];
            (int256 sizeNow, uint256 entryNow) = positionManager.splitAdjustedPosition(acct, MKT);
            int256 nudge = sizeNow > 0 ? -int256(1e15) : int256(1e15);
            _delta(acct, MKT, nudge, entryNow, MARK);
            _delta(acct, MKT, -nudge, entryNow, MARK);
            _assertBookEqualsRecords(accts); // the catch-up's rounding reached the sum through the delta
        }

        // closing everything drains the sums to exactly zero
        for (uint256 i; i < 3; ++i) {
            _closeAtMark(accts[i], MKT, MARK);
        }
        _assertBookEqualsRecords(accts);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 0);
        assertEq(marketRegistry.bookValue(), 0);
    }

    /// Pushes move the indices between touches, so records snapshot at different levels and
    /// marks are stored at different scales; the book still equals the records after every
    /// touch, whichever door it came through.
    function testFuzz_applyDelta_whenAccrualsMarksAndTouchesInterleave_shouldKeepBookEqualToRecords(uint256 seed)
        public
    {
        vm.startPrank(owner);
        marketRegistry.setLPEquity(address(this));
        vm.stopPrank();
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);

        bytes32[3] memory accts = [ALICE_SUB_1, BOB_SUB_1, ALICE_SUB_2];
        int256[3] memory sizes = [int256(1.5e18), -0.7e18, 3e18 + 1];
        for (uint256 i; i < 3; ++i) {
            _open(accts[i], MKT, sizes[i], 2340e18);
        }

        for (uint256 i; i < 10; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 kind = r % 4;
            if (kind == 0) {
                _randomAccrualStep(MKT, r);
            } else if (kind == 1) {
                marketRegistry.applyMark(
                    MKT,
                    IMarketRegistry.Mark({
                        price: bound(r >> 8, 1e18, 10_000e18), fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())
                    })
                );
            } else {
                // a touch: a reduce at the record's own entry, or a close and a fresh open
                bytes32 acct = accts[(r >> 8) % 3];
                (int256 sizeNow, uint256 entryNow) = positionManager.splitAdjustedPosition(acct, MKT);
                if (kind == 2 && sizeNow != 0) {
                    int256 nudge = sizeNow > 0 ? -int256(1e15) : int256(1e15);
                    _delta(acct, MKT, nudge, entryNow, MARK);
                    _delta(acct, MKT, -nudge, entryNow, MARK);
                } else {
                    if (sizeNow != 0) _closeAtMark(acct, MKT, MARK);
                    _open(acct, MKT, sizes[(r >> 8) % 3], bound(r >> 16, 1e18, 10_000e18));
                }
            }
            _assertBookEqualsRecords(accts);
        }
    }

    function test_applyDelta_whenTouched_shouldApplyThePinnedMarkAndTimestamp() public {
        // the first open marks the market at the touch's mark and the bundle timestamp
        _open(ALICE_SUB_1, MKT, 10e18, 2100e18);
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(MKT);
        assertEq(s.markValue, 2100e18 * 1e18);
        assertEq(s.markAt, vm.getBlockTimestamp());
        assertEq(marketRegistry.bookValue(), 0); // opened at the mark

        // a later touch at another mark revalues the exposure first, 10 × 100 against the
        // LP, then the unit closed at the mark realizes its 100 back: 9 × 100 stay
        vm.warp(vm.getBlockTimestamp() + 10);
        _delta(ALICE_SUB_1, MKT, -1e18, 2200e18, 2200e18);
        s = marketRegistry.stateOf(MKT);
        assertEq(s.markValue, 2200e18 * 1e18);
        assertEq(s.markAt, vm.getBlockTimestamp());
        assertEq(marketRegistry.bookValue(), -int256(9e18 * 100e18) * 1e18);
        assertEq(marketRegistry.stateOf(MKT2).markValue, MARK * 1e18); // an untouched market keeps its mark
    }

    function test_applyDelta_whenReversed_shouldPushOneNetBookDelta() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);

        // a reverse drains the long side and opens the residual short in one registry call
        vm.expectCall(address(marketRegistry), abi.encodeWithSelector(IMarketRegistry.updateBook.selector), 1);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -14e18, 2341e18, MARK);
        assertEq(r.sizeAfter, -4e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(MKT);
        assertEq(s.openInterestLong, 0);
        assertEq(s.openInterestShort, 4e18);
    }
}
