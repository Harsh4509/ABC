// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {CashLib} from "src/libraries/CashLib.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

import {riskUpdate} from "../helpers/AdminCalls.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {RiskShapeLib} from "../helpers/RiskShapeLib.sol";

/// @notice Property tests for MarketRegistry.setRiskParams / riskParamsOf against the real
///         registry: every valid parameter set, equal ratios included, derives ordered
///         requirements, and the registry accepts exactly the parameters MarginRiskLib allows.
contract MarketRegistryRiskParamsFuzzTest is Test {
    MarketRegistry internal registry;
    address internal riskAdmin = makeAddr("riskAdmin");
    uint16 internal id;

    function setUp() public {
        address owner = makeAddr("owner");
        registry = MarketRegistry(
            deployProxy(address(new MarketRegistry()), owner, abi.encodeCall(MarketRegistry.initialize, (owner)))
        );
        vm.prank(owner);
        registry.setRiskAdmin(riskAdmin);
        IMarketRegistry.MarketConfig memory c;
        c.imrFraction = 0.1e18;
        c.mmrFactor = 0.5e18;
        c.bmrFactor = 0.175e18;
        c.maxOINotionalLong = 1_000_000e18;
        c.name = "TEST/USD";
        c.maxOINotionalShort = 1_000_000e18;
        vm.prank(riskAdmin);
        id = registry.listMarket(c);
    }

    /// Any valid parameters, a quarter of runs forced onto each equal-ratio shape: MMR and BMR
    /// are IMR × factor rounded up, ordered 0 < bmr ≤ mmr ≤ imr, and the forced equalities hold
    /// exactly after rounding.
    function testFuzz_ValidParams_DeriveOrderedRatios(uint256 riskSeed) public {
        (RiskShapeLib.Shape shape, uint64 imrIn, uint64 mmrFactor, uint64 bmrFactor) = RiskShapeLib.params(riskSeed);

        vm.prank(riskAdmin);
        registry.setRiskParams(riskUpdate(id, imrIn, mmrFactor, bmrFactor));
        (uint64 imr, uint64 mmr, uint64 bmr) = registry.riskParamsOf(id);

        assertEq(imr, imrIn, "imr stored as given");
        assertEq(mmr, CashLib.fracUp(imrIn, mmrFactor), "mmr = imr x mmrFactor, rounded up");
        assertEq(bmr, CashLib.fracUp(imrIn, bmrFactor), "bmr = imr x bmrFactor, rounded up");
        assertGt(bmr, 0, "bmr must be positive");
        assertLe(bmr, mmr, "bmr > mmr");
        assertLe(mmr, imr, "mmr > imr");
        if (RiskShapeLib.mmrEqualsImr(shape)) assertEq(mmr, imr, "MMR factor 1 must give MMR = IMR");
        if (RiskShapeLib.bmrEqualsMmr(shape)) assertEq(bmr, mmr, "equal factors must give BMR = MMR");
    }

    /// Arbitrary parameters around the bounds: setRiskParams succeeds exactly when
    /// MarginRiskLib.isValid holds, and otherwise reverts and leaves the market unchanged.
    function testFuzz_SetRiskParams_AcceptsExactlyValid(uint64 imr, uint64 mmrFactor, uint64 bmrFactor) public {
        imr = uint64(bound(imr, 0, 2e18));
        mmrFactor = uint64(bound(mmrFactor, 0, 2e18));
        bmrFactor = uint64(bound(bmrFactor, 0, 2e18));
        IMarketRegistry.MarketConfig memory before = registry.configOf(id);

        vm.prank(riskAdmin);
        if (MarginRiskLib.isValid(imr, mmrFactor, bmrFactor)) {
            registry.setRiskParams(riskUpdate(id, imr, mmrFactor, bmrFactor));
            IMarketRegistry.MarketConfig memory got = registry.configOf(id);
            assertEq(got.imrFraction, imr);
            assertEq(got.mmrFactor, mmrFactor);
            assertEq(got.bmrFactor, bmrFactor);
        } else {
            vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
            registry.setRiskParams(riskUpdate(id, imr, mmrFactor, bmrFactor));
            IMarketRegistry.MarketConfig memory got = registry.configOf(id);
            assertEq(got.imrFraction, before.imrFraction);
            assertEq(got.mmrFactor, before.mmrFactor);
            assertEq(got.bmrFactor, before.bmrFactor);
        }
    }
}
