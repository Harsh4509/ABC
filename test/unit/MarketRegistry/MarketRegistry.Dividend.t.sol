// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {accrualCeilings, dividendUpdate, marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.pushDividend: per-side amounts, sign rules and bounds.
contract MarketRegistryDividendTest is MarketRegistryTestBase {
    // pushDividend

    function test_pushDividend_whenPushed_shouldCreditLongDebitShortAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(id, 0.189e18, -0.27e18, 0.189e18, -0.27e18);
        marketRegistry.pushDividend(dividendUpdate(id, 0.189e18, -0.27e18));

        // each side's amount lands on its own index with its own sign
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.189e18);
        assertEq(s.accShort, -0.27e18);
    }

    function test_pushDividend_whenLongZero_shouldOnlyDebitShorts() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(id, 0, -1e18, 0, -1e18);
        marketRegistry.pushDividend(dividendUpdate(id, 0, -1e18));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, -1e18);
    }

    function test_pushDividend_whenBothZero_shouldLeaveIndicesUntouchedAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(id, 0, 0, 0, 0);
        marketRegistry.pushDividend(dividendUpdate(id, 0, 0));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
    }

    function test_pushDividend_whenPairSumsToZero_shouldPass() public {
        uint16 id = _list();

        _dividend(id, 1e18, -1e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 1e18);
        assertEq(s.accShort, -1e18);
    }

    function test_pushDividend_whenPushedRepeatedly_shouldAccumulate() public {
        uint16 id = _list();

        _dividend(id, 1e18, -2e18);
        _dividend(id, 0.5e18, -0.5e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 1.5e18);
        assertEq(s.accShort, -2.5e18);
    }

    function test_pushDividend_whenSplitFactorAboveOne_shouldScaleUp() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 2e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(id, 2.5e18, -2.5e18, 5e18, -5e18);
        marketRegistry.pushDividend(dividendUpdate(id, 2.5e18, -2.5e18));
        vm.stopPrank();

        // divPerUnit × S / 1e18: the per-current-unit dividend doubles per base unit
        assertEq(marketRegistry.stateOf(id).accLong, 5e18);
        assertEq(marketRegistry.stateOf(id).accShort, -5e18);
    }

    function test_pushDividend_whenSplitFactorBelowOne_shouldScaleDown() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18);
        marketRegistry.pushDividend(dividendUpdate(id, 2.5e18, -2.5e18));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 1.25e18);
        assertEq(marketRegistry.stateOf(id).accShort, -1.25e18);
    }

    function test_pushDividend_whenAmountNotExact_shouldRoundAgainstTrader() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18); // S = 0.5e18

        // 1 × 0.5e18 / 1e18 is half a wei: the long credit truncates to 0, the short debit floors to −1
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(id, 1, -1, 0, -1);
        marketRegistry.pushDividend(dividendUpdate(id, 1, -1));
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -1);

        // −3 × 0.5e18 / 1e18 = −1.5 floors to −2
        marketRegistry.pushDividend(dividendUpdate(id, 1, -3));
        vm.stopPrank();
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -3);
    }

    function test_pushDividend_whenLongNegative_shouldRevert() public {
        uint16 id = _list();

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, -1, 0));
        // a negative long amount is rejected even when the pair sums below zero
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, -1e18, -1e18));
        vm.stopPrank();
    }

    function test_pushDividend_whenPairSumsAboveZero_shouldRevert() public {
        uint16 id = _list();

        vm.startPrank(operator);
        // a long credit with nothing taken from the shorts
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 1e18, 0));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 1, 0));
        // a long credit larger than the short debit
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 1e18, -0.5e18));
        // a short credit
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 0, 1));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, 0);
    }

    function test_pushDividend_whenMarketsBatched_shouldApplyEachEntryAndEmit() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.DividendUpdate[] memory updates = new IMarketRegistry.DividendUpdate[](2);
        updates[0] = IMarketRegistry.DividendUpdate(idA, 0.189e18, -0.27e18);
        updates[1] = IMarketRegistry.DividendUpdate(idB, 0, -1e18);
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(idA, 0.189e18, -0.27e18, 0.189e18, -0.27e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.DividendPushed(idB, 0, -1e18, 0, -1e18);
        marketRegistry.pushDividend(updates);

        assertEq(marketRegistry.stateOf(idA).accLong, 0.189e18);
        assertEq(marketRegistry.stateOf(idA).accShort, -0.27e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 0);
        assertEq(marketRegistry.stateOf(idB).accShort, -1e18);
    }

    function test_pushDividend_whenAnyUpdateInvalid_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.DividendUpdate[] memory updates = new IMarketRegistry.DividendUpdate[](2);
        updates[0] = IMarketRegistry.DividendUpdate(idA, 0.189e18, -0.27e18);
        updates[1] = IMarketRegistry.DividendUpdate(idB, 1e18, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, idB));
        marketRegistry.pushDividend(updates);

        // the valid first update rolled back with the batch
        assertEq(marketRegistry.stateOf(idA).accLong, 0);
        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushDividend_whenUnlistedMarketInBatch_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 delisted = _delist();

        IMarketRegistry.DividendUpdate[] memory updates = new IMarketRegistry.DividendUpdate[](2);
        updates[0] = IMarketRegistry.DividendUpdate(idA, 0.189e18, -0.27e18);
        updates[1] = IMarketRegistry.DividendUpdate(9, 0, -1e18);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushDividend(updates);

        updates[1] = IMarketRegistry.DividendUpdate(delisted, 0, -1e18);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, delisted));
        marketRegistry.pushDividend(updates);
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushDividend_whenMarketPausedOrReduceOnly_shouldStillApply() public {
        uint16 idA = _list();
        uint16 idB = _list();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(idA));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(idB, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        _dividend(idA, 0, -1e18);
        _dividend(idB, 0, -1e18);

        assertEq(marketRegistry.stateOf(idA).accShort, -1e18);
        assertEq(marketRegistry.stateOf(idB).accShort, -1e18);
    }

    function test_pushDividend_whenFundingAlreadyPushed_shouldAddIntoTheSameIndex() public {
        uint16 id = _list();
        _funding(id, 0.0001e18, 0, MARK); // longs +0.20, shorts −0.20

        _dividend(id, 0.5e18, -1e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0.7e18);
        assertEq(s.accShort, -1.2e18);
    }

    function test_pushDividend_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushDividend(dividendUpdate(id, 1e18, -1e18));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushDividend(dividendUpdate(id, 1e18, -1e18));
    }

    function test_pushDividend_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushDividend(dividendUpdate(9, 1e18, -1e18));
    }

    function test_pushDividend_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 1e18, -1e18));
    }

    function test_pushDividend_whenEitherAmountAboveCap_shouldRevert() public {
        uint16 id = _list();
        int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxDivPerUnit);
        assertEq(cap, 100e18); // 5% of the $2,000 stored mark

        vm.startPrank(operator);
        // the long credit beyond the cap, matched by the short debit
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, cap + 1, -cap - 1));
        // the short debit beyond the cap on its own
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 0, -cap - 1));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, cap, -cap - 1));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, 0);
    }

    function test_pushDividend_whenAmountsAtCap_shouldPass() public {
        uint16 id = _list();
        int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxDivPerUnit);

        _dividend(id, cap, -cap);
        assertEq(marketRegistry.stateOf(id).accLong, 100e18);
        assertEq(marketRegistry.stateOf(id).accShort, -100e18);

        _dividend(id, 0, -cap);
        assertEq(marketRegistry.stateOf(id).accShort, -200e18);
    }

    function test_pushDividend_whenSignRuleBroken_shouldRevertBeforeTheCap() public {
        uint16 id = _list();
        int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxDivPerUnit);

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, cap + 1, 0));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, -cap - 1, 0));
        vm.stopPrank();
    }

    function test_pushDividend_whenCapLowered_shouldBoundAtTheNewCap() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps = accrualCeilings();
        caps.maxDivPerUnit = 0.001e18; // 0.1% of the stored mark: $2 per unit
        vm.prank(riskAdmin);
        marketRegistry.setAccrualCaps(id, caps);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 0, -2e18 - 1));

        _dividend(id, 2e18, -2e18);
        assertEq(marketRegistry.stateOf(id).accLong, 2e18);
    }

    function test_pushDividend_whenSplitApplied_shouldBoundAtTheCurrentScaleMark() public {
        uint16 id = _list();

        // a 1-for-2 reverse split doubles the mark per current unit, and the bound with it: $200
        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.5e18);
        assertEq(marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxDivPerUnit), 200e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 200e18 + 1, -200e18 - 1));

        // $200 per current unit is $100 per base unit, the same cash as before the split
        _dividend(id, 200e18, -200e18);
        assertEq(marketRegistry.stateOf(id).accLong, 100e18);
    }

    function test_pushDividend_whenNoMarkStored_shouldRejectAnyAmount() public {
        uint16 id = _listFresh();

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 0, -1));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushDividend(dividendUpdate(id, 1, -1));
        marketRegistry.pushDividend(dividendUpdate(id, 0, 0));
        vm.stopPrank();
    }

    // pushes · the book value

    function test_pushDividend_whenOpenInterestHeld_shouldChargeEachSidesUnits() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // longs are credited 0.02 per unit, shorts debited 0.04 per unit:
        // 10 × 0.02 owed to the longs against 4 × 0.04 owed by the shorts
        _dividend(id, 0.02e18, -0.04e18);
        assertEq(_bookValueWad(), -0.04e18);
        _assertBookValueMatchesState();
    }
}
