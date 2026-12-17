// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title  ScaleLib
 * @notice Conversions between collateral token units (the AccountManager ledger) and 1e18 wad
 *         (all risk and cash math). The scale is a compile-time constant: changing the collateral
 *         token means changing DECIMALS and redeploying every consumer.
 */
library ScaleLib {
    /// @dev Collateral token decimals (USDC)
    uint8 internal constant DECIMALS = 6;
    /// @dev Wad per token unit: 10 ** (18 - DECIMALS)
    uint256 internal constant SCALE = 1e12;

    /**
     * @dev Token units -> wad, exact
     * @param units The amount in token units.
     * @return The amount in wad.
     */
    function toWad(uint256 units) internal pure returns (uint256) {
        return units * SCALE;
    }

    /**
     * @dev Signed token units -> wad, exact
     * @param units The signed amount in token units.
     * @return The signed amount in wad.
     */
    function toSignedWad(int256 units) internal pure returns (int256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return units * int256(SCALE);
    }

    /**
     * @dev Wad -> token units, rounded down (credits to the trader)
     * @param wad The amount in wad.
     * @return The amount in token units, rounded down.
     */
    function toUnitsFloor(uint256 wad) internal pure returns (uint256) {
        return wad / SCALE;
    }

    /**
     * @dev Wad -> token units, rounded up (charges to the trader)
     * @param wad The amount in wad.
     * @return The amount in token units, rounded up.
     */
    function toUnitsCeil(uint256 wad) internal pure returns (uint256) {
        return Math.ceilDiv(wad, SCALE);
    }
}
