// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {RoleBase} from "src/RoleBase.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

/// @dev Gives one address every named role on a contract. The caller must own it.
function grantAllRoles(address target, address holder) {
    RoleBase(target).setSecurityAdmin(holder);
    RoleBase(target).setRiskAdmin(holder);
    RoleBase(target).setOperator(holder);
}

/// @dev A one-entry batch for MarketRegistry.setRiskParams.
function riskUpdate(uint16 marketId, uint64 imrFraction, uint64 mmrFactor, uint64 bmrFactor)
    pure
    returns (IMarketRegistry.RiskParamsUpdate[] memory updates)
{
    updates = new IMarketRegistry.RiskParamsUpdate[](1);
    updates[0] = IMarketRegistry.RiskParamsUpdate(marketId, imrFraction, mmrFactor, bmrFactor);
}

/// @dev A one-entry batch for MarketRegistry.pauseMarkets.
function marketIds(uint16 marketId) pure returns (uint16[] memory ids) {
    ids = new uint16[](1);
    ids[0] = marketId;
}

/// @dev The market the unit tests list: IMR 10%, MMR 2%, BMR 0.5%, a 0.3% liquidation penalty,
///      a 0.1% commission cap, 1,000,000 of OI per side, every accrual cap at its ceiling and no
///      size rules.
function defaultMarketConfig(string memory name) pure returns (IMarketRegistry.MarketConfig memory c) {
    c.imrFraction = 0.1e18;
    c.mmrFactor = 0.2e18;
    c.bmrFactor = 0.05e18;
    c.liqPenaltyRate = 0.003e18;
    c.maxCommission = 0.001e18;
    c.maxOINotionalLong = 1_000_000e18;
    c.maxOINotionalShort = 1_000_000e18;
    c.accrualCaps = accrualCeilings();
    c.name = name;
}

/// @dev Every accrual cap at its ceiling (the MAX_* bounds in IMarketRegistry).
function accrualCeilings() pure returns (IMarketRegistry.AccrualCaps memory) {
    return IMarketRegistry.AccrualCaps({
        maxFundingRate: 0.01e18,
        maxFundingMarkup: 0.001e18,
        maxBorrowRate: 0.01e18,
        maxRollPerUnit: 0.01e18,
        maxDivPerUnit: 0.05e18
    });
}

/// @dev A one-entry batch for MarketRegistry.pushFunding.
function fundingUpdate(uint16 marketId, int256 rate, uint256 markup, uint256 usdPrice)
    pure
    returns (IMarketRegistry.FundingUpdate[] memory updates)
{
    updates = new IMarketRegistry.FundingUpdate[](1);
    updates[0] = IMarketRegistry.FundingUpdate(marketId, rate, markup, usdPrice);
}

/// @dev A one-entry batch for MarketRegistry.pushRoll.
function rollUpdate(uint16 marketId, int256 rollPerUnit) pure returns (IMarketRegistry.RollUpdate[] memory updates) {
    updates = new IMarketRegistry.RollUpdate[](1);
    updates[0] = IMarketRegistry.RollUpdate(marketId, rollPerUnit);
}

/// @dev A one-entry batch for MarketRegistry.pushBorrow.
function borrowUpdate(uint16 marketId, int256 shortRate, uint256 usdPrice)
    pure
    returns (IMarketRegistry.BorrowUpdate[] memory updates)
{
    updates = new IMarketRegistry.BorrowUpdate[](1);
    updates[0] = IMarketRegistry.BorrowUpdate(marketId, shortRate, usdPrice);
}

/// @dev A one-entry batch for MarketRegistry.pushDividend.
function dividendUpdate(uint16 marketId, int256 divPerUnitLong, int256 divPerUnitShort)
    pure
    returns (IMarketRegistry.DividendUpdate[] memory updates)
{
    updates = new IMarketRegistry.DividendUpdate[](1);
    updates[0] = IMarketRegistry.DividendUpdate(marketId, divPerUnitLong, divPerUnitShort);
}

/// @dev A one-entry batch for MarketRegistry.adjustAccruals.
function accrualAdjustment(
    uint16 marketId,
    int256 deltaLong,
    int256 deltaShort,
    IMarketRegistry.AdjustmentTarget target,
    string memory message
) pure returns (IMarketRegistry.AccrualAdjustment[] memory adjustments) {
    adjustments = new IMarketRegistry.AccrualAdjustment[](1);
    adjustments[0] = IMarketRegistry.AccrualAdjustment(marketId, deltaLong, deltaShort, target, message);
}
