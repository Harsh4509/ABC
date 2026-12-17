// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {
    MAX_BORROW_RATE,
    MAX_COMMISSION,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_LIQ_PENALTY,
    MAX_ROLL_PER_UNIT
} from "src/interfaces/IMarketRegistry.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

import {MarketRegistryTestBase} from "../../base/MarketRegistryTestBase.sol";
import {accrualCeilings, riskUpdate} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice MarketRegistry risk configuration: margin ratios, liquidation penalty, commission cap,
///         OI caps, size rules and accrual caps.
contract MarketRegistryRiskParamsTest is MarketRegistryTestBase {
    function test_setRiskParams_whenParamsValid_shouldStoreFactorsAndEmit() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MarginRiskParamsSet(id, 0.2e18, 0.5e18, 0.175e18);
        marketRegistry.setRiskParams(riskUpdate(id, 0.2e18, 0.5e18, 0.175e18));

        IMarketRegistry.MarketConfig memory got = marketRegistry.configOf(id);
        assertEq(got.imrFraction, 0.2e18);
        assertEq(got.mmrFactor, 0.5e18);
        assertEq(got.bmrFactor, 0.175e18);
        assertEq(marketRegistry.liqPenaltyOf(id), 0.003e18);
    }

    function test_riskParamsOf_whenListed_shouldDeriveMmrAndBmrFromImr() public {
        uint16 id = _list(); // imr 10%, factors 0.2 / 0.05

        (uint64 imr, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(id);
        assertEq(imr, 0.1e18);
        assertEq(mmr, 0.02e18);
        assertEq(bmr, 0.005e18);
    }

    function test_riskParamsOf_whenOnlyImrChanges_shouldScaleMmrAndBmr() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        marketRegistry.setRiskParams(riskUpdate(id, 0.024e18, 0.5e18, 0.175e18));
        (uint64 imr, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(id);
        assertEq(imr, 0.024e18);
        assertEq(mmr, 0.012e18);
        assertEq(bmr, 0.0042e18);

        vm.prank(riskAdmin);
        marketRegistry.setRiskParams(riskUpdate(id, 0.048e18, 0.5e18, 0.175e18));
        (imr, mmr, bmr) = marketRegistry.riskParamsOf(id);
        assertEq(imr, 0.048e18);
        assertEq(mmr, 0.024e18);
        assertEq(bmr, 0.0084e18);
    }

    function test_riskParamsOf_whenProductInexact_shouldRoundUp() public {
        uint16 id = _list();

        // 0.007e18 × 0.333333333333333333 = 2333333333333333.331 → ceil 2333333333333334
        vm.prank(riskAdmin);
        marketRegistry.setRiskParams(riskUpdate(id, 0.007e18, 333_333_333_333_333_333, 0.05e18));
        (, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(id);
        assertEq(mmr, 2_333_333_333_333_334);
        assertEq(bmr, 0.00035e18);
    }

    function test_riskParamsFor_whenSeveralMarkets_shouldMatchRiskParamsOfInOrder() public {
        uint16 first = _list();
        uint16 second = _listFresh();

        uint16[] memory ids = new uint16[](3);
        ids[0] = second;
        ids[1] = 9; // unlisted
        ids[2] = first;
        IMarketRegistry.RiskParams[] memory params = marketRegistry.riskParamsFor(ids);

        assertEq(params.length, 3);
        for (uint256 i; i < 3; ++i) {
            (uint64 imr, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(ids[i]);
            assertEq(params[i].imrFraction, imr);
            assertEq(params[i].mmrFraction, mmr);
            assertEq(params[i].bmrFraction, bmr);
        }
        assertGt(params[0].imrFraction, 0);
        assertEq(params[1].imrFraction, 0);
    }

    function test_riskParamsOf_whenMarketUnknown_shouldReturnZeros() public view {
        (uint64 imr, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(9);
        assertEq(imr, 0);
        assertEq(mmr, 0);
        assertEq(bmr, 0);
    }

    function test_setRiskParams_whenAtEveryBound_shouldPass() public {
        uint16 id = _list();
        uint64 minImr = uint64(MarginRiskLib.MIN_IMR);
        uint64 maxImr = uint64(MarginRiskLib.MAX_IMR);
        uint64 minMmrF = uint64(MarginRiskLib.MIN_MMR_FACTOR);
        uint64 maxMmrF = uint64(MarginRiskLib.MAX_MMR_FACTOR);
        uint64 minBmrF = uint64(MarginRiskLib.MIN_BMR_FACTOR);

        vm.startPrank(riskAdmin);
        // the lowest MMR is under the fixture's commission cap, which has to come down first
        marketRegistry.setMaxCommission(id, 0.0002e18);
        // 500x with both factor floors: MMR 0.02%, BMR 0.01%
        marketRegistry.setRiskParams(riskUpdate(id, minImr, minMmrF, minBmrF));
        (uint64 imr, uint64 mmr, uint64 bmr) = marketRegistry.riskParamsOf(id);
        assertEq(imr, 0.002e18);
        assertEq(mmr, 0.0002e18);
        assertEq(bmr, 0.0001e18);

        // 1x with every ratio collapsed onto IMR
        marketRegistry.setRiskParams(riskUpdate(id, maxImr, maxMmrF, maxMmrF));
        (imr, mmr, bmr) = marketRegistry.riskParamsOf(id);
        assertEq(imr, 1e18);
        assertEq(mmr, 1e18);
        assertEq(bmr, 1e18);

        // BMR factor equal to the MMR factor
        marketRegistry.setRiskParams(riskUpdate(id, 0.1e18, 0.4e18, 0.4e18));
        (, mmr, bmr) = marketRegistry.riskParamsOf(id);
        assertEq(mmr, bmr);
        vm.stopPrank();
    }

    function test_setRiskParams_whenOutOfBounds_shouldRevert() public {
        uint16 id = _list();
        uint64 minImr = uint64(MarginRiskLib.MIN_IMR);
        uint64 maxImr = uint64(MarginRiskLib.MAX_IMR);
        uint64 minMmrF = uint64(MarginRiskLib.MIN_MMR_FACTOR);
        uint64 maxMmrF = uint64(MarginRiskLib.MAX_MMR_FACTOR);
        uint64 minBmrF = uint64(MarginRiskLib.MIN_BMR_FACTOR);

        vm.startPrank(riskAdmin);
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, minImr - 1, 0.5e18, 0.175e18)); // above 500x
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, maxImr + 1, 0.5e18, 0.175e18)); // below 1x
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.1e18, minMmrF - 1, minBmrF));
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.1e18, maxMmrF + 1, 0.175e18));
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.1e18, 0.5e18, minBmrF - 1));
        vm.expectRevert(IMarketRegistry.InvalidRiskParams.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.1e18, 0.5e18, 0.5e18 + 1)); // BMR above MMR
        vm.stopPrank();
    }

    function test_setRiskParams_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setRiskParams(riskUpdate(9, 0.2e18, 0.5e18, 0.175e18));
    }

    function test_setRiskParams_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setRiskParams(riskUpdate(id, 0.2e18, 0.5e18, 0.175e18));
    }

    function test_setRiskParams_whenCallerNotOperatorOrRiskAdmin_shouldRevert() public {
        uint16 id = _list();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotOperatorOrRiskAdmin.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.2e18, 0.5e18, 0.175e18));

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotOperatorOrRiskAdmin.selector);
        marketRegistry.setRiskParams(riskUpdate(id, 0.2e18, 0.5e18, 0.175e18));
    }

    function test_setRiskParams_whenOperator_shouldApply() public {
        uint16 id = _list();

        vm.prank(operator);
        marketRegistry.setRiskParams(riskUpdate(id, 0.2e18, 0.5e18, 0.175e18));
        assertEq(marketRegistry.configOf(id).imrFraction, 0.2e18);
    }

    function test_setRiskParams_whenBatched_shouldApplyEachInOrderAndEmit() public {
        uint16 a = _list();
        uint16 b = _list();
        IMarketRegistry.RiskParamsUpdate[] memory updates = new IMarketRegistry.RiskParamsUpdate[](3);
        updates[0] = IMarketRegistry.RiskParamsUpdate(a, 0.2e18, 0.5e18, 0.175e18);
        updates[1] = IMarketRegistry.RiskParamsUpdate(b, 0.3e18, 0.4e18, 0.1e18);
        // a later entry for the same market wins
        updates[2] = IMarketRegistry.RiskParamsUpdate(a, 0.25e18, 0.6e18, 0.2e18);

        for (uint256 i; i < updates.length; ++i) {
            vm.expectEmit(true, false, false, true, address(marketRegistry));
            emit IMarketRegistry.MarginRiskParamsSet(
                updates[i].marketId, updates[i].imrFraction, updates[i].mmrFactor, updates[i].bmrFactor
            );
        }
        vm.prank(operator);
        marketRegistry.setRiskParams(updates);

        IMarketRegistry.MarketConfig memory ca = marketRegistry.configOf(a);
        IMarketRegistry.MarketConfig memory cb = marketRegistry.configOf(b);
        assertEq(ca.imrFraction, 0.25e18);
        assertEq(ca.mmrFactor, 0.6e18);
        assertEq(ca.bmrFactor, 0.2e18);
        assertEq(cb.imrFraction, 0.3e18);
        assertEq(cb.mmrFactor, 0.4e18);
        assertEq(cb.bmrFactor, 0.1e18);
    }

    function test_setRiskParams_whenAnyEntryInvalid_shouldRevertWholeBatch() public {
        uint16 a = _list();
        IMarketRegistry.RiskParamsUpdate[] memory updates = new IMarketRegistry.RiskParamsUpdate[](2);
        updates[0] = IMarketRegistry.RiskParamsUpdate(a, 0.2e18, 0.5e18, 0.175e18);
        updates[1] = IMarketRegistry.RiskParamsUpdate(9, 0.2e18, 0.5e18, 0.175e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setRiskParams(updates);
        assertEq(marketRegistry.configOf(a).imrFraction, _cfg().imrFraction, "first entry rolled back");
    }

    function test_setLiqPenaltyRate_whenValid_shouldUpdateAndEmit() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.LiqPenaltyRateSet(id, 0.004e18);
        marketRegistry.setLiqPenaltyRate(id, 0.004e18);

        assertEq(marketRegistry.liqPenaltyOf(id), 0.004e18);
    }

    function test_setLiqPenaltyRate_whenAboveMax_shouldRevert() public {
        uint16 id = _list();
        uint64 tooHigh = uint64(MAX_LIQ_PENALTY + 1);

        vm.prank(riskAdmin);
        vm.expectRevert(IMarketRegistry.ParamOutOfBounds.selector);
        marketRegistry.setLiqPenaltyRate(id, tooHigh);
    }

    function test_setLiqPenaltyRate_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setLiqPenaltyRate(id, 0.004e18);
    }

    function test_setLiqPenaltyRate_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setLiqPenaltyRate(9, 0.004e18);
    }

    function test_setLiqPenaltyRate_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setLiqPenaltyRate(id, 1);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setLiqPenaltyRate(id, 1);
    }

    function test_setMaxCommission_whenCapValid_shouldUpdateAndEmit() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.MaxCommissionSet(id, 0.002e18);
        marketRegistry.setMaxCommission(id, 0.002e18);
        assertEq(marketRegistry.maxCommissionOf(id), 0.002e18);
    }

    function test_setMaxCommission_whenCapAboveMax_shouldRevert() public {
        uint16 id = _list();
        uint64 capTooHigh = uint64(MAX_COMMISSION + 1);

        vm.prank(riskAdmin);
        vm.expectRevert(IMarketRegistry.ParamOutOfBounds.selector);
        marketRegistry.setMaxCommission(id, capTooHigh);
    }

    function test_setMaxCommission_whenCapAtMmr_shouldUpdateAndOneAbove_shouldRevert() public {
        uint16 id = _list();
        vm.startPrank(riskAdmin);
        marketRegistry.setRiskParams(riskUpdate(id, 0.008e18, 0.5e18, 0.175e18)); // MMR 0.4%, below MAX_COMMISSION
        (, uint64 mmr,) = marketRegistry.riskParamsOf(id);

        marketRegistry.setMaxCommission(id, mmr);
        assertEq(marketRegistry.maxCommissionOf(id), mmr);

        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.CommissionAboveMmr.selector, mmr + 1, mmr));
        marketRegistry.setMaxCommission(id, mmr + 1);
        vm.stopPrank();
    }

    function test_setMaxCommission_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setMaxCommission(id, 0.002e18);
    }

    function test_setMaxCommission_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setMaxCommission(9, 0.002e18);
    }

    function test_setMaxCommission_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setMaxCommission(id, 1);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setMaxCommission(id, 1);
    }

    function test_setRiskParams_whenMmrWouldFallBelowCommissionCap_shouldRevert() public {
        uint16 id = _list();
        uint64 cap = marketRegistry.maxCommissionOf(id); // 0.1%

        // IMR 0.5% x factor 0.1 = MMR 0.05%, under the cap
        vm.startPrank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.CommissionAboveMmr.selector, cap, uint64(0.0005e18)));
        marketRegistry.setRiskParams(riskUpdate(id, 0.005e18, 0.1e18, 0.05e18));

        // lowering the cap first lets the same parameters through
        marketRegistry.setMaxCommission(id, 0.0005e18);
        marketRegistry.setRiskParams(riskUpdate(id, 0.005e18, 0.1e18, 0.05e18));
        vm.stopPrank();
        (, uint64 mmr,) = marketRegistry.riskParamsOf(id);
        assertEq(mmr, 0.0005e18);
    }

    function test_setOiCaps_whenCapsValid_shouldUpdateAndEmit() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.OiCapsSet(id, 5e18, 6e18);
        marketRegistry.setOiCaps(id, 5e18, 6e18);
        (uint128 maxLong, uint128 maxShort) = marketRegistry.oiCapsOf(id);
        assertEq(maxLong, 5e18);
        assertEq(maxShort, 6e18);
    }

    function test_setOiCaps_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setOiCaps(id, 1, 1);
    }

    function test_setOiCaps_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setOiCaps(9, 1, 1);
    }

    function test_setOiCaps_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setOiCaps(id, 1, 1);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setOiCaps(id, 1, 1);
    }

    function test_setSizeRules_whenRulesValid_shouldUpdateAndEmit() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.SizeRulesSet(id, 0.01e18, 0.05e18);
        marketRegistry.setSizeRules(id, 0.01e18, 0.05e18);
        (uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(id);
        assertEq(stepSize, 0.01e18);
        assertEq(minSize, 0.05e18);

        // back to no rules
        vm.prank(riskAdmin);
        marketRegistry.setSizeRules(id, 0, 0);
        (stepSize, minSize) = marketRegistry.sizeRulesOf(id);
        assertEq(stepSize, 0);
        assertEq(minSize, 0);
    }

    function test_setSizeRules_whenMinSizeNotMultipleOfStepSize_shouldRevert() public {
        uint16 id = _list();

        vm.prank(riskAdmin);
        vm.expectRevert(IMarketRegistry.InvalidSizeRules.selector);
        marketRegistry.setSizeRules(id, 0.01e18, 0.055e18);
    }

    function test_setSizeRules_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setSizeRules(id, 0.01e18, 0.05e18);
    }

    function test_setSizeRules_whenMarketUnknown_shouldRevert() public {
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setSizeRules(9, 0.01e18, 0.05e18);
    }

    function test_setSizeRules_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();
        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setSizeRules(id, 0.01e18, 0.05e18);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setSizeRules(id, 0.01e18, 0.05e18);
    }

    function test_setAccrualCaps_whenCapsValid_shouldUpdateAndEmit() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps =
            IMarketRegistry.AccrualCaps(0.002e18, 0.0005e18, 0.003e18, 0.004e18, 0.01e18);

        vm.prank(riskAdmin);
        vm.expectEmit(true, false, false, true);
        emit IMarketRegistry.AccrualCapsSet(id, caps);
        marketRegistry.setAccrualCaps(id, caps);

        assertEq(abi.encode(marketRegistry.accrualCapsOf(id)), abi.encode(caps));
    }

    function test_setAccrualCaps_whenAtCeiling_shouldPass() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps = IMarketRegistry.AccrualCaps(
            uint64(MAX_FUNDING_RATE),
            uint64(MAX_FUNDING_MARKUP),
            uint64(MAX_BORROW_RATE),
            uint64(MAX_ROLL_PER_UNIT),
            uint64(MAX_DIV_PER_UNIT)
        );

        vm.prank(riskAdmin);
        marketRegistry.setAccrualCaps(id, caps);

        assertEq(abi.encode(marketRegistry.accrualCapsOf(id)), abi.encode(caps));
    }

    function test_setAccrualCaps_whenAboveCeiling_shouldRevert() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps;

        caps = accrualCeilings();
        caps.maxFundingRate += 1;
        _expectSetCapsRevert(id, caps);

        caps = accrualCeilings();
        caps.maxFundingMarkup += 1;
        _expectSetCapsRevert(id, caps);

        caps = accrualCeilings();
        caps.maxBorrowRate += 1;
        _expectSetCapsRevert(id, caps);

        caps = accrualCeilings();
        caps.maxRollPerUnit += 1;
        _expectSetCapsRevert(id, caps);

        caps = accrualCeilings();
        caps.maxDivPerUnit += 1;
        _expectSetCapsRevert(id, caps);
    }

    function test_setAccrualCaps_whenMarketDelisted_shouldRevert() public {
        uint16 id = _delist();
        IMarketRegistry.AccrualCaps memory caps = accrualCeilings();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketDelisted.selector, id));
        marketRegistry.setAccrualCaps(id, caps);
    }

    function test_setAccrualCaps_whenMarketUnknown_shouldRevert() public {
        IMarketRegistry.AccrualCaps memory caps = accrualCeilings();

        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.UnknownMarket.selector, uint16(9)));
        marketRegistry.setAccrualCaps(9, caps);
    }

    function test_setAccrualCaps_whenCallerNotRiskAdmin_shouldRevert() public {
        uint16 id = _list();
        IMarketRegistry.AccrualCaps memory caps = accrualCeilings();

        vm.prank(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setAccrualCaps(id, caps);

        vm.prank(owner);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        marketRegistry.setAccrualCaps(id, caps);
    }

    function _expectSetCapsRevert(uint16 id, IMarketRegistry.AccrualCaps memory caps) internal {
        vm.prank(riskAdmin);
        vm.expectRevert(IMarketRegistry.ParamOutOfBounds.selector);
        marketRegistry.setAccrualCaps(id, caps);
    }
}
