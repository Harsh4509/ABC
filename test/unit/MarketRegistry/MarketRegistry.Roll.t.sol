// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {accrualCeilings, marketIds, rollUpdate} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.pushRoll: per-unit bounds against the stored mark and index moves.
contract MarketRegistryRollTest is MarketRegistryTestBase {
    // pushRoll

    function test_pushRoll_whenAmountPositive_shouldCreditLongDebitShortAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, 2.5e18, 2.5e18, -2.5e18);
        marketRegistry.pushRoll(rollUpdate(id, 2.5e18));

        // the roll lands on the long index as is and on the short index negated
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 2.5e18);
        assertEq(s.accShort, -2.5e18);
    }

    function test_pushRoll_whenAmountNegative_shouldDebitLongCreditShortAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, -1e18, -1e18, 1e18);
        marketRegistry.pushRoll(rollUpdate(id, -1e18));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, -1e18);
        assertEq(s.accShort, 1e18);
    }

    function test_pushRoll_whenAmountZero_shouldLeaveIndicesUntouchedAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, 0, 0, 0);
        marketRegistry.pushRoll(rollUpdate(id, 0));

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
    }

    function test_pushRoll_whenPushedRepeatedly_shouldAccumulate() public {
        uint16 id = _list();

        _roll(id, 3e18);
        _roll(id, -0.5e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 2.5e18);
        assertEq(s.accShort, -2.5e18);
    }

    function test_pushRoll_whenSplitFactorAboveOne_shouldScaleUp() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 2e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, 2.5e18, 5e18, -5e18);
        marketRegistry.pushRoll(rollUpdate(id, 2.5e18));
        vm.stopPrank();

        // rollPerUnit × S / 1e18: the per-current-unit roll doubles per base unit
        assertEq(marketRegistry.stateOf(id).accLong, 5e18);
        assertEq(marketRegistry.stateOf(id).accShort, -5e18);
    }

    function test_pushRoll_whenSplitFactorBelowOne_shouldScaleDown() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18);
        marketRegistry.pushRoll(rollUpdate(id, 2.5e18));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 1.25e18);
        assertEq(marketRegistry.stateOf(id).accShort, -1.25e18);
    }

    function test_pushRoll_whenAmountNotExact_shouldFloorEachSideOnItsOwn() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18); // S = 0.5e18

        // 1 × 0.5e18 / 1e18 is half a wei: the long credit truncates to 0, the short debit
        // floors to −1, so the two deltas are not mirror images
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, 1, 0, -1);
        marketRegistry.pushRoll(rollUpdate(id, 1));
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, -1);

        // the same on the other side: the long debit floors, the short credit truncates
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(id, -1, -1, 0);
        marketRegistry.pushRoll(rollUpdate(id, -1));
        vm.stopPrank();
        assertEq(marketRegistry.stateOf(id).accLong, -1);
        assertEq(marketRegistry.stateOf(id).accShort, -1);
    }

    function test_pushRoll_whenMarketsBatched_shouldApplyEachEntryAndEmit() public {
        uint16 idA = _list();
        uint16 idB = _list();

        IMarketRegistry.RollUpdate[] memory updates = new IMarketRegistry.RollUpdate[](2);
        updates[0] = IMarketRegistry.RollUpdate(idA, 1e18);
        updates[1] = IMarketRegistry.RollUpdate(idB, -2e18);
        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(idA, 1e18, 1e18, -1e18);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.RollPushed(idB, -2e18, -2e18, 2e18);
        marketRegistry.pushRoll(updates);

        assertEq(marketRegistry.stateOf(idA).accLong, 1e18);
        assertEq(marketRegistry.stateOf(idA).accShort, -1e18);
        assertEq(marketRegistry.stateOf(idB).accLong, -2e18);
        assertEq(marketRegistry.stateOf(idB).accShort, 2e18);
    }

    function test_pushRoll_whenUnlistedMarketInBatch_shouldRevertWholeBatch() public {
        uint16 idA = _list();
        uint16 delisted = _delist();

        IMarketRegistry.RollUpdate[] memory updates = new IMarketRegistry.RollUpdate[](2);
        updates[0] = IMarketRegistry.RollUpdate(idA, 1e18);
        updates[1] = IMarketRegistry.RollUpdate(9, 1e18);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushRoll(updates);

        updates[1] = IMarketRegistry.RollUpdate(delisted, 1e18);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, delisted));
        marketRegistry.pushRoll(updates);
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(idA).accLong, 0);
        assertEq(marketRegistry.stateOf(idA).accShort, 0);
    }

    function test_pushRoll_whenMarketPausedOrReduceOnly_shouldStillApply() public {
        uint16 idA = _list();
        uint16 idB = _list();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(idA));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(idB, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        _roll(idA, 1e18);
        _roll(idB, 1e18);

        assertEq(marketRegistry.stateOf(idA).accLong, 1e18);
        assertEq(marketRegistry.stateOf(idB).accLong, 1e18);
    }

    function test_pushRoll_whenFundingAlreadyPushed_shouldAddIntoTheSameIndex() public {
        uint16 id = _list();
        _funding(id, 0.0001e18, 0, MARK); // longs +0.20, shorts −0.20

        _roll(id, 3e18);

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 3.2e18);
        assertEq(s.accShort, -3.2e18);
    }

    function test_pushRoll_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushRoll(rollUpdate(id, 1e18));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushRoll(rollUpdate(id, 1e18));
    }

    function test_pushRoll_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushRoll(rollUpdate(9, 1e18));
    }

    function test_pushRoll_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, 1e18));
    }

    function test_pushRoll_whenAmountAboveCap_shouldRevert() public {
        uint16 id = _list();
        int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxRollPerUnit);
        assertEq(cap, 20e18); // 1% of the $2,000 stored mark

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, cap + 1));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, -cap - 1));
        vm.stopPrank();

        assertEq(marketRegistry.stateOf(id).accLong, 0);
    }

    function test_pushRoll_whenAmountAtCap_shouldPass() public {
        uint16 id = _list();
        int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxRollPerUnit);

        _roll(id, cap);
        assertEq(marketRegistry.stateOf(id).accLong, 20e18);
        assertEq(marketRegistry.stateOf(id).accShort, -20e18);

        _roll(id, -cap);
        assertEq(marketRegistry.stateOf(id).accLong, 0);
        assertEq(marketRegistry.stateOf(id).accShort, 0);
    }

    function test_pushRoll_whenCapLowered_shouldBoundAtTheNewCap() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps = accrualCeilings();
        caps.maxRollPerUnit = 0.001e18; // 0.1% of the stored mark: $2 per unit
        vm.prank(riskAdmin);
        marketRegistry.setAccrualCaps(id, caps);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, 2e18 + 1));

        _roll(id, 2e18);
        assertEq(marketRegistry.stateOf(id).accLong, 2e18);
    }

    function test_pushRoll_whenMarkMoves_shouldBoundAtTheStoredMark() public {
        uint16 id = _list();

        // a touch at $4,000 doubles the bound to $40 per unit
        vm.prank(positionManager);
        _updateBook(id, _delta(0, 0, 0, 0, 0), 4000e18);
        assertEq(marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxRollPerUnit), 40e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, 40e18 + 1));

        _roll(id, 40e18);
        assertEq(marketRegistry.stateOf(id).accLong, 40e18);
    }

    function test_pushRoll_whenSplitApplied_shouldBoundAtTheCurrentScaleMark() public {
        uint16 id = _list();

        // a 2-for-1 split halves the mark per current unit, and the bound with it: $10
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);
        assertEq(marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxRollPerUnit), 10e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, 10e18 + 1));

        // $10 per current unit is $20 per base unit, the same cash as before the split
        _roll(id, 10e18);
        assertEq(marketRegistry.stateOf(id).accLong, 20e18);
    }

    function test_pushRoll_whenNoMarkStored_shouldRejectAnyAmount() public {
        uint16 id = _listFresh();

        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, 1));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, id));
        marketRegistry.pushRoll(rollUpdate(id, -1));
        // a zero roll is inside a zero bound
        marketRegistry.pushRoll(rollUpdate(id, 0));
        vm.stopPrank();
    }

    function test_pushRoll_whenOpenInterestHeld_shouldChargeBothSidesUnits() public {
        uint16 id = _list();
        _openTenLongFourShort(id);

        // 0.5 per unit: 10 × 0.5 owed to the longs against 4 × 0.5 owed by the shorts
        _roll(id, 0.5e18);
        assertEq(_bookValueWad(), -3e18);
        _assertBookValueMatchesState();
    }
}
