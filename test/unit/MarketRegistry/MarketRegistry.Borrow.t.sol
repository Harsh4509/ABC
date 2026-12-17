// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {MAX_BORROW_RATE} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {borrowUpdate, marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.pushBorrow: the short-only borrow charge and its bounds.
contract MarketRegistryBorrowTest is MarketRegistryTestBase {
    // pushBorrow

    function test_pushBorrow_whenRateNegative_shouldDebitShortIndexOnlyAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(id, -0.0001e18, MARK, -0.2e18);
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, MARK));

        // rate × price × S / 1e36 = −0.0001e18 × 2000e18 × 1e18 / 1e36 = −$0.20 per unit, paid by shorts
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, -0.2e18);
    }

    function test_pushBorrow_whenPushedRepeatedly_shouldAccumulateAtEachPrice() public {
        uint16 id = _list();

        _borrow(id, -0.0001e18, MARK); // −$0.20
        _borrow(id, -0.0002e18, 1000e18); // −$0.20

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, -0.4e18);
    }

    function test_pushBorrow_whenRateZero_shouldLeaveIndicesUntouchedAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(id, 0, MARK, 0);
        marketRegistry.pushBorrow(borrowUpdate(id, 0, MARK));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
    }

    function test_pushBorrow_whenSplitFactorAboveOne_shouldScaleUp() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 2e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(id, -0.0001e18, 1000e18, -0.2e18);
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, 1000e18));
        vm.stopPrank();

        // the price is per current unit: rate × price × S / 1e36 doubles per base unit
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -0.2e18);
    }

    function test_pushBorrow_whenSplitFactorBelowOne_shouldScaleDown() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18);
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, MARK));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -0.1e18);
    }

    function test_pushBorrow_whenChargeNotExact_shouldRoundAgainstTrader() public {
        uint16 id = _list();

        // −1 × 1 × 1e18 / 1e36 is a fraction of a wei: the debit floors to a full wei
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(id, -1, 1, -1);
        marketRegistry.pushBorrow(borrowUpdate(id, -1, 1));
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -1);
    }

    function test_pushBorrow_whenFundingAndRollPushed_shouldAddIntoTheShortIndex() public {
        uint16 id = _list();
        _roll(id, 3e18); // longs +3, shorts −3
        _funding(id, 0.0001e18, 0, MARK); // longs +0.20, shorts −0.20

        _borrow(id, -0.0001e18, MARK); // shorts −0.20

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 3.2e18);
        assertEq(s.accShort, -3.4e18);
    }

    function test_pushBorrow_whenRatePositive_shouldRevert() public {
        uint16 id = _list();
        int256 cap = int256(MAX_BORROW_RATE);

        // the sign check comes before the bound: any positive rate is rejected as such
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.PositiveBorrowRate.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, 1, MARK));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.PositiveBorrowRate.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, cap, MARK));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.PositiveBorrowRate.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, cap + 1, MARK));
        vm.stopPrank();
    }

    function test_pushBorrow_whenRateBelowCap_shouldRevert() public {
        uint16 id = _list();
        int256 cap = int256(uint256(marketRegistry.accrualCapsOf(id).maxBorrowRate));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, -cap - 1, MARK));
    }

    function test_pushBorrow_whenRateAtCap_shouldPass() public {
        uint16 id = _list();
        int256 cap = int256(uint256(marketRegistry.accrualCapsOf(id).maxBorrowRate));

        // 1% of $2,000 per push: shorts pay $20 per unit
        _borrow(id, -cap, MARK);
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -20e18);
    }

    function test_pushBorrow_whenPriceZero_shouldRevert() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroPrice.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, 0));
    }

    function test_pushBorrow_whenMarketsBatched_shouldChargeEachAtItsOwnRateAndPriceAndEmit() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.BorrowUpdate[] memory updates = new IMarketRegistry.BorrowUpdate[](2);
        updates[0] = IMarketRegistry.BorrowUpdate(idA, -0.0001e18, MARK);
        updates[1] = IMarketRegistry.BorrowUpdate(idB, -0.0002e18, 500e18);
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(idA, -0.0001e18, MARK, -0.2e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.BorrowPushed(idB, -0.0002e18, 500e18, -0.1e18);
        marketRegistry.pushBorrow(updates);

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
        assertEq(marketRegistry.stateOf(idA).accShort, -0.2e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 0);
        assertEq(marketRegistry.stateOf(idB).accShort, -0.1e18);
    }

    function test_pushBorrow_whenAnyUpdateInvalid_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.BorrowUpdate[] memory updates = new IMarketRegistry.BorrowUpdate[](2);
        updates[0] = IMarketRegistry.BorrowUpdate(idA, -0.0001e18, MARK);
        updates[1] = IMarketRegistry.BorrowUpdate(idB, 0.0001e18, MARK);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.PositiveBorrowRate.selector, idB));
        marketRegistry.pushBorrow(updates);

        // the valid first update rolled back with the batch
        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushBorrow_whenUnlistedMarketInBatch_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 delisted = _delist();

        IMarketRegistry.BorrowUpdate[] memory updates = new IMarketRegistry.BorrowUpdate[](2);
        updates[0] = IMarketRegistry.BorrowUpdate(idA, -0.0001e18, MARK);
        updates[1] = IMarketRegistry.BorrowUpdate(9, -0.0001e18, MARK);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushBorrow(updates);

        updates[1] = IMarketRegistry.BorrowUpdate(delisted, -0.0001e18, MARK);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, delisted));
        marketRegistry.pushBorrow(updates);
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushBorrow_whenMarketPausedOrReduceOnly_shouldStillCharge() public {
        uint16 idA = _list();
        uint16 idB = _list();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(idA));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(idB, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        _borrow(idA, -0.0001e18, MARK);
        _borrow(idB, -0.0001e18, MARK);

        assertEq(marketRegistry.stateOf(idA).accShort, -0.2e18);
        assertEq(marketRegistry.stateOf(idB).accShort, -0.2e18);
    }

    function test_pushBorrow_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, MARK));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, MARK));
    }

    function test_pushBorrow_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushBorrow(borrowUpdate(9, -0.0001e18, MARK));
    }

    function test_pushBorrow_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pushBorrow(borrowUpdate(id, -0.0001e18, MARK));
    }

    function test_pushBorrow_whenOpenInterestHeld_shouldChargeShortUnitsOnly() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // −0.0001 × $2,000 = 0.20 per unit debited from the shorts; the long side does not move:
        // the LP gains oiShort × rate × price = 4 × 0.0001 × 2,000
        _borrow(id, -0.0001e18, MARK);
        assertEq(_bookValueWad(), 0.8e18);
        _assertBookValueMatchesState();
    }
}
