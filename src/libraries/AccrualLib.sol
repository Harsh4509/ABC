// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IMarketRegistry, SPLIT_ONE} from "../interfaces/IMarketRegistry.sol";
import {CashLib} from "./CashLib.sol";

/**
 * @title AccrualLib
 * @notice The market-level accrual engine: one index per side that funding, roll, borrow and
 *         dividend pushes and adjustments add into, and splits. Index values are 1e18 = $1 per base unit,
 *         positive crediting the holder; positions settle against them in the PositionManager.
 */
library AccrualLib {
    using SafeCast for uint256;
    using SafeCast for int256;

    uint256 internal constant RATE_DIV = 1e36; // rate(1e18) × price(1e18) × S(1e18) → 1e18 index units

    /**
     * @notice Charges one funding entry into the indices: the long side settles
     *         (rate − markup) × usdPrice and the short side (−rate − markup) × usdPrice per
     *         current unit. The markup always reduces both sides.
     * @param state The market's state.
     * @param rate The long side's rate as a fraction of usdPrice, 1e18, signed.
     * @param markup Fraction of usdPrice debited from each side, 1e18.
     * @param usdPrice The USD price per unit at the current split scale.
     * @return deltaLong The signed change of the long index.
     * @return deltaShort The signed change of the short index.
     */
    function pushFunding(IMarketRegistry.MarketState storage state, int256 rate, uint256 markup, uint256 usdPrice)
        internal
        returns (int256 deltaLong, int256 deltaShort)
    {
        int256 m = markup.toInt256();
        int256 scale = usdPrice.toInt256() * int256(uint256(state.splitFactor));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaLong = CashLib.floorDiv((rate - m) * scale, int256(RATE_DIV));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaShort = CashLib.floorDiv((-rate - m) * scale, int256(RATE_DIV));
        state.accLong = (state.accLong + deltaLong).toInt128();
        state.accShort = (state.accShort + deltaShort).toInt128();
    }

    /**
     * @notice Pushes a symmetric roll: rollPerUnit per current unit is added to the long index
     *         and subtracted from the short index.
     * @param state The market's state.
     * @param rollPerUnit Cash per current unit, signed; positive credits longs and debits shorts.
     * @return deltaLong The signed change of the long index.
     * @return deltaShort The signed change of the short index.
     */
    function pushRoll(IMarketRegistry.MarketState storage state, int256 rollPerUnit)
        internal
        returns (int256 deltaLong, int256 deltaShort)
    {
        int256 s = int256(uint256(state.splitFactor));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaLong = CashLib.floorDiv(rollPerUnit * s, int256(SPLIT_ONE));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaShort = CashLib.floorDiv(-rollPerUnit * s, int256(SPLIT_ONE));
        state.accLong = (state.accLong + deltaLong).toInt128();
        state.accShort = (state.accShort + deltaShort).toInt128();
    }

    /**
     * @notice Charges a borrow entry into the short index: shortRate × usdPrice per current
     *         unit. The long index is untouched.
     * @param state The market's state.
     * @param shortRate Fraction of usdPrice per unit, 1e18, signed; negative debits shorts.
     * @param usdPrice The USD price per unit at the current split scale.
     * @return deltaShort The signed change of the short index.
     */
    function pushBorrow(IMarketRegistry.MarketState storage state, int256 shortRate, uint256 usdPrice)
        internal
        returns (int256 deltaShort)
    {
        int256 scale = usdPrice.toInt256() * int256(uint256(state.splitFactor));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaShort = CashLib.floorDiv(shortRate * scale, int256(RATE_DIV));
        state.accShort = (state.accShort + deltaShort).toInt128();
    }

    /**
     * @notice Pushes a dividend into each side's index: cash per current unit, signed,
     *         positive credits the side.
     * @param state The market's state.
     * @param divPerUnitLong Cash per current unit added to the long index.
     * @param divPerUnitShort Cash per current unit added to the short index.
     * @return deltaLong The signed change of the long index.
     * @return deltaShort The signed change of the short index.
     */
    function pushDividend(IMarketRegistry.MarketState storage state, int256 divPerUnitLong, int256 divPerUnitShort)
        internal
        returns (int256 deltaLong, int256 deltaShort)
    {
        int256 s = int256(uint256(state.splitFactor));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaLong = CashLib.floorDiv(divPerUnitLong * s, int256(SPLIT_ONE));
        // forge-lint: disable-next-line(unsafe-typecast)
        deltaShort = CashLib.floorDiv(divPerUnitShort * s, int256(SPLIT_ONE));
        state.accLong = (state.accLong + deltaLong).toInt128();
        state.accShort = (state.accShort + deltaShort).toInt128();
    }

    /**
     * @notice Adds an adjustment into each side's index.
     * @param state The market's state.
     * @param deltaLong The signed change of the long index.
     * @param deltaShort The signed change of the short index.
     */
    function adjust(IMarketRegistry.MarketState storage state, int256 deltaLong, int256 deltaShort) internal {
        state.accLong = (state.accLong + deltaLong).toInt128();
        state.accShort = (state.accShort + deltaShort).toInt128();
    }

    /**
     * @notice Applies a split: rescales the split factor. Open interest is in base units and
     *         does not move; positions catch up lazily on their next settle.
     * @param state The market's state.
     * @param ratio The split ratio.
     * @return newSplitFactor The updated split factor; 0 signals a corrupting ratio
     *         the caller must reject.
     */
    function pushSplit(IMarketRegistry.MarketState storage state, uint256 ratio)
        internal
        returns (uint128 newSplitFactor)
    {
        newSplitFactor = (uint256(state.splitFactor) * ratio / SPLIT_ONE).toUint128();
        state.splitFactor = newSplitFactor;
    }

    /**
     * @notice Returns the indices and split factor positions settle against.
     * @param state The market's state.
     * @return The indices and split factor.
     */
    function accrual(IMarketRegistry.MarketState storage state) internal view returns (IMarketRegistry.Accrual memory) {
        return
            IMarketRegistry.Accrual({
                indexLong: state.accLong, indexShort: state.accShort, splitFactor: state.splitFactor
            });
    }
}
