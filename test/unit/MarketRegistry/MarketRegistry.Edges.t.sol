// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {
    IMarketRegistry,
    MAX_BORROW_RATE,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_LIQ_PENALTY,
    MAX_ROLL_PER_UNIT
} from "src/interfaces/IMarketRegistry.sol";
import {TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";

/// @notice MarketRegistry edges the main suites leave open: the penalty ceiling is inclusive,
///         a batch of accrual pushes moves the book by the sum of what each push moves it by,
///         every combination of caps above their ceilings is refused, and the dividend,
///         adjustment and settle guards are checked on the inputs that separate their clauses.
contract MarketRegistryEdgesTest is FullStackTestBase {
    /* ------------------------------ ceilings ------------------------------ */

    function test_liqPenaltyRate_atTheCeiling_shouldBeAccepted() public {
        marketRegistry.setLiqPenaltyRate(MKT, uint64(MAX_LIQ_PENALTY));
        assertEq(marketRegistry.liqPenaltyOf(MKT), MAX_LIQ_PENALTY);

        IMarketRegistry.MarketConfig memory config = marketRegistry.configOf(MKT);
        config.liqPenaltyRate = uint64(MAX_LIQ_PENALTY);
        config.name = "CEIL/USD";
        uint16 id = marketRegistry.listMarket(config);
        assertEq(marketRegistry.liqPenaltyOf(id), MAX_LIQ_PENALTY);
    }

    /// @dev Every one of the 31 ways to set some caps above their ceilings is refused; all caps at
    ///      their ceilings are accepted.
    function test_setAccrualCaps_anyCapAboveItsCeiling_shouldRevert() public {
        for (uint256 mask; mask < 32; ++mask) {
            IMarketRegistry.AccrualCaps memory caps = IMarketRegistry.AccrualCaps({
                maxFundingRate: uint64(MAX_FUNDING_RATE + (mask & 1)),
                maxFundingMarkup: uint64(MAX_FUNDING_MARKUP + (mask >> 1 & 1)),
                maxBorrowRate: uint64(MAX_BORROW_RATE + (mask >> 2 & 1)),
                maxRollPerUnit: uint64(MAX_ROLL_PER_UNIT + (mask >> 3 & 1)),
                maxDivPerUnit: uint64(MAX_DIV_PER_UNIT + (mask >> 4 & 1))
            });
            if (mask != 0) vm.expectRevert(IMarketRegistry.ParamOutOfBounds.selector);
            marketRegistry.setAccrualCaps(MKT, caps);
        }
    }

    /* ------------------------------- guards ------------------------------- */

    /// @dev A negative long dividend is refused even when the pair would also sum above zero.
    function test_pushDividend_whenLongNegativeAndSumPositive_shouldRevert() public {
        _pushBothSides();
        IMarketRegistry.DividendUpdate[] memory u = new IMarketRegistry.DividendUpdate[](1);
        u[0] = IMarketRegistry.DividendUpdate(MKT, -1e18, 5e18);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.InvalidDividend.selector, MKT));
        marketRegistry.pushDividend(u);
    }

    /// @dev An adjustment that moves only the long index, downwards, is not empty.
    function test_adjustAccruals_whenOnlyLongFalls_shouldApply() public {
        IMarketRegistry.AccrualAdjustment[] memory a = new IMarketRegistry.AccrualAdjustment[](1);
        a[0] = IMarketRegistry.AccrualAdjustment(MKT, -1e18, 0, IMarketRegistry.AdjustmentTarget.FUNDING, "fix");
        int256 before = marketRegistry.stateOf(MKT).accLong;
        marketRegistry.adjustAccruals(a);
        assertEq(marketRegistry.stateOf(MKT).accLong, before - 1e18);
    }

    function test_settleBook_whenBothBasesRise_shouldRevert() public {
        IMarketRegistry.BookDelta memory d = IMarketRegistry.BookDelta(1, 1, 0, 0, 0, 0);
        vm.prank(address(positionManager));
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.SettleAddsBase.selector, MKT));
        marketRegistry.settleBook(MKT, d);
    }

    /* --------------------------- batched pushes --------------------------- */

    function test_pushRoll_batch_shouldMoveTheBookByTheSumOfItsPushes() public {
        _pushBothSides();
        IMarketRegistry.RollUpdate[] memory a = new IMarketRegistry.RollUpdate[](1);
        IMarketRegistry.RollUpdate[] memory b = new IMarketRegistry.RollUpdate[](1);
        IMarketRegistry.RollUpdate[] memory ab = new IMarketRegistry.RollUpdate[](2);
        a[0] = ab[0] = IMarketRegistry.RollUpdate(MKT, 3e18);
        b[0] = ab[1] = IMarketRegistry.RollUpdate(MKT2, 5e18);
        _assertBatchSums(
            abi.encodeCall(marketRegistry.pushRoll, (a)),
            abi.encodeCall(marketRegistry.pushRoll, (b)),
            abi.encodeCall(marketRegistry.pushRoll, (ab))
        );
    }

    function test_pushBorrow_batch_shouldMoveTheBookByTheSumOfItsPushes() public {
        _pushBothSides();
        IMarketRegistry.BorrowUpdate[] memory a = new IMarketRegistry.BorrowUpdate[](1);
        IMarketRegistry.BorrowUpdate[] memory b = new IMarketRegistry.BorrowUpdate[](1);
        IMarketRegistry.BorrowUpdate[] memory ab = new IMarketRegistry.BorrowUpdate[](2);
        a[0] = ab[0] = IMarketRegistry.BorrowUpdate(MKT, -0.001e18, MARK);
        b[0] = ab[1] = IMarketRegistry.BorrowUpdate(MKT2, -0.003e18, MARK);
        _assertBatchSums(
            abi.encodeCall(marketRegistry.pushBorrow, (a)),
            abi.encodeCall(marketRegistry.pushBorrow, (b)),
            abi.encodeCall(marketRegistry.pushBorrow, (ab))
        );
    }

    function test_pushDividend_batch_shouldMoveTheBookByTheSumOfItsPushes() public {
        _pushBothSides();
        IMarketRegistry.DividendUpdate[] memory a = new IMarketRegistry.DividendUpdate[](1);
        IMarketRegistry.DividendUpdate[] memory b = new IMarketRegistry.DividendUpdate[](1);
        IMarketRegistry.DividendUpdate[] memory ab = new IMarketRegistry.DividendUpdate[](2);
        a[0] = ab[0] = IMarketRegistry.DividendUpdate(MKT, 1e18, -2e18);
        b[0] = ab[1] = IMarketRegistry.DividendUpdate(MKT2, 3e18, -3e18);
        _assertBatchSums(
            abi.encodeCall(marketRegistry.pushDividend, (a)),
            abi.encodeCall(marketRegistry.pushDividend, (b)),
            abi.encodeCall(marketRegistry.pushDividend, (ab))
        );
    }

    /* ------------------------------- helpers ------------------------------ */

    /// @dev Longs of 10 and shorts of 4 on both markets, so no accrual nets to zero.
    function _pushBothSides() internal {
        bytes32 shortSub = _openSub(alice);
        _openOn(SUB, MKT, 10e18, 20_000e6);
        _openOn(SUB, MKT2, 10e18, 0);
        _openOn(shortSub, MKT, -4e18, 20_000e6);
        _openOn(shortSub, MKT2, -4e18, 0);
    }

    function _openOn(bytes32 account, uint16 id, int256 size, int256 collateral) internal {
        TradeIntent memory o = _intentAs({account: account, sizeDelta: size, collateral: collateral});
        o.marketId = id;
        _exec(_signAs(TRADER_PK, o), _bundle2(MARK, MARK, MARK, MARK), SignedMath.abs(size));
    }

    function _bookMove(bytes memory call_) internal returns (int256 moved) {
        uint256 snap = vm.snapshotState();
        int256 before = marketRegistry.bookValue();
        (bool ok,) = address(marketRegistry).call(call_);
        assertTrue(ok, "push failed");
        moved = marketRegistry.bookValue() - before;
        vm.revertToState(snap);
    }

    function _assertBatchSums(bytes memory a, bytes memory b, bytes memory ab) internal {
        int256 movedA = _bookMove(a);
        int256 movedB = _bookMove(b);
        assertNotEq(movedA, 0);
        assertNotEq(movedB, 0);
        assertEq(_bookMove(ab), movedA + movedB, "the batch moved the book by other than the sum");
    }
}
