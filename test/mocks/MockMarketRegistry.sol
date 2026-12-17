// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

/// @notice MarketRegistry mock exposing the subset Margin + Executor consume: per-market
///         risk fractions (riskParamsOf), liquidation penalty (liqPenaltyOf), commission cap
///         (maxCommissionOf, 0 until set), a min size (sizeRulesOf, 0 until set) and a settable
///         status (statusOf, NONE until set). Takes the derived fractions directly so Margin
///         can be tested at any value, and enforces the ordering production's riskParamsOf
///         always returns: 0 < bmr ≤ mmr ≤ imr.
contract MockMarketRegistry {
    error BadThresholds();

    struct Params {
        uint64 imrFraction;
        uint64 mmrFraction;
        uint64 bmrFraction;
        uint64 liqPenaltyRate;
    }

    mapping(uint16 => Params) internal _params;
    mapping(uint16 => IMarketRegistry.MarketStatus) internal _status;
    mapping(uint16 => uint64) internal _maxCommission;
    mapping(uint16 => uint96) internal _minSize;

    function setMarket(
        uint16 marketId,
        uint64 imrFraction_,
        uint64 mmrFraction_,
        uint64 bmrFraction_,
        uint64 liqPenaltyRate_
    ) external {
        if (bmrFraction_ == 0 || bmrFraction_ > mmrFraction_ || mmrFraction_ > imrFraction_) {
            revert BadThresholds();
        }
        _params[marketId] = Params(imrFraction_, mmrFraction_, bmrFraction_, liqPenaltyRate_);
    }

    function setMaxCommission(uint16 marketId, uint64 maxCommission_) external {
        _maxCommission[marketId] = maxCommission_;
    }

    function maxCommissionOf(uint16 marketId) external view returns (uint64) {
        return _maxCommission[marketId];
    }

    function setMinSize(uint16 marketId, uint96 minSize_) external {
        _minSize[marketId] = minSize_;
    }

    function sizeRulesOf(uint16 marketId) external view returns (uint96 stepSize, uint96 minSize) {
        return (0, _minSize[marketId]);
    }

    function setStatus(uint16 marketId, IMarketRegistry.MarketStatus status) external {
        _status[marketId] = status;
    }

    function statusOf(uint16 marketId) external view returns (IMarketRegistry.MarketStatus) {
        return _status[marketId];
    }

    function riskParamsOf(uint16 marketId) external view returns (uint64, uint64, uint64) {
        Params storage p = _params[marketId];
        return (p.imrFraction, p.mmrFraction, p.bmrFraction);
    }

    function riskParamsFor(uint16[] calldata marketIds)
        external
        view
        returns (IMarketRegistry.RiskParams[] memory params)
    {
        params = new IMarketRegistry.RiskParams[](marketIds.length);
        for (uint256 i; i < marketIds.length; ++i) {
            Params storage p = _params[marketIds[i]];
            params[i] = IMarketRegistry.RiskParams(p.imrFraction, p.mmrFraction, p.bmrFraction);
        }
    }

    function liqPenaltyOf(uint16 marketId) external view returns (uint64) {
        return _params[marketId].liqPenaltyRate;
    }

    function imrFraction(uint16 marketId) external view returns (uint256) {
        return _params[marketId].imrFraction;
    }
}
