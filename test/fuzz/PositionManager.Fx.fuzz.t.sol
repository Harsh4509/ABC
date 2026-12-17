// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {CashLib} from "src/libraries/CashLib.sol";

import {deployProxy} from "../helpers/Proxies.sol";

/// @notice Property tests for realized PnL and the registry's bookValue on a market quoted in another
///         currency, on the real PositionManager and MarketRegistry. Sizes up to a million
///         units, prices up to a million quote units, fx from 1e-8 to a million USD per unit.
contract PositionManagerFxFuzzTest is Test {
    uint256 internal constant MAX_SIZE = 1e24;
    uint256 internal constant MAX_PRICE = 1e24;
    uint256 internal constant MIN_FX = 1e10;
    uint256 internal constant MAX_FX = 1e24;

    MarketRegistry internal marketRegistry;
    PositionManager internal positionManager;
    address internal owner = makeAddr("owner");
    address internal riskAdmin = makeAddr("riskAdmin");
    address internal executor = makeAddr("executor");
    address internal lpEquity = makeAddr("lpEquity");
    bytes32 internal A;
    bytes32 internal B;
    uint16 internal MKT;

    function setUp() public {
        vm.warp(1_000_000);
        marketRegistry = MarketRegistry(
            deployProxy(address(new MarketRegistry()), owner, abi.encodeCall(MarketRegistry.initialize, (owner)))
        );
        positionManager = PositionManager(
            deployProxy(
                address(new PositionManager()),
                owner,
                abi.encodeCall(PositionManager.initialize, (owner, address(marketRegistry), 32))
            )
        );
        vm.startPrank(owner);
        positionManager.setTradeExecutor(executor);
        positionManager.setLiquidationExecutor(executor);
        marketRegistry.setPositionManager(address(positionManager));
        marketRegistry.setLPEquity(lpEquity);
        marketRegistry.setRiskAdmin(riskAdmin);
        vm.stopPrank();

        IMarketRegistry.MarketConfig memory c;
        c.imrFraction = 0.1e18;
        c.mmrFactor = 0.2e18;
        c.bmrFactor = 0.05e18;
        c.maxOINotionalLong = type(uint128).max;
        c.name = "TEST/USD";
        c.maxOINotionalShort = type(uint128).max;
        vm.prank(riskAdmin);
        MKT = marketRegistry.listMarket(c);

        A = AccountLib.toAccount(makeAddr("alice"), 1);
        B = AccountLib.toAccount(makeAddr("bob"), 1);
    }

    /* ============================================================ */
    /* ========================== helpers ========================= */
    /* ============================================================ */

    function _mark(uint256 price, uint256 fx) internal view returns (IMarketRegistry.Mark memory) {
        return IMarketRegistry.Mark({price: price, fx: fx, timestamp: uint64(vm.getBlockTimestamp())});
    }

    /// @dev One touch at a single price for exec and mark.
    function _apply(bytes32 acct, int256 delta, uint256 price, uint256 fx)
        internal
        returns (IPositionManager.DeltaResult memory r)
    {
        vm.prank(executor);
        r = positionManager.applyDelta(acct, MKT, delta, price, _mark(price, fx));
    }

    function _signed(uint256 mag, bool isLong) internal pure returns (int256) {
        return isLong ? int256(mag) : -int256(mag);
    }

    /// @dev The value Margin reports for an open leg: quote-currency cash, then USD.
    function _marginValue(int256 size, uint256 price, uint256 entry, uint256 fx) internal pure returns (int256) {
        return CashLib.toUsd(CashLib.cash(size, int256(price) - int256(entry)), fx);
    }

    function _bounds(uint256 magSeed, uint256 entrySeed, uint256 exitSeed, uint256 fxSeed)
        internal
        pure
        returns (uint256 mag, uint256 entry, uint256 exit, uint256 fx)
    {
        mag = bound(magSeed, 1, MAX_SIZE);
        entry = bound(entrySeed, 1, MAX_PRICE);
        exit = bound(exitSeed, 1, MAX_PRICE);
        fx = bound(fxSeed, MIN_FX, MAX_FX);
    }

    /* ============================================================ */
    /* ======================== realized PnL ====================== */
    /* ============================================================ */

    /// A full close realizes exactly what Margin valued the leg at with the same price and fx:
    /// closing at the mark never changes equity. The fx at the open does not enter.
    function testFuzz_close_shouldRealizeExactlyMarginsValue(
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 exitSeed,
        uint256 fxOpenSeed,
        uint256 fxSeed
    ) public {
        (uint256 mag, uint256 entry, uint256 exit, uint256 fx) = _bounds(magSeed, entrySeed, exitSeed, fxSeed);
        int256 size = _signed(mag, isLong);
        _apply(A, size, entry, bound(fxOpenSeed, MIN_FX, MAX_FX));
        IPositionManager.DeltaResult memory r = _apply(A, -size, exit, fx);
        assertEq(r.realizedPnl, _marginValue(size, exit, entry, fx));
    }

    /// At fx = 1e18 the result is the formula from before fx existed, to the wei, and the book
    /// value is the old single-currency term.
    function testFuzz_usdQuoted_shouldEqualThePreFxFormulas(
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed,
        uint256 exitSeed
    ) public {
        (uint256 mag, uint256 entry, uint256 exit,) = _bounds(magSeed, entrySeed, exitSeed, 0);
        uint256 mark = bound(markSeed, 1, MAX_PRICE);
        int256 size = _signed(mag, isLong);
        _apply(A, size, entry, 1e18);

        vm.prank(lpEquity);
        marketRegistry.applyMark(
            MKT, IMarketRegistry.Mark({price: mark, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
        assertEq(marketRegistry.bookValue(), -size * (int256(mark) - int256(entry)) * 1e18);

        IPositionManager.DeltaResult memory r = _apply(A, -size, exit, 1e18);
        assertEq(r.realizedPnl, CashLib.floorDiv(size * (int256(exit) - int256(entry)), 1e18));
        assertEq(marketRegistry.bookValue(), 0);
    }

    /// Splitting one close into three reduces never pays the trader more than the single close,
    /// and costs at most the rounding of the two extra fills.
    function testFuzz_splitClose_shouldNotPayMoreThanOneClose(
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 exitSeed,
        uint256 fxSeed,
        uint256 cutSeed
    ) public {
        (uint256 mag, uint256 entry, uint256 exit, uint256 fx) = _bounds(magSeed, entrySeed, exitSeed, fxSeed);
        mag = bound(mag, 3, MAX_SIZE);
        int256 size = _signed(mag, isLong);
        _apply(A, size, entry, fx);

        uint256 snapshot = vm.snapshotState();
        int256 single = _apply(A, -size, exit, fx).realizedPnl;
        vm.revertToState(snapshot);

        int256 pieces = _closeInThree(size, exit, fx, cutSeed);
        assertLe(pieces, single);
        // each extra fill floors once in the quote currency, worth up to fx / 1e18 wei, and once
        // in USD
        assertGe(pieces, single - 2 * (int256(fx) / 1e18 + 2));
    }

    /// @dev Closes A's whole position of `size` in three fills at one price and fx.
    function _closeInThree(int256 size, uint256 exit, uint256 fx, uint256 cutSeed) internal returns (int256 pieces) {
        int256 sign = size > 0 ? int256(1) : int256(-1);
        int256 mag = size * sign;
        int256 first = int256(bound(cutSeed, 1, uint256(mag - 2)));
        int256 second = int256(bound(cutSeed >> 128, 1, uint256(mag - first - 1)));
        pieces = _apply(A, -sign * first, exit, fx).realizedPnl;
        pieces += _apply(A, -sign * second, exit, fx).realizedPnl;
        pieces += _apply(A, -sign * (mag - first - second), exit, fx).realizedPnl;
    }

    /// A long and a short of equal size closed at the same price and fx never sum above zero,
    /// and the empty book is worth exactly nothing.
    function testFuzz_longAndShort_shouldNotSumAboveZero(
        uint256 magSeed,
        uint256 entrySeed,
        uint256 exitSeed,
        uint256 fxSeed
    ) public {
        (uint256 mag, uint256 entry, uint256 exit, uint256 fx) = _bounds(magSeed, entrySeed, exitSeed, fxSeed);
        _apply(A, int256(mag), entry, fx);
        _apply(B, -int256(mag), entry, fx);
        int256 long_ = _apply(A, -int256(mag), exit, fx).realizedPnl;
        int256 short_ = _apply(B, int256(mag), exit, fx).realizedPnl;

        assertLe(long_ + short_, 0);
        assertGe(long_ + short_, -(int256(fx) / 1e18 + 2));
        assertEq(marketRegistry.bookValue(), 0);
        assertEq(marketRegistry.stateOf(MKT).unrealizedPnl, 0);
    }

    /* ============================================================ */
    /* ============================ book ========================== */
    /* ============================================================ */

    /// After any mark and fx the book value is minus the market's quote-currency unrealized PnL
    /// at the stored fx, and that PnL is the traders'. The LP's floored claim and
    /// what Margin reports for the trader offset within the rounding of one leg.
    function testFuzz_bookValue_shouldBeMinusTheUnrealizedPnlAtTheStoredFx(
        uint256 magSeed,
        bool isLong,
        uint256 entrySeed,
        uint256 markSeed,
        uint256 fxSeed,
        uint256 fx2Seed
    ) public {
        (uint256 mag, uint256 entry, uint256 mark, uint256 fx) = _bounds(magSeed, entrySeed, markSeed, fxSeed);
        uint256 fx2 = bound(fx2Seed, MIN_FX, MAX_FX);
        int256 size = _signed(mag, isLong);
        _apply(A, size, entry, fx);
        assertEq(marketRegistry.bookValue(), 0);

        // a mark and fx move, then the fx alone
        uint256[2] memory fxs = [fx, fx2];
        for (uint256 i; i < 2; ++i) {
            vm.prank(lpEquity);
            marketRegistry.applyMark(
                MKT, IMarketRegistry.Mark({price: mark, fx: fxs[i], timestamp: uint64(vm.getBlockTimestamp())})
            );
            IMarketRegistry.MarketState memory s = marketRegistry.stateOf(MKT);
            assertEq(s.fx, fxs[i]);
            assertEq(s.unrealizedPnl, size * (int256(mark) - int256(entry)) * 1e18);
            assertEq(marketRegistry.bookValue(), CashLib.toUsd(-s.unrealizedPnl, fxs[i]));

            int256 lp = CashLib.floorDiv(marketRegistry.bookValue(), 1e36);
            int256 trader = _marginValue(size, mark, entry, fxs[i]);
            assertLe(trader + lp, 0);
            assertGe(trader + lp, -(int256(fxs[i]) / 1e18 + 3));
        }
    }

    /// An fx so large that the USD value leaves the signed range reverts. It never wraps, and
    /// the stored state is untouched, so the position can still be closed at a sane fx.
    function test_applyMark_whenFxAbsurd_shouldRevertAndLeaveTheBookUsable() public {
        _apply(A, 1e24, 1e24, 1e18);
        vm.prank(lpEquity);
        vm.expectRevert();
        marketRegistry.applyMark(
            MKT, IMarketRegistry.Mark({price: 2e24, fx: type(uint192).max, timestamp: uint64(vm.getBlockTimestamp())})
        );

        assertEq(marketRegistry.bookValue(), 0);
        assertEq(_apply(A, -1e24, 2e24, 1e18).realizedPnl, 1e30);
        assertEq(marketRegistry.bookValue(), 0);
    }

    function test_applyMark_whenFxZero_shouldRevert() public {
        vm.prank(lpEquity);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroFx.selector, MKT));
        marketRegistry.applyMark(
            MKT, IMarketRegistry.Mark({price: 1e18, fx: 0, timestamp: uint64(vm.getBlockTimestamp())})
        );

        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.ZeroFx.selector, MKT));
        positionManager.applyDelta(A, MKT, 1e18, 1e18, _mark(1e18, 0));
    }
}
