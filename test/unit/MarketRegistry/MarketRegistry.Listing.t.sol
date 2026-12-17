// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {
    MAX_BORROW_RATE,
    MAX_COMMISSION,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_LIQ_PENALTY,
    MAX_ROLL_PER_UNIT
} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.listMarket and the market lifecycle: status changes, pauses and the
///         listed and status views.
contract MarketRegistryListingTest is MarketRegistryTestBase {
    function test_listMarket_whenCallerNotRiskAdmin_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.listMarket(_cfg());

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.listMarket(_cfg());
    }

    function test_listMarket_whenCalledRepeatedly_shouldAssignMonotonicIdsFromOne() public {
        assertEq(_list(), 1);
        assertEq(_list(), 2);
        assertEq(_list(), 3);
        assertEq(marketRegistry.marketCount(), 3);
        assertEq(marketRegistry.listedCount(), 3);
        uint16[] memory ids = marketRegistry.allMarketIds();
        assertEq(ids.length, 3);
        assertEq(ids[0], 1);
        assertEq(ids[1], 2);
        assertEq(ids[2], 3);
        assertEq(marketRegistry.nextMarketId(), 4);
    }

    function test_listMarket_whenConfigValid_shouldStoreConfigAndForceActiveStatus() public {
        IMarketRegistry.MarketConfig memory c = _cfg();

        vm.prank(riskAdmin);
        uint16 id = marketRegistry.listMarket(c);

        IMarketRegistry.MarketConfig memory got = marketRegistry.configOf(id);
        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.ACTIVE));
        assertEq(got.imrFraction, c.imrFraction);
        assertEq(got.mmrFactor, c.mmrFactor);
        assertEq(got.bmrFactor, c.bmrFactor);
        assertEq(got.liqPenaltyRate, c.liqPenaltyRate);
        assertEq(got.maxCommission, c.maxCommission);
        assertEq(got.maxOINotionalLong, c.maxOINotionalLong);
        assertEq(got.maxOINotionalShort, c.maxOINotionalShort);
        assertEq(got.name, c.name);

        assertTrue(marketRegistry.isListed(id));
        assertTrue(marketRegistry.allowsNewRisk(id));
        assertTrue(marketRegistry.allowsTrading(id));
    }

    function test_listMarket_whenCalled_shouldEmitMarketListed() public {
        IMarketRegistry.MarketConfig memory c = _cfg();

        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MarketListed(1, c);
        _list();
    }

    function test_listMarket_whenCalled_shouldInitializeSplitFactorAndZeroIndices() public {
        uint16 id = _listFresh();

        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.splitFactor, 1e18);
        assertEq(s.accLong, 0);
        assertEq(s.accShort, 0);
        assertEq(s.openInterestLong, 0);
        assertEq(s.openInterestShort, 0);
        assertEq(s.markValue, 0);
        assertEq(s.markAt, 0);
    }

    function test_listMarket_whenRiskParamsInvalid_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.imrFraction = uint64(MarginRiskLib.MIN_IMR - 1);
        _expectListRevert(c, IMarketRegistry.InvalidRiskParams.selector);

        c = _cfg();
        c.imrFraction = uint64(MarginRiskLib.MAX_IMR + 1);
        _expectListRevert(c, IMarketRegistry.InvalidRiskParams.selector);

        c = _cfg();
        c.mmrFactor = uint64(MarginRiskLib.MIN_MMR_FACTOR - 1);
        _expectListRevert(c, IMarketRegistry.InvalidRiskParams.selector);

        c = _cfg();
        c.bmrFactor = uint64(MarginRiskLib.MIN_BMR_FACTOR - 1);
        _expectListRevert(c, IMarketRegistry.InvalidRiskParams.selector);

        c = _cfg();
        c.bmrFactor = c.mmrFactor + 1;
        _expectListRevert(c, IMarketRegistry.InvalidRiskParams.selector);
    }

    function test_listMarket_whenNameEmpty_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.name = "";
        _expectListRevert(c, IMarketRegistry.EmptyMarketName.selector);
    }

    function test_listMarket_whenParamAboveBounds_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.liqPenaltyRate = uint64(MAX_LIQ_PENALTY + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);

        c = _cfg();
        c.maxCommission = uint64(MAX_COMMISSION + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);
    }

    function test_listMarket_whenCommissionCapAboveMmr_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.imrFraction = 0.008e18;
        c.mmrFactor = 0.5e18; // MMR 0.4%, below MAX_COMMISSION
        c.maxCommission = 0.004e18 + 1;

        vm.prank(riskAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(IMarketRegistry.CommissionAboveMmr.selector, uint64(0.004e18 + 1), uint64(0.004e18))
        );
        marketRegistry.listMarket(c);

        c.maxCommission = 0.004e18;
        vm.prank(riskAdmin);
        uint16 id = marketRegistry.listMarket(c);
        assertEq(marketRegistry.maxCommissionOf(id), 0.004e18, "a cap equal to MMR lists");
    }

    function test_listMarket_whenAccrualCapAboveCeiling_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.accrualCaps.maxFundingRate = uint64(MAX_FUNDING_RATE + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);

        c = _cfg();
        c.accrualCaps.maxFundingMarkup = uint64(MAX_FUNDING_MARKUP + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);

        c = _cfg();
        c.accrualCaps.maxBorrowRate = uint64(MAX_BORROW_RATE + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);

        c = _cfg();
        c.accrualCaps.maxRollPerUnit = uint64(MAX_ROLL_PER_UNIT + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);

        c = _cfg();
        c.accrualCaps.maxDivPerUnit = uint64(MAX_DIV_PER_UNIT + 1);
        _expectListRevert(c, IMarketRegistry.ParamOutOfBounds.selector);
    }

    function test_listMarket_whenCalled_shouldStoreAccrualCaps() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.accrualCaps = IMarketRegistry.AccrualCaps(0.002e18, 0.0005e18, 0.003e18, 0.004e18, 0.01e18);

        vm.prank(riskAdmin);
        uint16 id = marketRegistry.listMarket(c);

        assertEq(abi.encode(marketRegistry.accrualCapsOf(id)), abi.encode(c.accrualCaps));
        assertEq(abi.encode(marketRegistry.configOf(id).accrualCaps), abi.encode(c.accrualCaps));
    }

    function test_setStatus_whenOwnerSetsAnyStatus_shouldUpdateStatusAndGates() public {
        uint16 id = _list();

        vm.startPrank(riskAdmin);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        assertFalse(marketRegistry.allowsNewRisk(id));
        assertTrue(marketRegistry.allowsTrading(id));

        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.PAUSED);
        assertFalse(marketRegistry.allowsTrading(id));
        assertTrue(marketRegistry.isListed(id));

        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.ACTIVE);
        assertTrue(marketRegistry.allowsNewRisk(id));
        vm.stopPrank();
    }

    function test_setStatus_whenTransitionInvalid_shouldRevert() public {
        uint16 id = _list();

        // same-status and NONE are invalid transitions
        vm.prank(riskAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMarketRegistry.InvalidStatusTransition.selector,
                IMarketRegistry.MarketStatus.ACTIVE,
                IMarketRegistry.MarketStatus.ACTIVE
            )
        );
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.ACTIVE);

        vm.prank(riskAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IMarketRegistry.InvalidStatusTransition.selector,
                IMarketRegistry.MarketStatus.ACTIVE,
                IMarketRegistry.MarketStatus.NONE
            )
        );
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.NONE);
    }

    function test_setStatus_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        // terminal: no status transition out, ever
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.ACTIVE);

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.PAUSED);

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);
    }

    function test_setStatus_whenDelistingWithLivePositions_shouldRevert() public {
        uint16 id = _list();
        vm.prank(positionManager);
        marketRegistry.updateBook(
            id,
            IMarketRegistry.BookDelta(0, 0, 0, 0, 0, 3),
            IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketHasPositions.selector, id, uint256(3)));
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.DELISTED);
    }

    function test_setStatus_whenDelistingEmptyMarket_shouldDelist() public {
        uint16 id = _list();
        assertEq(marketRegistry.listedCount(), 1);

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true, address(marketRegistry));
        emit IMarketRegistry.StatusSet(id, IMarketRegistry.MarketStatus.ACTIVE, IMarketRegistry.MarketStatus.DELISTED);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.DELISTED);
        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.DELISTED));
        // the lifetime count keeps the tombstone, the listed count drops it
        assertEq(marketRegistry.marketCount(), 1);
        assertEq(marketRegistry.listedCount(), 0);
    }

    function test_setStatus_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setStatus(9, IMarketRegistry.MarketStatus.REDUCE_ONLY);
    }

    function test_setStatus_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();

        // neither the owner nor the operator: the operator pauses through pauseMarkets instead
        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        vm.prank(operator);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);
    }

    function test_pauseMarket_whenMarketActive_shouldPauseAndEmit() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.StatusSet(id, IMarketRegistry.MarketStatus.ACTIVE, IMarketRegistry.MarketStatus.PAUSED);
        marketRegistry.pauseMarkets(marketIds(id));

        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.PAUSED));
        assertFalse(marketRegistry.allowsNewRisk(id));
        assertFalse(marketRegistry.allowsTrading(id));
        assertTrue(marketRegistry.isListed(id));

        // unpausing is the risk admin explicitly choosing the resume status
        vm.prank(riskAdmin);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        assertTrue(marketRegistry.allowsTrading(id));
        assertFalse(marketRegistry.allowsNewRisk(id));
    }

    function test_pauseMarket_whenMarketReduceOnly_shouldPause() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(id));
        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.PAUSED));
        assertFalse(marketRegistry.allowsTrading(id));
    }

    function test_pauseMarket_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        // operator only: rando AND owner are rejected (the risk admin pauses via setStatus)
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pauseMarkets(marketIds(id));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pauseMarkets(marketIds(id));
    }

    function test_pauseMarket_whenAlreadyPaused_shouldSkipWithoutEvent() public {
        uint16 id = _list();

        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(id));

        vm.recordLogs();
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(id));
        assertEq(vm.getRecordedLogs().length, 0, "no StatusSet on a paused market");
        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.PAUSED));
    }

    function test_pauseMarkets_whenBatched_shouldPauseEachAndSkipThePaused() public {
        uint16 a = _list();
        uint16 b = _list();
        uint16 c = _list();
        vm.prank(riskAdmin);
        marketRegistry.setStatus(b, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(c));

        uint16[] memory ids = new uint16[](3);
        (ids[0], ids[1], ids[2]) = (a, b, c);
        vm.expectEmit(true, false, false, true, address(marketRegistry));
        emit IMarketRegistry.StatusSet(a, IMarketRegistry.MarketStatus.ACTIVE, IMarketRegistry.MarketStatus.PAUSED);
        vm.expectEmit(true, false, false, true, address(marketRegistry));
        emit IMarketRegistry.StatusSet(b, IMarketRegistry.MarketStatus.REDUCE_ONLY, IMarketRegistry.MarketStatus.PAUSED);
        vm.prank(operator);
        marketRegistry.pauseMarkets(ids);

        for (uint256 i; i < ids.length; ++i) {
            assertEq(uint8(marketRegistry.statusOf(ids[i])), uint8(IMarketRegistry.MarketStatus.PAUSED));
        }
    }

    function test_pauseMarkets_whenAnyMarketUnlisted_shouldRevertWholeBatch() public {
        uint16 a = _list();
        uint16[] memory ids = new uint16[](2);
        (ids[0], ids[1]) = (a, 9);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pauseMarkets(ids);
        assertEq(uint8(marketRegistry.statusOf(a)), uint8(IMarketRegistry.MarketStatus.ACTIVE));
    }

    function test_pauseMarket_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pauseMarkets(marketIds(id));
    }

    function test_pauseMarket_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pauseMarkets(marketIds(9));
    }

    function test_listMarket_whenSizeRulesGiven_shouldStoreThem() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.stepSize = 0.01e18;
        c.minSize = 0.05e18;

        vm.prank(riskAdmin);
        uint16 id = marketRegistry.listMarket(c);

        (uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(id);
        assertEq(stepSize, 0.01e18);
        assertEq(minSize, 0.05e18);
        IMarketRegistry.MarketConfig memory got = marketRegistry.configOf(id);
        assertEq(got.stepSize, 0.01e18);
        assertEq(got.minSize, 0.05e18);
    }

    function test_listMarket_whenMinSizeNotMultipleOfStepSize_shouldRevert() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.stepSize = 0.01e18;
        c.minSize = 0.055e18;
        _expectListRevert(c, IMarketRegistry.InvalidSizeRules.selector);
    }

    function test_listMarket_whenNoStepSize_shouldAcceptAnyMinSize() public {
        IMarketRegistry.MarketConfig memory c = _cfg();
        c.minSize = 0.055e18;

        vm.prank(riskAdmin);
        uint16 id = marketRegistry.listMarket(c);

        (uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(id);
        assertEq(stepSize, 0);
        assertEq(minSize, 0.055e18);
    }

    function test_isListed_whenMarketNeverListed_shouldReturnFalse() public view {
        assertFalse(marketRegistry.isListed(0));
        assertFalse(marketRegistry.isListed(99));
    }

    function test_isListed_whenMarketDelisted_shouldReturnFalse() public {
        uint16 id = _delist();

        // a delisted market is not a market anymore
        assertFalse(marketRegistry.isListed(id));
        assertFalse(marketRegistry.allowsNewRisk(id));
        assertFalse(marketRegistry.allowsTrading(id));
    }

    function test_statusOf_whenMarketDelisted_shouldReturnDelisted() public {
        uint16 id = _delist();
        // the raw status stays readable on tombstones
        assertEq(uint8(marketRegistry.statusOf(id)), uint8(IMarketRegistry.MarketStatus.DELISTED));
    }

    function _expectListRevert(IMarketRegistry.MarketConfig memory c, bytes4 selector) internal {
        vm.prank(riskAdmin);
        vm.expectRevert(selector);
        marketRegistry.listMarket(c);
    }
}
