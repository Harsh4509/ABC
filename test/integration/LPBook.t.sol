// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {MarketQuote} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";

/// @notice The LP's book value against the traders' values as Margin sees them at the
///         marks the registry holds: the two sum to zero up to the per-leg rounding Margin
///         applies against the trader. One rounding on the price, one on the accrual, and
///         one on the book's own read: −(2 × legs + 1) ≤ Σ trader value + book value ≤ 0.
///         Two markets, funding, a roll, a borrow, a dividend and a split in between; marks arrive
///         through trades and through the LPEquity role.
contract LPBookTest is FullStackTestBase {
    address internal lpEquity = makeAddr("lpEquity");
    bytes32 internal SUB3;

    function setUp() public override {
        super.setUp();
        marketRegistry.setLPEquity(lpEquity);
        SUB3 = _openSub(alice);
    }

    function test_bookValue_whenMarksArriveThroughTradesAndPushes_shouldOffsetMarginValuesWithinRounding() public {
        // three books: a long and a short on MKT, a long on MKT2; each trade marks its market
        _trade(SUB, MKT, 10e18, 5000e6, _bundle2(MARK, MARK, 365e18, 365e18));
        _trade(SUB2, MKT, -4e18, 2000e6, _bundle2(MARK, MARK, 365e18, 365e18));
        _trade(SUB3, MKT2, 100e18, 8000e6, _bundle2(MARK, MARK, 365e18, 365e18));
        assertEq(_storedMark(MKT), MARK);
        assertEq(_storedMark(MKT2), 365e18);
        _assertBookOffsetsMargin(3);

        // a push moves both markets
        _applyMarks(2100e18, 380e18);
        _assertBookOffsetsMargin(3);

        // funding, a roll, a borrow and a dividend land on MKT, a trade on MKT2 carries a new
        // mark for it only; MKT's book sees the entries at its next mark
        vm.warp(vm.getBlockTimestamp() + 1000);
        _pushFunding(MKT, -0.001e18, 2100e18);
        _pushRoll(MKT, 3e18);
        _pushBorrow(MKT, -0.0005e18, 2100e18);
        _pushDividend(MKT, 1e18, -2e18);
        _trade(SUB3, MKT2, -30e18, 0, _bundle2(2100e18, 2100e18, 390e18, 390e18));
        assertEq(_storedMark(MKT), 2100e18);
        assertEq(_storedMark(MKT2), 390e18);

        // a push older than the trade's bundle is skipped for MKT2 and applied for MKT
        vm.startPrank(lpEquity);
        assertTrue(
            marketRegistry.applyMark(
                MKT, IMarketRegistry.Mark({price: 2050e18, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp()) - 1})
            )
        );
        assertFalse(
            marketRegistry.applyMark(
                MKT2, IMarketRegistry.Mark({price: 370e18, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp()) - 1})
            )
        );
        vm.stopPrank();
        assertEq(_storedMark(MKT), 2050e18);
        assertEq(_storedMark(MKT2), 390e18);
        _assertBookOffsetsMargin(3);

        // a split on MKT and a catch-up touch on one of its two records
        marketRegistry.pushSplit(MKT, 2e18);
        _trade(SUB, MKT, -1e18, 0, _bundle2(1025e18, 1025e18, 390e18, 390e18));
        assertEq(_storedMark(MKT), 1025e18);
        _assertBookOffsetsMargin(3);

        // the short closes at a new mark, the longs stay
        _trade(SUB2, MKT, CLOSE_ALL, 0, _bundle2(1030e18, 1030e18, 390e18, 390e18));
        _applyMarks(1030e18, 395e18);
        _assertBookOffsetsMargin(2);

        // everything closes: an empty book is worth nothing
        _trade(SUB, MKT, CLOSE_ALL, 0, _bundle2(1030e18, 1030e18, 395e18, 395e18));
        _trade(SUB3, MKT2, CLOSE_ALL, 0, _bundle2(1030e18, 1030e18, 395e18, 395e18));
        assertEq(marketRegistry.bookValue(), 0);
    }

    /// @dev Funds `account` with `collateral` when nonzero, then signs and fills a market order
    ///      on `marketId` in full, at the current split scale.
    function _trade(bytes32 account, uint16 marketId, int256 size, int256 collateral, PriceBundle memory b) internal {
        TradeIntent memory o = _intentAs(account, size, collateral);
        o.marketId = marketId;
        uint256 fill = size == CLOSE_ALL
            ? SignedMath.abs(_splitAdjustedSize(account, marketId))
            : SignedMath.abs(size) * marketRegistry.splitFactorOf(marketId) / o.sAtCreation;
        _exec(_signAs(TRADER_PK, o), b, fill);
    }

    function _splitAdjustedSize(bytes32 account, uint16 marketId) internal view returns (int256 size) {
        (size,) = positionManager.splitAdjustedPosition(account, marketId);
    }

    /// @dev Applies one mark per market at the current timestamp, through the LPEquity role.
    function _applyMarks(uint192 markA, uint192 markB) internal {
        vm.startPrank(lpEquity);
        marketRegistry.applyMark(
            MKT, IMarketRegistry.Mark({price: markA, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
        marketRegistry.applyMark(
            MKT2, IMarketRegistry.Mark({price: markB, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
        vm.stopPrank();
    }

    /// @dev The market's stored mark at the current split scale.
    function _storedMark(uint16 marketId) internal view returns (uint192) {
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(marketId);
        return uint192(uint256(s.markValue) / s.splitFactor);
    }

    /// @dev Sums the three subaccounts' leg values as Margin reports them at the stored marks
    ///      and checks the book value offsets them within the rounding bound.
    function _assertBookOffsetsMargin(uint256 legs) internal view {
        MarketQuote[] memory quotes = _mktQuotes2(_storedMark(MKT), 0, _storedMark(MKT2), 0);
        int256 traders;
        bytes32[3] memory subs = [SUB, SUB2, SUB3];
        for (uint256 i; i < 3; ++i) {
            if (positionManager.countOf(subs[i]) == 0) continue;
            int256 equity = margin.state(subs[i], quotes).equity;
            traders += equity - ScaleLib.toSignedWad(am.balanceOf(subs[i]));
        }
        int256 book = CashLib.floorDiv(marketRegistry.bookValue(), int256(marketRegistry.BOOK_SCALE()));
        int256 gap = traders + book;
        assertLe(gap, 0);
        assertGe(gap, -int256(2 * legs + 1));
    }
}
