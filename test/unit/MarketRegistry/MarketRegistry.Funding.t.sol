// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {fundingUpdate, marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.pushFunding: rate and markup bounds, index moves and batching.
contract MarketRegistryFundingTest is MarketRegistryTestBase {
    // pushFunding

    function test_pushFunding_whenRatePositive_shouldCreditLongDebitShortAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(id, 0.0001e18, 0, MARK, 0.2e18, -0.2e18);
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, MARK));

        // rate × price × S / 1e36 = 0.0001e18 × 2000e18 × 1e18 / 1e36 = $0.20 per unit, credited to longs
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.2e18);
        assertEq(s.accShort, -0.2e18);
    }

    function test_pushFunding_whenRateNegative_shouldDebitLongCreditShort() public {
        uint16 id = _list();

        _funding(id, -0.0001e18, 0, MARK);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.2e18);
        assertEq(s.accShort, 0.2e18);
    }

    function test_pushFunding_whenRateZero_shouldLeaveIndicesUntouchedAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(id, 0, 0, MARK, 0, 0);
        marketRegistry.pushFunding(fundingUpdate(id, 0, 0, MARK));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
    }

    function test_pushFunding_whenPushedRepeatedly_shouldChargeEveryPush() public {
        uint16 id = _list();

        // no schedule gates a push: the same entry twice charges twice
        _funding(id, 0.0001e18, 0, MARK);
        _funding(id, 0.0001e18, 0, MARK);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.4e18);
        assertEq(s.accShort, -0.4e18);
    }

    function test_pushFunding_whenMarkupGivenAndRatePositive_shouldChargeBothSidesOnTopAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(id, 0.0001e18, 0.00002e18, MARK, 0.16e18, -0.24e18);
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0.00002e18, MARK));

        // longs receive (0.0001 − 0.00002) × $2,000 = $0.16, shorts pay (0.0001 + 0.00002) × $2,000 = $0.24
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.16e18);
        assertEq(s.accShort, -0.24e18);
    }

    function test_pushFunding_whenMarkupGivenAndRateNegative_shouldChargeBothSidesOnTop() public {
        uint16 id = _list();

        _funding(id, -0.0001e18, 0.00002e18, MARK);

        // longs pay (0.0001 + 0.00002) × $2,000 = $0.24, shorts receive (0.0001 − 0.00002) × $2,000 = $0.16
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.24e18);
        assertEq(s.accShort, 0.16e18);
    }

    function test_pushFunding_whenMarkupGivenAndRateZero_shouldDebitBothSides() public {
        uint16 id = _list();

        _funding(id, 0, 0.00002e18, MARK);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.04e18);
        assertEq(s.accShort, -0.04e18);
    }

    function test_pushFunding_whenMarkupExceedsRate_shouldDebitTheReceivingSide() public {
        uint16 id = _list();

        _funding(id, 0.00001e18, 0.00003e18, MARK);

        // longs would receive 0.00001 but the markup takes 0.00003: a net 0.00002 × $2,000 = $0.04 debit;
        // shorts pay (0.00001 + 0.00003) × $2,000 = $0.08
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.04e18);
        assertEq(s.accShort, -0.08e18);
    }

    function test_pushFunding_whenNextPushHasNoMarkup_shouldNotCarryThePreviousOne() public {
        uint16 id = _list();

        _funding(id, 0.0001e18, 0.00002e18, MARK);
        _funding(id, 0.0001e18, 0, MARK);

        // the second push charges the bare rate: 0.16 + 0.20 and −0.24 − 0.20
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.36e18);
        assertEq(s.accShort, -0.44e18);
    }

    function test_pushFunding_whenMarkupNotExact_shouldRoundAgainstTrader() public {
        uint16 id = _list();

        // a sub-wei markup floors to a 1 wei debit on each side
        _funding(id, 0, 1, 1);
        assertEq(marketRegistry.stateOf(id).accLong, -1);
        assertEq(marketRegistry.stateOf(id).accShort, -1);
    }

    function test_pushFunding_whenSplitFactorAboveOne_shouldScaleUp() public {
        uint16 id = _list();
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);

        // the price is per current unit: rate × price × S / 1e36 doubles per base unit
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(id, 0.0001e18, 0, 1000e18, 0.2e18, -0.2e18);
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, 1000e18));

        assertEq(marketRegistry.stateOf(id).accLong, 0.2e18);
        assertEq(marketRegistry.stateOf(id).accShort, -0.2e18);
    }

    function test_pushFunding_whenSplitFactorBelowOne_shouldScaleDown() public {
        uint16 id = _list();
        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.5e18);

        _funding(id, 0.0001e18, 0, MARK);

        assertEq(marketRegistry.stateOf(id).accLong, 0.1e18);
        assertEq(marketRegistry.stateOf(id).accShort, -0.1e18);
    }

    function test_pushFunding_whenChargeNotExact_shouldRoundAgainstTrader() public {
        uint16 id = _list();

        // 1 × 1 × 1e18 / 1e36 is a fraction of a wei: the receiver's credit truncates to 0,
        // the payer's debit floors to a full wei
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(id, 1, 0, 1, 0, -1);
        marketRegistry.pushFunding(fundingUpdate(id, 1, 0, 1));
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -1);

        // the same on the other side: the long debit floors, the short credit truncates
        _funding(id, -1, 0, 1);
        assertEq(marketRegistry.stateOf(id).accLong, -1);
        assertEq(marketRegistry.stateOf(id).accShort, -1);
    }

    function test_pushFunding_whenMarketsBatched_shouldChargeEachAtItsOwnRateAndPriceAndEmit() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(idA, 0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(idB, -0.0002e18, 0, 500e18);
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(idA, 0.0001e18, 0, MARK, 0.2e18, -0.2e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.FundingPushed(idB, -0.0002e18, 0, 500e18, -0.1e18, 0.1e18);
        marketRegistry.pushFunding(updates);

        // 0.0001 × $2,000 = $0.20 per unit, credited to longs
        IMarketRegistry.MarketState memory a = marketRegistry.stateOf(idA);
        assertEq(a.accLong, 0.2e18);
        assertEq(a.accShort, -0.2e18);

        // 0.0002 × $500 = $0.10 per unit, credited to shorts
        IMarketRegistry.MarketState memory b = marketRegistry.stateOf(idB);
        assertEq(b.accLong, -0.1e18);
        assertEq(b.accShort, 0.1e18);
    }

    function test_pushFunding_whenMarketRepeatedInBatch_shouldChargeEachEntryInOrder() public {
        uint16 id = _list();

        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(id, 0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(id, -0.0003e18, 0, MARK);
        vm.prank(operator);
        marketRegistry.pushFunding(updates);

        // each entry charges at its own rate: +$0.20, then −$0.60 for longs
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -0.4e18);
        assertEq(s.accShort, 0.4e18);
    }

    function test_pushFunding_whenBatchEmpty_shouldBeNoOp() public {
        uint16 id = _list();

        vm.prank(operator);
        marketRegistry.pushFunding(new IMarketRegistry.FundingUpdate[](0));

        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, 0);
    }

    function test_pushFunding_whenRateAboveCap_shouldRevert() public {
        uint16 id = _list();
        int256 cap = int256(uint256(marketRegistry.accrualCapsOf(id).maxFundingRate));

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushFunding(fundingUpdate(id, cap + 1, 0, MARK));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushFunding(fundingUpdate(id, -cap - 1, 0, MARK));
        vm.stopPrank();
    }

    function test_pushFunding_whenRateAtCap_shouldPass() public {
        uint16 id = _list();
        int256 cap = int256(uint256(marketRegistry.accrualCapsOf(id).maxFundingRate));

        // 1% of $2,000 per push: longs receive $20, then pay it back
        _funding(id, cap, 0, MARK);
        assertEq(marketRegistry.stateOf(id).accLong, 20e18);
        assertEq(marketRegistry.stateOf(id).accShort, -20e18);

        _funding(id, -cap, 0, MARK);
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, 0);
    }

    function test_pushFunding_whenMarkupAboveCap_shouldRevert() public {
        uint16 id = _list();
        uint256 cap = marketRegistry.accrualCapsOf(id).maxFundingMarkup;

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, cap + 1, MARK));
    }

    function test_pushFunding_whenMarkupAtCap_shouldPass() public {
        uint16 id = _list();
        int256 rateCap = int256(uint256(marketRegistry.accrualCapsOf(id).maxFundingRate));
        uint256 cap = marketRegistry.accrualCapsOf(id).maxFundingMarkup;

        // rate and markup at their caps: longs receive 0.9% and shorts pay 1.1% of $2,000
        _funding(id, rateCap, cap, MARK);
        assertEq(marketRegistry.stateOf(id).accLong, 18e18);
        assertEq(marketRegistry.stateOf(id).accShort, -22e18);
    }

    function test_pushFunding_whenPriceZero_shouldRevert() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroPrice.selector, id));
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, 0));
    }

    function test_pushFunding_whenAnyUpdateInvalid_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(idA, 0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(idB, 0.0001e18, 0, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroPrice.selector, idB));
        marketRegistry.pushFunding(updates);

        // the valid first update rolled back with the batch
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(idA);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
    }

    function test_pushFunding_whenUnlistedMarketInBatch_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 delisted = _delist();

        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(idA, 0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(9, 0.0001e18, 0, MARK);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushFunding(updates);

        updates[1] = IMarketRegistry.FundingUpdate(delisted, 0.0001e18, 0, MARK);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, delisted));
        marketRegistry.pushFunding(updates);
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushFunding_whenMarketPausedOrReduceOnly_shouldStillCharge() public {
        uint16 idA = _list();
        uint16 idB = _list();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(idA));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(idB, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(idA, 0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(idB, 0.0001e18, 0, MARK);
        vm.prank(operator);
        marketRegistry.pushFunding(updates);

        assertEq(marketRegistry.stateOf(idA).accLong, 0.2e18);
        assertEq(marketRegistry.stateOf(idA).accShort, -0.2e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 0.2e18);
        assertEq(marketRegistry.stateOf(idB).accShort, -0.2e18);
    }

    function test_pushFunding_whenDividendAlreadyPushed_shouldAddIntoTheSameIndex() public {
        uint16 id = _list();
        _dividend(id, 0.5e18, -1e18);

        _funding(id, 0.0001e18, 0, MARK);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.5e18 + 0.2e18);
        assertEq(s.accShort, -1e18 - 0.2e18);
    }

    function test_pushFunding_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, MARK));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, MARK));
    }

    function test_pushFunding_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushFunding(fundingUpdate(9, 0.0001e18, 0, MARK));
    }

    function test_pushFunding_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pushFunding(fundingUpdate(id, 0.0001e18, 0, MARK));
    }

    function test_pushFunding_whenOpenInterestHeld_shouldChargeBothSidesUnits() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // −0.0001 × $2,000: longs pay 0.20 per unit, shorts receive it:
        // 10 × 0.20 paid by the longs against 4 × 0.20 owed to the shorts
        _funding(id, -0.0001e18, 0, MARK);
        assertEq(_bookValueWad(), 1.2e18);
        _assertBookValueMatchesState();
    }

    function test_pushFunding_whenBookEmpty_shouldLeaveBookValueUnchanged() public {
        uint16 id = _list();
        _funding(id, 0.0001e18, 0, MARK);
        _roll(id, 1e18);
        _borrow(id, -0.0001e18, MARK);
        _dividend(id, 0.02e18, -0.04e18);
        assertEq(marketRegistry.bookValue(), 0);
    }

    function test_pushFunding_whenMarketsBatched_shouldSumEveryEntryIntoTheBook() public {
        uint16 a = _list();
        uint16 b = _list();
        _openTenLongFourShort(a);
        vm.prank(positionManager);
        _updateBook(b, _delta(0, 2e18, -(2e18 * 2000e18), 0, 0), MARK);

        // a: 10 × 0.20 paid by the longs against 4 × 0.20 owed to the shorts; b: 2 × 0.20 owed to the shorts
        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](2);
        updates[0] = IMarketRegistry.FundingUpdate(a, -0.0001e18, 0, MARK);
        updates[1] = IMarketRegistry.FundingUpdate(b, -0.0001e18, 0, MARK);
        vm.prank(operator);
        marketRegistry.pushFunding(updates);
        assertEq(_bookValueWad(), 1.2e18 - 0.4e18);
        _assertBookValueMatchesState();
    }
}
