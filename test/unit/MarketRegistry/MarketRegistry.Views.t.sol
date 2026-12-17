// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";

/// @notice MarketRegistry accrual views: accrualOf and accrualsOf.
contract MarketRegistryViewsTest is MarketRegistryTestBase {
    function test_accrualsOf_whenSeveralMarkets_shouldMatchAccrualOfInOrder() public {
        uint16 first = _list();
        uint16 second = _listFresh();
        _roll(first, 3e18);
        vm.prank(operator);
        marketRegistry.pushSplit(second, 2e18);

        uint16[] memory ids = new uint16[](2);
        ids[0] = second;
        ids[1] = first;
        IMarketRegistry.Accrual[] memory accruals = marketRegistry.accrualsOf(ids);

        assertEq(accruals.length, 2);
        for (uint256 i; i < 2; ++i) {
            IMarketRegistry.Accrual memory single = marketRegistry.accrualOf(ids[i]);
            assertEq(accruals[i].indexLong, single.indexLong);
            assertEq(accruals[i].indexShort, single.indexShort);
            assertEq(accruals[i].splitFactor, single.splitFactor);
        }
        assertEq(accruals[0].splitFactor, 2e18);
        assertEq(accruals[1].indexLong, 3e18);
    }

    function test_accrualsOf_whenMarketUnknown_shouldReturnZeros() public view {
        uint16[] memory ids = new uint16[](1);
        ids[0] = 9;
        IMarketRegistry.Accrual[] memory accruals = marketRegistry.accrualsOf(ids);

        assertEq(accruals[0].indexLong, 0);
        assertEq(accruals[0].indexShort, 0);
        assertEq(accruals[0].splitFactor, 0);
    }

    function test_accrualsOf_whenNoIds_shouldReturnEmpty() public view {
        assertEq(marketRegistry.accrualsOf(new uint16[](0)).length, 0);
    }

    function test_accrualOf_whenNothingPushed_shouldReturnZeroIndicesAndUnitSplit() public {
        uint16 id = _list();

        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, 0);
        assertEq(accrual.indexShort, 0);
        assertEq(accrual.splitFactor, 1e18);
    }

    function test_accrualOf_whenEveryPushLanded_shouldReturnCombinedIndices() public {
        uint16 id = _list();

        _roll(id, 3e18); // longs +3, shorts −3
        _funding(id, 0.0001e18, 0, MARK); // longs +0.20, shorts −0.20
        _borrow(id, -0.0001e18, MARK); // shorts −0.20
        _dividend(id, 0.1e18, -0.3e18); // longs +0.10, shorts −0.30

        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, 3.3e18);
        assertEq(accrual.indexShort, -3.7e18);
        assertEq(accrual.splitFactor, 1e18);
    }

    function test_accrualOf_whenSplitPushed_shouldReturnNewSplitFactorAndBaseUnitIndices() public {
        uint16 id = _list();

        _roll(id, 1e18);
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);

        // the split rescales nothing already in the indices
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, 1e18);
        assertEq(accrual.indexShort, -1e18);
        assertEq(accrual.splitFactor, 2e18);

        // a later roll per current unit lands doubled per base unit
        _roll(id, 1e18);
        accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, 3e18);
        assertEq(accrual.indexShort, -3e18);
    }

    function test_accrualOf_whenCallerAnyone_shouldReturnWithoutMutating() public {
        uint16 id = _list();
        _dividend(id, 2e18, -3e18);
        IMarketRegistry.MarketState memory before = marketRegistry.stateOf(id);

        vm.prank(rando);
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, 2e18);
        assertEq(accrual.indexShort, -3e18);

        IMarketRegistry.MarketState memory afterCall = marketRegistry.stateOf(id);
        assertEq(keccak256(abi.encode(afterCall)), keccak256(abi.encode(before)));
    }

    function test_accrualOf_whenMarketUnknown_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, 9));
        marketRegistry.accrualOf(9);
    }

    function test_accrualOf_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.accrualOf(id);
    }

    function test_accrualOf_whenAllPushesLanded_shouldMatchStoredState() public {
        uint16 id = _list();
        _roll(id, 3e18);
        _borrow(id, -0.0001e18, MARK);
        _dividend(id, 1e18, -2e18);
        vm.prank(operator);
        marketRegistry.pushSplit(id, 2e18);
        _funding(id, 0.0001e18, 0, 1000e18);

        _assertAccrualMatchesState(id);
    }

    function testFuzz_accrualOf_whenRandomSequence_shouldMatchStoredState(uint256 seed) public {
        uint16 id = _list();
        uint256 steps = bound(seed, 3, 8);
        for (uint256 i; i < steps; ++i) {
            _randomAccrualStep(id, uint256(keccak256(abi.encode(seed, i))));
            _assertAccrualMatchesState(id);
        }
    }
}
