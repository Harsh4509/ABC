// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

/// @notice Fuzz generator for valid risk parameters. Plain bounded seeds almost never land on
///         MMR factor = 1 or BMR factor = MMR factor, so a shape seed forces each equality in a
///         fixed share of runs: a quarter free, a quarter MMR = IMR, a quarter BMR = MMR, a
///         quarter all three equal.
library RiskShapeLib {
    enum Shape {
        FREE,
        MMR_EQ_IMR,
        BMR_EQ_MMR,
        ALL_EQUAL
    }

    /// @notice Everything from one fuzz word, so tests add a single parameter: the shape comes
    ///         from the low bits and the values from hashes of the seed.
    function params(uint256 seed) internal pure returns (Shape shape, uint64 imr, uint64 mmrFactor, uint64 bmrFactor) {
        imr = imrFrom(uint256(keccak256(abi.encode(seed, "imr"))));
        (shape, mmrFactor, bmrFactor) = factorsFrom(seed);
    }

    /// @notice Shape and factors from one fuzz word, for tests that keep their market's IMR.
    function factorsFrom(uint256 seed) internal pure returns (Shape shape, uint64 mmrFactor, uint64 bmrFactor) {
        shape = shapeOf(uint8(seed));
        (mmrFactor, bmrFactor) =
            factors(shape, uint256(keccak256(abi.encode(seed, "mmr"))), uint256(keccak256(abi.encode(seed, "bmr"))));
    }

    function shapeOf(uint8 shapeSeed) internal pure returns (Shape) {
        return Shape(shapeSeed % 4);
    }

    function imrFrom(uint256 seed) internal pure returns (uint64) {
        return uint64(_between(seed, MarginRiskLib.MIN_IMR, MarginRiskLib.MAX_IMR));
    }

    /// @notice MMR and BMR factors within MarginRiskLib's bounds, with the equalities the shape asks for.
    function factors(Shape shape, uint256 mmrSeed, uint256 bmrSeed)
        internal
        pure
        returns (uint64 mmrFactor, uint64 bmrFactor)
    {
        bool mmrOnImr = shape == Shape.MMR_EQ_IMR || shape == Shape.ALL_EQUAL;
        bool bmrOnMmr = shape == Shape.BMR_EQ_MMR || shape == Shape.ALL_EQUAL;
        mmrFactor = mmrOnImr
            ? uint64(MarginRiskLib.MAX_MMR_FACTOR)
            : uint64(_between(mmrSeed, MarginRiskLib.MIN_MMR_FACTOR, MarginRiskLib.MAX_MMR_FACTOR));
        bmrFactor = bmrOnMmr ? mmrFactor : uint64(_between(bmrSeed, MarginRiskLib.MIN_BMR_FACTOR, mmrFactor));
    }

    /// @notice The fractions MarketRegistry.riskParamsOf returns for these parameters.
    function fractions(uint64 imr, uint64 mmrFactor, uint64 bmrFactor) internal pure returns (uint64 mmr, uint64 bmr) {
        mmr = MarginRiskLib.derive(imr, mmrFactor);
        bmr = MarginRiskLib.derive(imr, bmrFactor);
    }

    function mmrEqualsImr(Shape shape) internal pure returns (bool) {
        return shape == Shape.MMR_EQ_IMR || shape == Shape.ALL_EQUAL;
    }

    function bmrEqualsMmr(Shape shape) internal pure returns (bool) {
        return shape == Shape.BMR_EQ_MMR || shape == Shape.ALL_EQUAL;
    }

    function _between(uint256 seed, uint256 lo, uint256 hi) private pure returns (uint256) {
        return lo + seed % (hi - lo + 1);
    }
}
