// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {CashLib} from "src/libraries/CashLib.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

/// @notice Library math against independent references: floor division for every sign of
///         dividend and divisor, and the risk-parameter bounds for every combination of
///         in-range and out-of-range inputs.
contract LibrariesReferenceFuzzTest is Test {
    /* ------------------------------ floorDiv ------------------------------ */

    function testFuzz_floorDiv_shouldRoundTowardNegativeInfinity(int256 a, int256 b) public pure {
        vm.assume(b != 0);
        vm.assume(!(a == type(int256).min && b == -1));
        assertEq(CashLib.floorDiv(a, b), _floorRef(a, b));
    }

    function test_floorDiv_everySign() public pure {
        assertEq(CashLib.floorDiv(7, 2), 3);
        assertEq(CashLib.floorDiv(-7, 2), -4);
        assertEq(CashLib.floorDiv(7, -2), -4);
        assertEq(CashLib.floorDiv(-7, -2), 3);
        assertEq(CashLib.floorDiv(6, -2), -3);
        assertEq(CashLib.floorDiv(-6, -2), 3);
        assertEq(CashLib.floorDiv(0, -2), 0);
    }

    /// @dev Floor via the remainder's sign, written without the library's expression.
    function _floorRef(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b; // truncates toward zero
        int256 r = a - q * b;
        if (r != 0 && ((r > 0 && b < 0) || (r < 0 && b > 0))) q -= 1;
    }

    /* ---------------------------- risk params ----------------------------- */

    /// @dev 27 rows: each of IMR, MMR factor and BMR factor below, inside or above its range.
    ///      Valid only when all three are inside.
    function test_isValid_everyCombinationOfInAndOutOfRange() public pure {
        uint64[3] memory imrs = [uint64(MarginRiskLib.MIN_IMR - 1), uint64(0.1e18), uint64(MarginRiskLib.MAX_IMR + 1)];
        uint64[3] memory mmrs =
            [uint64(MarginRiskLib.MIN_MMR_FACTOR - 1), uint64(0.5e18), uint64(MarginRiskLib.MAX_MMR_FACTOR + 1)];
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                uint64[3] memory bmrs =
                    [uint64(MarginRiskLib.MIN_BMR_FACTOR - 1), uint64(MarginRiskLib.MIN_BMR_FACTOR), mmrs[j] + 1];
                for (uint256 k; k < 3; ++k) {
                    bool expected = i == 1 && j == 1 && k == 1;
                    assertEq(
                        MarginRiskLib.isValid(imrs[i], mmrs[j], bmrs[k]),
                        expected,
                        string.concat("row ", vm.toString(i), "/", vm.toString(j), "/", vm.toString(k))
                    );
                }
            }
        }
    }

    function testFuzz_isValid_shouldMatchTheReference(uint64 imr, uint64 mmrFactor, uint64 bmrFactor) public pure {
        bool expected = imr >= MarginRiskLib.MIN_IMR && imr <= MarginRiskLib.MAX_IMR;
        if (mmrFactor < MarginRiskLib.MIN_MMR_FACTOR || mmrFactor > MarginRiskLib.MAX_MMR_FACTOR) expected = false;
        if (bmrFactor < MarginRiskLib.MIN_BMR_FACTOR || bmrFactor > mmrFactor) expected = false;
        assertEq(MarginRiskLib.isValid(imr, mmrFactor, bmrFactor), expected);
    }
}
