// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

/**
 * @title  CashLib
 * @notice Cash math with protocol-favor rounding.
 * Scales: units 1e18, prices 1e18, cash 1e18 → the 1e18·1e18→1e18 bridge divides by 1e18
 * Rounding policy: trader-credited values round down, trader-owed values and
 * margin requirements round up — rounding can never bleed the LP.
 */
library CashLib {
    using SafeCast for uint256;

    uint256 internal constant CASH_DIV = 1e18; // units(1e18) × price(1e18) → cash(1e18)
    uint256 internal constant WAD = 1e18;

    /**
     * @notice Division rounding toward −∞: the system-wide money-rounding primitive.
     *         Credits round down, charges round up.
     * @param a The dividend.
     * @param b The divisor; nonzero.
     * @return q The quotient, rounded toward −∞.
     */
    function floorDiv(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b;
        if (a % b != 0 && (a < 0) != (b < 0)) q--;
    }

    /**
     * @notice Signed cash value of `units × priceDiff / 1e18`.
     *         Profit (positive) floors; loss (negative) ceils in magnitude.
     * @param units The signed units, 1e18.
     * @param priceDiff The signed price or index difference, 1e18.
     * @return The signed cash, 1e18.
     */
    function cash(int256 units, int256 priceDiff) internal pure returns (int256) {
        if (units == 0 || priceDiff == 0) return 0;
        bool negative = (units < 0) != (priceDiff < 0);
        uint256 mag = _mulDiv(SignedMath.abs(units), SignedMath.abs(priceDiff), CASH_DIV, negative);
        return negative ? -mag.toInt256() : mag.toInt256();
    }

    /**
     * @notice Quote-currency cash in USD: `quoteCash × fx / 1e18`, rounded toward −∞, so a
     *         profit floors and a loss ceils in magnitude. Exact at fx = 1e18. Computed on the
     *         magnitude with the unsigned 512-bit mulDiv because the registry passes book-scaled
     *         cash ($1 = 1e54), whose product with fx leaves int256 at about $58k.
     * @param quoteCash The signed cash in the quote currency.
     * @param fx The USD value of one quote-currency unit, 1e18.
     * @return The signed cash in USD, at the scale of quoteCash.
     */
    function toUsd(int256 quoteCash, uint256 fx) internal pure returns (int256) {
        if (quoteCash == 0) return 0;
        bool negative = quoteCash < 0;
        uint256 mag = _mulDiv(SignedMath.abs(quoteCash), fx, WAD, negative);
        return negative ? -mag.toInt256() : mag.toInt256();
    }

    /**
     * @notice USD notional rounded UP (feeds IMR — a higher requirement is conservative), 1e18:
     *         units × price × fx, rounded once. price × fx overflows only for a USD price per
     *         unit above about 1e41 dollars, and then reverts. Equals units × price rounded up at
     *         fx = 1e18.
     * @param unitsAbs The size magnitude, 1e18.
     * @param price The price in the quote currency, 1e18.
     * @param fx The USD value of one quote-currency unit, 1e18.
     * @return The USD notional, 1e18, rounded up.
     */
    function notionalUp(uint256 unitsAbs, uint256 price, uint256 fx) internal pure returns (uint256) {
        return _mulDiv(unitsAbs, price * fx, CASH_DIV * WAD, true);
    }

    /**
     * @notice USD notional rounded DOWN (penalty and commission base — never overcharge), 1e18:
     *         units × price × fx, rounded once.
     * @param unitsAbs The size magnitude, 1e18.
     * @param price The price in the quote currency, 1e18.
     * @param fx The USD value of one quote-currency unit, 1e18.
     * @return The USD notional, 1e18, rounded down.
     */
    function notionalDown(uint256 unitsAbs, uint256 price, uint256 fx) internal pure returns (uint256) {
        return _mulDiv(unitsAbs, price * fx, CASH_DIV * WAD, false);
    }

    /**
     * @notice a × fraction(1e18), rounded UP (margin requirements).
     * @param a The amount.
     * @param fraction The fraction, 1e18.
     * @return The product, rounded up.
     */
    function fracUp(uint256 a, uint256 fraction) internal pure returns (uint256) {
        return _mulDiv(a, fraction, WAD, true);
    }

    /**
     * @notice a × fraction(1e18), rounded DOWN (fees / penalties).
     * @param a The amount.
     * @param fraction The fraction, 1e18.
     * @return The product, rounded down.
     */
    function fracDown(uint256 a, uint256 fraction) internal pure returns (uint256) {
        return _mulDiv(a, fraction, WAD, false);
    }

    /**
     * @dev x × y / denominator, rounded up when `roundUp` and down otherwise. A product that
     *      fits 256 bits takes one multiplication and one division; a larger one goes through
     *      the 512-bit mulDiv. Both give the same result. `denominator` is never zero: every
     *      caller passes a constant.
     * @param x The first factor.
     * @param y The second factor.
     * @param denominator The divisor; nonzero.
     * @param roundUp True to round up, false to round down.
     * @return result The quotient.
     */
    function _mulDiv(uint256 x, uint256 y, uint256 denominator, bool roundUp) private pure returns (uint256 result) {
        unchecked {
            uint256 product = x * y;
            if (x == 0 || product / x == y) {
                result = product / denominator;
                if (roundUp && product % denominator != 0) ++result;
                return result;
            }
        }
        return Math.mulDiv(x, y, denominator, roundUp ? Math.Rounding.Ceil : Math.Rounding.Floor);
    }
}
