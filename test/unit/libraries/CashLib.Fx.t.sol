// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test} from "forge-std/Test.sol";

import {CashLib} from "src/libraries/CashLib.sol";

/// @notice The conversions every door and Margin share: quote-currency cash to USD and the USD
///         notional of a size at a price.
contract CashLibFxTest is Test {
    function test_toUsd_shouldFloorAGainAndCeilALoss() public pure {
        // 1 wei of quote currency at 0.5 USD: half a wei
        assertEq(CashLib.toUsd(1, 0.5e18), 0);
        assertEq(CashLib.toUsd(-1, 0.5e18), -1);
        assertEq(CashLib.toUsd(3, 0.5e18), 1);
        assertEq(CashLib.toUsd(-3, 0.5e18), -2);
        assertEq(CashLib.toUsd(0, 0.5e18), 0);
        assertEq(CashLib.toUsd(5, 0), 0);
    }

    function testFuzz_fxOne_shouldBeTheIdentity(int256 cash) public pure {
        cash = bound(cash, type(int256).min + 1, type(int256).max);
        assertEq(CashLib.toUsd(cash, 1e18), cash);
    }

    /// The result is the 512-bit reference rounded toward −∞, and an intermediate product above
    /// 256 bits does not overflow.
    function testFuzz_toUsd_shouldMatchTheReference(int256 cash, uint256 fx) public pure {
        cash = bound(cash, -1e60, 1e60);
        fx = bound(fx, 1, 1e30);
        uint256 mag = cash < 0 ? uint256(-cash) : uint256(cash);
        int256 expected =
            cash < 0 ? -int256(Math.mulDiv(mag, fx, 1e18, Math.Rounding.Ceil)) : int256(Math.mulDiv(mag, fx, 1e18));
        assertEq(CashLib.toUsd(cash, fx), expected);
        // a debit and a credit of the same size never net above zero
        assertLe(CashLib.toUsd(cash, fx) + CashLib.toUsd(-cash, fx), 0);
    }

    /// Signed cash is the 512-bit reference on the magnitudes, a profit floored and a loss
    /// ceiled, whether or not the product fits 256 bits.
    function testFuzz_cash_shouldMatchTheReference(int256 units, int256 priceDiff) public pure {
        units = bound(units, -1e45, 1e45);
        priceDiff = bound(priceDiff, -1e45, 1e45);
        uint256 unitsAbs = units < 0 ? uint256(-units) : uint256(units);
        uint256 diffAbs = priceDiff < 0 ? uint256(-priceDiff) : uint256(priceDiff);
        bool negative = (units < 0) != (priceDiff < 0);
        int256 expected = negative
            ? -int256(Math.mulDiv(unitsAbs, diffAbs, 1e18, Math.Rounding.Ceil))
            : int256(Math.mulDiv(unitsAbs, diffAbs, 1e18));
        assertEq(CashLib.cash(units, priceDiff), expected);
    }

    /// A fraction of an amount is the 512-bit reference, rounded up or down, over the whole
    /// range the result fits 256 bits.
    function testFuzz_frac_shouldMatchTheReference(uint256 a, uint256 fraction) public pure {
        fraction = bound(fraction, 0, 1e30);
        a = bound(a, 0, fraction <= 1e18 ? type(uint256).max : type(uint256).max / 1e12);
        assertEq(CashLib.fracDown(a, fraction), Math.mulDiv(a, fraction, 1e18));
        if (Math.mulDiv(a, fraction, 1e18) != type(uint256).max) {
            assertEq(CashLib.fracUp(a, fraction), Math.mulDiv(a, fraction, 1e18, Math.Rounding.Ceil));
        }
    }

    /// The results agree on both sides of the point where the product leaves 256 bits.
    function test_frac_whenProductCrosses256Bits_shouldMatchTheReference() public pure {
        uint256 fraction = 0.3e18;
        uint256 edge = type(uint256).max / fraction; // the largest amount whose product still fits
        for (uint256 i; i < 6; ++i) {
            uint256 a = edge - 2 + i;
            assertEq(CashLib.fracDown(a, fraction), Math.mulDiv(a, fraction, 1e18));
            assertEq(CashLib.fracUp(a, fraction), Math.mulDiv(a, fraction, 1e18, Math.Rounding.Ceil));
        }
        assertEq(CashLib.fracUp(0, fraction), 0);
        assertEq(CashLib.fracUp(1, 1), 1);
        assertEq(CashLib.fracDown(1, 1), 0);
    }

    /// One rounding over the whole product. 3 wei of units × 0.5 × 0.7 is 1.05 wei of USD; rounding
    /// the quote-currency notional of 1.5 first would floor to 1 × 0.7 = 0.
    function test_notional_shouldRoundOnce() public pure {
        assertEq(CashLib.notionalDown(3, 0.5e18, 0.7e18), 1);
        assertEq(CashLib.notionalUp(3, 0.5e18, 0.7e18), 2);
        assertEq(CashLib.notionalDown(3, 0.5e18, 0.5e18), 0); // 0.75
        assertEq(CashLib.notionalUp(3, 0.5e18, 0.5e18), 1);
        // 394.7368 Nikkei units at 38,000 yen and 150 yen to the dollar: 100,000 USD, short by
        // the rounding of the units and of the signed fx
        assertApproxEqAbs(
            CashLib.notionalDown(394_736_842_105_263_157_894, 38_000e18, uint256(1e36) / 150e18), 100_000e18, 0.0001e18
        );
    }

    /// At fx = 1e18 the notional is units × price rounded once, as before fx existed.
    function testFuzz_notional_fxOne_shouldRoundOnce(uint256 units, uint256 price) public pure {
        units = bound(units, 0, 1e40);
        price = bound(price, 0, 1e30);
        assertEq(CashLib.notionalUp(units, price, 1e18), Math.mulDiv(units, price, 1e18, Math.Rounding.Ceil));
        assertEq(CashLib.notionalDown(units, price, 1e18), Math.mulDiv(units, price, 1e18));
    }

    /// Up and down are the 512-bit reference rounded each way, at most 1 wei apart.
    function testFuzz_notional_shouldMatchTheReference(uint256 units, uint256 price, uint256 fx) public pure {
        units = bound(units, 0, 1e40);
        price = bound(price, 0, 1e30);
        fx = bound(fx, 1, 1e30);
        uint256 up = CashLib.notionalUp(units, price, fx);
        uint256 down = CashLib.notionalDown(units, price, fx);
        assertEq(up, Math.mulDiv(units, price * fx, 1e36, Math.Rounding.Ceil));
        assertEq(down, Math.mulDiv(units, price * fx, 1e36));
        assertLe(up - down, 1);
    }
}
