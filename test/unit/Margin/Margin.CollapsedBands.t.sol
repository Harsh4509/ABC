// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginState} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice The registry allows equal margin ratios (MMR factor 1, BMR factor equal to the MMR
///         factor). Each equality removes the state band between the two ratios for an account in
///         that market alone: MMR = IMR skips RESTRICTED, BMR = MMR skips LIQUIDATABLE.
///         One long unit entered at 10,000 with 1,000 of collateral, IMR 10% throughout.
contract MarginCollapsedBandsTest is MarginTestBase {
    uint16 internal constant MKT = 50;

    function setUp() public override {
        super.setUp();
        fund(sub, 1000e6);
    }

    /// MMR factor 1: dropping below IMR is already below MMR, so the account is liquidatable
    /// without passing through RESTRICTED.
    function test_MmrEqualsImr_SkipsRestricted() public {
        mr.setMarket(MKT, 0.1e18, 0.1e18, 0.05e18, PENALTY_RATE);
        setPos(sub, MKT, 1e18, 10_000e18);

        assertEq(uint8(_assess(10_000e18)), uint8(MarginState.HEALTHY)); // eq 1000 = IMR 1000
        assertEq(uint8(_assess(9990e18)), uint8(MarginState.LIQUIDATABLE)); // eq 990 < MMR 999, ≥ BMR 499.5
    }

    /// BMR factor equal to the MMR factor: the first breach of maintenance goes straight to the
    /// backstop, so partial liquidation never runs.
    function test_BmrEqualsMmr_SkipsLiquidatable() public {
        mr.setMarket(MKT, 0.1e18, 0.05e18, 0.05e18, PENALTY_RATE);
        setPos(sub, MKT, 1e18, 10_000e18);

        assertEq(uint8(_assess(9500e18)), uint8(MarginState.RESTRICTED)); // eq 500 ≥ MMR 475
        assertEq(uint8(_assess(9400e18)), uint8(MarginState.BACKSTOP)); // eq 400 < MMR = BMR 470
    }

    /// Every ratio on IMR: the account is either healthy or in backstop.
    function test_AllRatiosEqual_HealthyStraightToBackstop() public {
        mr.setMarket(MKT, 0.1e18, 0.1e18, 0.1e18, PENALTY_RATE);
        setPos(sub, MKT, 1e18, 10_000e18);

        assertEq(uint8(_assess(10_000e18)), uint8(MarginState.HEALTHY));
        assertEq(uint8(_assess(9990e18)), uint8(MarginState.BACKSTOP)); // eq 990 < IMR = MMR = BMR 999
    }

    function _assess(uint192 mark) internal view returns (MarginState st) {
        st = margin.state(sub, quotes1(px(MKT, mark))).state;
    }
}
