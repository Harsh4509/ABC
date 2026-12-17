// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {MAX_FUNDING_RATE} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {accrualAdjustment} from "../../helpers/AdminCalls.sol";

/// @notice PositionManager.pendingCashflow: the accrual preview matches what a
///         settle pays.
contract PositionManagerPendingCashflowTest is PositionManagerTestBase {
    // pendingCashflow

    function test_pendingCashflow_whenOnlyTimePasses_shouldNotMove() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -10e18, MARK); // bob short

        // the indices move on pushes only: time alone accrues nothing
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);

        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.2e18); // 10 × 2e16
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.4e18); // 10 × -4e16

        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.2e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.4e18);
    }

    function test_pendingCashflow_whenRollDividendAndFundingPushed_shouldChargePerCurrentUnitAcrossSplits() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2340e18); // 10 base units
        _open(BOB_SUB_1, MKT, -4e18, 2340e18); // 4 base units short

        // a $3 roll per current unit credits longs and debits shorts; funding: longs pay 0.0001 × $2,000
        _pushRoll(MKT, 3e18);
        _pushFunding(MKT, -0.0001e18, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 28e18); // 10 × ($3 − $0.20)
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -11.2e18); // 4 × (-$3 + $0.20)

        // a 2-for-1 split, then a $1 / −$2 dividend per current unit and funding at the post-split price
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);
        _pushDividend(MKT, 1e18, -2e18);
        _pushFunding(MKT, -0.0001e18, MARK / 2);

        // the sleepers now hold 20 / -8 current units: everything accumulates untouched
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 46e18); // 28 + 20 × ($1 − $0.10)
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -26.4e18); // -11.2 + 8 × (-$2 + $0.10)
    }

    function test_pendingCashflow_whenBorrowPushed_shouldDebitShortsOnly() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        // shorts pay 0.0001 × $2,000 = $0.20 per unit; longs are untouched
        _pushBorrow(MKT, -0.0001e18, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.8e18);

        // a 2-for-1 split, then the borrow at the post-split price: $0.10 per current unit, bob holds 8
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);
        _pushBorrow(MKT, -0.0001e18, MARK / 2);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -1.6e18); // -0.8 - 8 × $0.10
    }

    function test_pendingCashflow_whenPositionSettles_shouldPayExactlyThePreview() public {
        _open(ALICE_SUB_1, MKT, 7e18 + 3, MARK); // odd size: the settle rounds
        _pushRoll(MKT, 3e18);
        _pushFunding(MKT, -0.0001e18, MARK);
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 3e18);
        _pushDividend(MKT, 0.2e18, -0.7e18);
        vm.warp(vm.getBlockTimestamp() + 777);

        int256 preview = positionManager.pendingCashflow(ALICE_SUB_1, MKT);
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -1e18, 700e18, 700e18);
        assertEq(r.accrualCashflow, preview); // the settle pays exactly the preview
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
    }

    function test_pendingCashflow_whenFundingPushed_shouldDebitPayerCreditReceiver() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        // a negative rate: longs pay, shorts receive 0.0001 × $2,000 per unit
        _pushFunding(MKT, -0.0001e18, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), -2e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0.8e18);

        // a positive rate: shorts pay, longs receive $0.40 per unit
        _pushFunding(MKT, 0.0002e18, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 2e18); // -2 + 10 × 0.40
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.8e18); // 0.8 - 4 × 0.40
    }

    function test_pendingCashflow_whenFundingPushedWithMarkup_shouldChargeBothSidesTheMarkup() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        // longs pay (0.0001 + 0.00002) × $2,000 = $0.24, shorts receive (0.0001 − 0.00002) × $2,000 = $0.16 per unit
        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](1);
        updates[0] = IMarketRegistry.FundingUpdate(MKT, -0.0001e18, 0.00002e18, MARK);
        vm.prank(operator);
        marketRegistry.pushFunding(updates);

        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), -2.4e18);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0.64e18);
    }

    function test_pendingCashflow_whenClosedBeforePush_shouldNotChargeIt() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        // nothing is pushed yet: closing settles nothing
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -10e18, MARK, MARK);
        assertEq(r.accrualCashflow, 0);

        // funding charges whoever holds at push time
        _pushFunding(MKT, -0.0001e18, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0.8e18);
    }

    function testFuzz_pendingCashflow_whenRandomSequence_shouldPayExactlyThePreview(uint256 seed) public {
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);
        _open(ALICE_SUB_1, MKT, int256(bound(uint256(keccak256(abi.encode(seed, "long"))), 1e18, 1000e18)), MARK);
        _open(BOB_SUB_1, MKT, -int256(bound(uint256(keccak256(abi.encode(seed, "short"))), 1e18, 1000e18)), MARK);

        // random pushes, with settles of both records mixed in
        uint256 steps = bound(seed, 3, 8);
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (r % 6 == 5) {
                _assertSettlesBothAtPreview(bound(uint256(keccak256(abi.encode(r, 4))), 1e18, 10_000e18));
            } else {
                _randomAccrualStep(MKT, r);
            }
        }
        _assertSettlesBothAtPreview(bound(uint256(keccak256(abi.encode(seed, "mark"))), 1e18, 10_000e18));
    }

    function testFuzz_pendingCashflow_whenFundingOnly_shouldNeverPayOutMoreThanCollected(uint256 seed) public {
        vm.prank(riskAdmin);
        marketRegistry.setOiCaps(MKT, type(uint128).max, type(uint128).max);
        uint256 units = bound(uint256(keccak256(abi.encode(seed, "units"))), 1, 1000e18);
        _open(ALICE_SUB_1, MKT, int256(units), MARK); // equal base units on both sides
        _open(BOB_SUB_1, MKT, -int256(units), MARK);

        int256 cap = int256(MAX_FUNDING_RATE);
        uint256 pushes;
        uint256 steps = bound(seed, 3, 8);
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 a = uint256(keccak256(abi.encode(r, 1)));
            uint256 b = uint256(keccak256(abi.encode(r, 2)));
            if (r % 2 == 0) {
                _pushFunding(MKT, bound(int256(a), -cap, cap), bound(b, 1, 10_000e18));
                ++pushes;
            } else {
                vm.prank(operator);
                marketRegistry.pushSplit(MKT, bound(a, 0.25e18, 4e18));
            }
        }

        // what the payer owes and the receiver is owed net to at most zero: each push rounds
        // both sides down, so the protocol keeps under a wei per base unit per push
        int256 net = positionManager.pendingCashflow(ALICE_SUB_1, MKT) + positionManager.pendingCashflow(BOB_SUB_1, MKT);
        assertLe(net, 0);
        assertGe(net, -int256(pushes * units / 1e18 + 2));
    }

    function test_pendingCashflow_whenPushesLanded_shouldPreviewAgainstTheRegistry() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushRoll(MKT, 3e18);
        _pushFunding(MKT, -0.0001e18, MARK);

        // read from the registry's accrual state, exactly what the next touch settles
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 28e18); // 10 × ($3 − $0.20)
        _delta(ALICE_SUB_1, MKT, 1e18, MARK, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
    }

    function test_pendingCashflow_whenNoPosition_shouldReturnZero() public {
        // never opened
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);

        // opened, paid a dividend and closed: the dead epoch reads zero too, and stays zero
        _open(ALICE_SUB_1, MKT, 10e18, MARK);
        _pushDividend(MKT, 0.02e18, -0.04e18);
        _delta(ALICE_SUB_1, MKT, -10e18, MARK, MARK);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
    }

    function test_pendingCashflow_whenEntryReversedByAdjustment_shouldNetOpenPositionsToZero() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long
        _open(BOB_SUB_1, MKT, -4e18, MARK); // bob short

        _pushDividend(MKT, 0.02e18, -0.04e18);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.2e18); // 10 × 2e16
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.16e18); // 4 × -4e16

        _adjust(MKT, -0.02e18, 0.04e18, IMarketRegistry.AdjustmentTarget.DIVIDEND);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);

        // settling after the reversal moves no cash
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -10e18, MARK, MARK);
        assertEq(r.accrualCashflow, 0);
    }

    function test_pendingCashflow_whenSplitBetweenEntryAndAdjustment_shouldStillNetToZero() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long, 10 base units
        _open(BOB_SUB_1, MKT, -3e18, MARK); // bob short, 3 base units

        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 3e18);
        _pushDividend(MKT, 0.01e18, -0.03e18); // index deltas 0.03e18 / -0.09e18 per base unit
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0.3e18); // 30 current units × 0.01
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), -0.27e18); // 9 current units × -0.03

        // a reverse split lands before the fix; the reported index deltas still reverse exactly
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 0.5e18);
        _adjust(MKT, -0.03e18, 0.09e18, IMarketRegistry.AdjustmentTarget.DIVIDEND);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);
    }

    function test_pendingCashflow_whenPositionsChangeBetweenEntryAndAdjustment_shouldNotBeMadeWhole() public {
        _open(ALICE_SUB_1, MKT, 10e18, MARK); // alice long across the entry and the fix
        _open(BOB_SUB_1, MKT, 5e18, MARK); // bob long through the entry only

        _pushDividend(MKT, 0.02e18, -0.04e18);

        // bob settles the entry by closing; alice's second subaccount opens after it
        IPositionManager.DeltaResult memory closed = _delta(BOB_SUB_1, MKT, -5e18, MARK, MARK);
        assertEq(closed.accrualCashflow, 0.1e18); // 5 × 2e16
        _open(ALICE_SUB_2, MKT, 4e18, MARK);

        _adjust(MKT, -0.02e18, 0.04e18, IMarketRegistry.AdjustmentTarget.DIVIDEND);

        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0); // keeps the 0.1 settled on close
        assertEq(positionManager.pendingCashflow(ALICE_SUB_2, MKT), -0.08e18); // 4 × -2e16, never paid
    }

    /// @dev Applies one adjustment as the security admin: each delta is added to its index as is.
    function _adjust(uint16 mkt, int256 deltaLong, int256 deltaShort, IMarketRegistry.AdjustmentTarget target)
        internal
    {
        vm.prank(securityAdmin);
        marketRegistry.adjustAccruals(accrualAdjustment(mkt, deltaLong, deltaShort, target, ""));
    }

    /// @dev Settles alice's long and bob's short with a 1-wei reduce and checks each pays
    ///      exactly its preview and leaves nothing pending.
    function _assertSettlesBothAtPreview(uint256 mark) internal {
        int256 alicePreview = positionManager.pendingCashflow(ALICE_SUB_1, MKT);
        assertEq(_delta(ALICE_SUB_1, MKT, -1, mark, mark).accrualCashflow, alicePreview);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);

        int256 bobPreview = positionManager.pendingCashflow(BOB_SUB_1, MKT);
        assertEq(_delta(BOB_SUB_1, MKT, 1, mark, mark).accrualCashflow, bobPreview);
        assertEq(positionManager.pendingCashflow(BOB_SUB_1, MKT), 0);
    }
}
