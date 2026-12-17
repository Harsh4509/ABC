// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginState, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Four-state machine with exact boundary semantics.
/// Fixture: 1 BTC @ mark == entry == 50,000 → flat UPnL, IMR 1,200, MMR 600, BMR 210 (all 1e18-exact).
contract MarginClassifyTest is MarginTestBase {
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        setPos(sub, BTC, 1e18, 50_000e18);
        ps.push(px(BTC, 50_000e18));
    }

    function classify() internal view returns (MarginState) {
        return margin.classify(sub, ps);
    }

    function test_Healthy_AboveImr() public {
        fund(sub, 1500e6);
        assertEq(uint8(classify()), uint8(MarginState.HEALTHY));
    }

    function test_Boundary_EqualsImr_IsHealthy() public {
        fund(sub, 1200e6);
        assertEq(uint8(classify()), uint8(MarginState.HEALTHY));
    }

    function test_Restricted_BetweenMmrAndImr() public {
        fund(sub, 900e6);
        assertEq(uint8(classify()), uint8(MarginState.RESTRICTED));
    }

    function test_Boundary_EqualsMmr_IsRestricted() public {
        fund(sub, 600e6);
        assertEq(uint8(classify()), uint8(MarginState.RESTRICTED));
    }

    function test_Liquidatable_BetweenBmrAndMmr() public {
        fund(sub, 400e6);
        assertEq(uint8(classify()), uint8(MarginState.LIQUIDATABLE));
    }

    function test_Boundary_EqualsBmr_IsLiquidatable() public {
        fund(sub, 210e6);
        assertEq(uint8(classify()), uint8(MarginState.LIQUIDATABLE));
    }

    function test_Backstop_BelowBmr() public {
        fund(sub, 210e6 - 1);
        assertEq(uint8(classify()), uint8(MarginState.BACKSTOP));
    }

    function test_Backstop_NegativeEquity() public {
        fund(sub, 100e6);
        pm.setPending(sub, BTC, -300e18);
        assertEq(uint8(classify()), uint8(MarginState.BACKSTOP));
    }

    function test_EmptyBook_PositiveCollateral_IsHealthy() public {
        pm.clearPosition(sub, BTC);
        delete ps;
        fund(sub, 1e6);
        assertEq(uint8(classify()), uint8(MarginState.HEALTHY));
    }

    function test_EmptyBook_ZeroCollateral_IsHealthy() public {
        pm.clearPosition(sub, BTC);
        delete ps;
        // eq == imr == 0 → eq ≥ imr → HEALTHY
        assertEq(uint8(classify()), uint8(MarginState.HEALTHY));
    }
}
