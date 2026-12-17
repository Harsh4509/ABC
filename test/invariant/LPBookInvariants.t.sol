// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {Test} from "forge-std/Test.sol";

import {AccountManager} from "src/AccountManager.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {MarketQuote} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {PositionBookLib} from "src/libraries/PositionBookLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {RegistryViews} from "../helpers/RegistryViews.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {LPBookHandler} from "./handlers/LPBookHandler.sol";

using RegistryViews for MarketRegistry;

/// @notice The LP's book, equity and rounds on the real stack under random trades, marks, rate moves of a foreign quote currency,
///         accrual entries, adjustments, splits, pauses, liquidations, backstops, force closes, realizes
///         and LP withdrawals driven by LPBookHandler.
contract LPBookInvariantsTest is Test {
    LPBookHandler internal handler;
    AccountManager internal am;
    MarketRegistry internal marketRegistry;
    PositionManager internal positionManager;
    Margin internal margin;
    MockERC20 internal token;

    /// @dev One market's live records summed, with the accrual each record is owed.
    struct MarketSums {
        PositionBookLib.Footprint footprint;
        int256 accrued; // Σ base units × (index − snapshot), units × index
        int256 pending; // Σ pendingCashflow, wad
        uint256 legs;
        uint256 slack; // Σ per record of the split dust, wei
        bool caughtUp; // every record sits at the current split factor
    }

    function setUp() public {
        handler = new LPBookHandler();
        am = AccountManager(handler.accountManager());
        marketRegistry = MarketRegistry(handler.registry());
        positionManager = PositionManager(handler.positions());
        margin = Margin(handler.marginContract());
        token = MockERC20(handler.collateral());

        bytes4[] memory selectors = new bytes4[](23);
        selectors[0] = handler.fund.selector;
        selectors[1] = handler.fundLP.selector;
        selectors[2] = handler.trade.selector;
        selectors[3] = handler.movePrice.selector;
        selectors[4] = handler.pushMarks.selector;
        selectors[5] = handler.pushFunding.selector;
        selectors[6] = handler.pushRoll.selector;
        selectors[7] = handler.pushBorrow.selector;
        selectors[8] = handler.pushDividend.selector;
        selectors[9] = handler.pushSplit.selector;
        selectors[10] = handler.catchUp.selector;
        selectors[11] = handler.warp.selector;
        selectors[12] = handler.toggleStatus.selector;
        selectors[13] = handler.tryLiquidate.selector;
        selectors[14] = handler.tryBackstop.selector;
        selectors[15] = handler.tryForceClose.selector;
        selectors[16] = handler.lpWithdraw.selector;
        selectors[17] = handler.trade.selector;
        selectors[18] = handler.withdrawMax.selector;
        selectors[19] = handler.moveFx.selector;
        selectors[20] = handler.moveFx.selector;
        selectors[21] = handler.adjustAccrual.selector;
        selectors[22] = handler.realize.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// B1 — each side's open interest equals the base units of the live records.
    function invariant_OpenInterestEqualsRecords() public view {
        for (uint256 i; i < handler.marketCount(); ++i) {
            uint16 market = handler.markets(i);
            MarketSums memory sums = _sumsOf(market);
            (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(market);
            assertEq(longOi, sums.footprint.baseLong, "long OI off the records");
            assertEq(shortOi, sums.footprint.baseShort, "short OI off the records");
        }
    }

    /// B2 — each market's unrealized PnL equals the term rebuilt from the stored open interest and
    ///      mark and the live records' cost bases, in the quote currency; and the book value
    ///      equals the sum over markets of minus that PnL in USD at the stored fx plus the
    ///      accrual term rebuilt from the stored indices and the records' snapshots. Exact: no
    ///      sequence of trades, marks, rate moves, pushes and splits makes the running totals
    ///      drift from a recompute.
    function invariant_BookValueEqualsRecords() public view {
        int256 total;
        for (uint256 i; i < handler.marketCount(); ++i) {
            uint16 market = handler.markets(i);
            MarketSums memory sums = _sumsOf(market);
            IMarketRegistry.MarketState memory s = marketRegistry.stateOf(market);
            int256 oiLong = int256(uint256(s.openInterestLong));
            int256 oiShort = int256(uint256(s.openInterestShort));
            int256 unrealizedPnl = (oiLong - oiShort) * int256(uint256(s.markValue)) - sums.footprint.costBasis * 1e18;
            assertEq(s.unrealizedPnl, unrealizedPnl, "unrealized PnL off the records");
            total += CashLib.toUsd(-unrealizedPnl, s.fx)
            - (oiLong * s.accLong - sums.footprint.accrualLong + oiShort * s.accShort - sums.footprint.accrualShort)
            * 1e18;
        }
        assertEq(marketRegistry.bookValue(), total, "book value off the records");
    }

    /// B3 — the accrual the records are owed, as the touches would settle it, matches the
    ///      exact sum within one wei per record.
    function invariant_PendingCashflowMatchesIndices() public view {
        for (uint256 i; i < handler.marketCount(); ++i) {
            MarketSums memory sums = _sumsOf(handler.markets(i));
            int256 exact = CashLib.floorDiv(sums.accrued, 1e18);
            assertLe(sums.pending, exact, "pending above the exact accrual");
            assertGe(sums.pending, exact - int256(sums.legs), "pending more than a wei per record below");
        }
    }

    /// B4 — at the stored marks and fx the traders' values and the floored book value offset
    ///      each other, once every record is caught up on its split. Margin rounds each leg
    ///      against the trader three times: the price value in the quote currency, its
    ///      conversion to USD, and the accrual. The first two together lose less than
    ///      fx / 1e18 + 1 wei of USD, so at most ceil(fx / 1e18) whole wei; with the accrual a
    ///      leg is short by at most ceil(fx / 1e18) + 1, which is 2 at fx = 1e18 as before fx
    ///      existed. A split leaves
    ///      dust per record in the quote currency too: base units are floored, worth up to the
    ///      mark at the base scale in wei, and the stored mark read back at the current scale is
    ///      floored, worth up to the size in wei. Both convert at the market's stored fx.
    function invariant_BookOffsetsTraderValues() public view {
        uint256 rounding;
        uint256 slack;
        for (uint256 i; i < handler.marketCount(); ++i) {
            MarketSums memory sums = _sumsOf(handler.markets(i));
            if (!sums.caughtUp) return;
            uint256 fxWei = Math.ceilDiv(marketRegistry.stateOf(handler.markets(i)).fx, 1e18);
            rounding += sums.legs * (fxWei + 1);
            slack += sums.slack * fxWei;
        }
        MarketQuote[] memory quotes = handler.storedQuotes();
        int256 traders;
        for (uint256 i; i < handler.subCount(); ++i) {
            bytes32 sub = handler.subs(i);
            if (positionManager.countOf(sub) == 0) continue;
            traders += margin.state(sub, quotes).equity - ScaleLib.toSignedWad(am.balanceOf(sub));
        }
        int256 book = CashLib.floorDiv(marketRegistry.bookValue(), int256(marketRegistry.BOOK_SCALE()));
        int256 gap = traders + book;
        assertLe(gap, int256(slack), "book overstates the LP beyond split dust");
        assertGe(gap, -int256(rounding + 1 + slack), "book understates the LP beyond rounding");
    }

    /// B5 — the equity view is the LP's ledger balance plus the floored book value.
    function invariant_EquityIsBalancePlusBook() public view {
        int256 balance = ScaleLib.toSignedWad(am.balanceOf(am.lpAccount()));
        int256 book = CashLib.floorDiv(marketRegistry.bookValue(), int256(marketRegistry.BOOK_SCALE()));
        assertEq(handler.lpEquity().equity(), balance + book, "equity off the ledger and book");
    }

    /// B6 — a complete round certifies every listed market's stored mark to be at least as
    ///      fresh as its oldest bundle, and the round's own bookkeeping stays inside the window.
    function invariant_CompleteRoundCertifiesEveryMark() public view {
        ILPEquity.Round memory round = handler.lpEquity().currentRound();
        assertLe(round.oldest, round.newest, "round ends out of order");
        if (round.id != 0) assertLe(round.newest - round.oldest, handler.lpEquity().window(), "round past the window");
        assertLe(round.covered, marketRegistry.listedCount(), "round covered more than listed");

        uint64 floor = handler.lpEquity().completeAt();
        if (floor == 0) return;
        for (uint256 i; i < handler.marketCount(); ++i) {
            assertGe(marketRegistry.stateOf(handler.markets(i)).markAt, floor, "complete round with a stale mark");
        }
    }

    /// B7 — token-conservative accounting: the trader's main, the subs, the LP and the fee
    ///      account sum to the ledger total, which equals the escrowed tokens.
    function invariant_LedgerConservation() public view {
        int256 total = am.balanceOf(bytes32(uint256(uint160(handler.trader())) << 96)) + am.balanceOf(am.lpAccount());
        for (uint256 i; i < handler.subCount(); ++i) {
            total += am.balanceOf(handler.subs(i));
        }
        assertEq(total, int256(am.totalDeposits()), "ledger conservation violated");
        assertEq(token.balanceOf(address(am)), am.totalDeposits(), "escrow/ledger mismatch");
    }

    /// B8 — postconditions the handler checked on its own success paths, and the stored
    ///      markAt never moving backwards.
    function invariant_NoRecordedViolations() public view {
        assertFalse(handler.violated(), handler.violationReason());
    }

    /// @dev Sums the live records of one market across the handler's subs.
    function _sumsOf(uint16 market) internal view returns (MarketSums memory sums) {
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(market);
        uint192 markValue = marketRegistry.stateOf(market).markValue;
        sums.caughtUp = true;
        for (uint256 i; i < handler.subCount(); ++i) {
            bytes32 sub = handler.subs(i);
            (IPositionManager.Position memory pos,) = positionManager.positionOf(sub, market);
            if (pos.size == 0) continue;
            PositionBookLib.Footprint memory f = PositionBookLib.footprintOf(pos);
            sums.footprint.baseLong += f.baseLong;
            sums.footprint.baseShort += f.baseShort;
            sums.footprint.costBasis += f.costBasis;
            sums.footprint.accrualLong += f.accrualLong;
            sums.footprint.accrualShort += f.accrualShort;
            int256 base = int256(f.baseLong + f.baseShort);
            int256 index = pos.size > 0 ? accrual.indexLong : accrual.indexShort;
            sums.accrued += base * (index - pos.accrualSnapshot);
            sums.pending += positionManager.pendingCashflow(sub, market);
            ++sums.legs;
            sums.slack += uint256(markValue) / 1e36 + uint256(SignedMath.abs(pos.size)) / 1e18 + 2;
            if (pos.splitFactorSnapshot != accrual.splitFactor) sums.caughtUp = false;
        }
    }
}
