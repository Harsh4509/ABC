// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry.pushSplit: split factors and how they rescale indices and open interest.
contract MarketRegistrySplitTest is MarketRegistryTestBase {
    function test_pushSplit_whenSizeRulesSet_shouldLeaveThemUnchanged() public {
        uint16 id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setSizeRules(id, 0.01e18, 0.05e18);
        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.1e18);

        (uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(id);
        assertEq(stepSize, 0.01e18);
        assertEq(minSize, 0.05e18);
    }

    // pushSplit

    function test_pushSplit_whenApplied_shouldScaleSplitFactorLeaveOiAndEmit() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        _updateOi(id, 10e18, 0, MARK);
        _updateOi(id, 0, 4e18, MARK);
        vm.stopPrank();

        vm.prank(operator);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.SplitPushed(id, 2e18, 2e18);
        marketRegistry.pushSplit(id, 2e18);

        // open interest is in base units: the split factor moves, the sums do not
        assertEq(marketRegistry.splitFactorOf(id), 2e18);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 10e18);
        assertEq(shortOi, 4e18);
    }

    function test_pushSplit_whenForwardSplitsCompound_shouldMultiplySplitFactor() public {
        uint16 id = _list();
        vm.prank(positionManager);
        _updateOi(id, 10e18, 0, MARK);

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 2e18);
        assertEq(marketRegistry.splitFactorOf(id), 2e18);
        marketRegistry.pushSplit(id, 2e18);
        assertEq(marketRegistry.splitFactorOf(id), 4e18);
        vm.stopPrank();

        (uint128 longOi,) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 10e18);
    }

    function test_pushSplit_whenReverseSplit_shouldReduceSplitFactorAndLeaveOi() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        _updateOi(id, 8e18, 0, MARK);
        _updateOi(id, 0, 4e18, MARK);
        vm.stopPrank();

        vm.prank(operator);
        marketRegistry.pushSplit(id, 0.25e18); // 4-to-1 reverse split

        assertEq(marketRegistry.splitFactorOf(id), 0.25e18);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 8e18);
        assertEq(shortOi, 4e18);
    }

    function test_pushSplit_whenForwardThenReverse_shouldRoundTripToOne() public {
        uint16 id = _list();
        vm.startPrank(positionManager);
        _updateOi(id, 10e18, 0, MARK);
        _updateOi(id, 0, 6e18, MARK);
        vm.stopPrank();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 4e18);
        marketRegistry.pushSplit(id, 0.25e18);
        vm.stopPrank();

        assertEq(marketRegistry.splitFactorOf(id), 1e18);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 10e18);
        assertEq(shortOi, 6e18);
    }

    function test_pushSplit_whenUnevenRatioOnOddOi_shouldLeaveOiUntouched() public {
        uint16 id = _list();
        vm.prank(positionManager);
        _updateOi(id, int256(10e18 + 1), 0, MARK); // odd wei

        vm.prank(operator);
        marketRegistry.pushSplit(id, 333_333_333_333_333_333); // one third: nothing to round here

        // no rescale happens on the sum; a position's own catch-up rounding reaches the sum
        // through its next delta
        assertEq(marketRegistry.splitFactorOf(id), 333_333_333_333_333_333);
        (uint128 longOi,) = marketRegistry.openInterestOf(id);
        assertEq(longOi, 10e18 + 1);
    }

    function test_pushSplit_whenApplied_shouldLeaveIndicesUntouched() public {
        uint16 id = _list();
        _roll(id, 3e18); // longs +3, shorts −3
        _funding(id, 0.0001e18, 0, MARK); // longs +0.20, shorts −0.20
        _borrow(id, -0.0001e18, MARK); // shorts −0.20

        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);

        // past charges are per base unit: only later pushes see the new S
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        assertEq(s.accLong, 3.2e18);
        assertEq(s.accShort, -3.4e18);
        assertEq(s.splitFactor, 2e18);
    }

    function test_pushSplit_whenRatioZero_shouldRevert() public {
        uint16 id = _list();

        vm.prank(operator);
        vm.expectRevert(IMarketRegistry.ZeroRatio.selector);
        marketRegistry.pushSplit(id, 0);
    }

    function test_pushSplit_whenRatioZerosSplitFactor_shouldRevert() public {
        uint16 id = _list();

        vm.startPrank(operator);
        marketRegistry.pushSplit(id, 0.5e18); // S = 0.5e18

        // 0.5e18 × 1 / 1e18 rounds to 0 — a corrupting ratio must be rejected
        vm.expectRevert(IMarketRegistry.ZeroRatio.selector);
        marketRegistry.pushSplit(id, 1);
        vm.stopPrank();
    }

    function test_pushSplit_whenCallerNotOperator_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperator.selector);
        marketRegistry.pushSplit(id, 2e18);
    }

    function test_pushSplit_whenMarketUnknown_shouldRevert() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.pushSplit(9, 2e18);
    }

    function test_pushSplit_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.pushSplit(id, 2e18);
    }
}
