// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {CashLib} from "./CashLib.sol";

/**
 * @notice A market's margin ratios are one IMR plus two factors: MMR = IMR × MMR factor and
 *         BMR = IMR × BMR factor. This library holds the bounds on those three values and the
 *         derivation, so the registry and the deploy tooling agree on both.
 */
library MarginRiskLib {
    using SafeCast for uint256;

    /// @notice Leverage cap: IMR between 0.2% (500x) and 100% (1x), 1e18 scale.
    uint256 internal constant MIN_IMR = 0.002e18;
    uint256 internal constant MAX_IMR = 1e18;
    /// @notice MMR factor bounds. The floor limits how far below IMR the risk params can push MMR.
    uint256 internal constant MIN_MMR_FACTOR = 0.1e18;
    uint256 internal constant MAX_MMR_FACTOR = 1e18;
    /// @notice BMR factor floor. The ceiling is the market's own MMR factor.
    uint256 internal constant MIN_BMR_FACTOR = 0.05e18;

    /**
     * @notice Whether the risk parameters are within bounds and ordered BMR factor ≤ MMR factor.
     *         Equal factors are allowed, so MMR may equal IMR and BMR may equal MMR.
     * @param imr The IMR, 1e18.
     * @param mmrFactor The MMR as a share of IMR, 1e18.
     * @param bmrFactor The BMR as a share of IMR, 1e18.
     * @return True if all three are within bounds and ordered.
     */
    function isValid(uint64 imr, uint64 mmrFactor, uint64 bmrFactor) internal pure returns (bool) {
        return imr >= MIN_IMR && imr <= MAX_IMR && mmrFactor >= MIN_MMR_FACTOR && mmrFactor <= MAX_MMR_FACTOR
            && bmrFactor >= MIN_BMR_FACTOR && bmrFactor <= mmrFactor;
    }

    /**
     * @notice IMR × factor (1e18 scale), rounded up like every margin requirement. With factor ≤ 1e18
     *         the result never exceeds imr, and rounding keeps bmr ≤ mmr ≤ imr.
     * @param imr The IMR, 1e18.
     * @param factor The MMR or BMR factor, 1e18.
     * @return The derived ratio, 1e18.
     */
    function derive(uint64 imr, uint64 factor) internal pure returns (uint64) {
        return CashLib.fracUp(imr, factor).toUint64();
    }
}
