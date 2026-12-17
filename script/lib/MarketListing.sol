// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {console2} from "forge-std/console2.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {MarketEntry} from "./DeployConfig.sol";

/// @title  MarketListingLib
/// @notice Lists one config entry on the registry. Shared by Deploy and Reconcile so both list
///         a market the same way.
library MarketListingLib {
    function list(MarketRegistry mr, MarketEntry memory m) internal returns (uint16 id) {
        id = mr.listMarket(
            IMarketRegistry.MarketConfig({
                imrFraction: m.imrFraction,
                mmrFactor: m.mmrFactor,
                bmrFactor: m.bmrFactor,
                liqPenaltyRate: m.liqPenaltyRate,
                maxCommission: m.maxCommission,
                maxOINotionalLong: m.maxOINotionalLong,
                maxOINotionalShort: m.maxOINotionalShort,
                accrualCaps: IMarketRegistry.AccrualCaps({
                    maxFundingRate: m.maxFundingRate,
                    maxFundingMarkup: m.maxFundingMarkup,
                    maxBorrowRate: m.maxBorrowRate,
                    maxRollPerUnit: m.maxRollPerUnit,
                    maxDivPerUnit: m.maxDivPerUnit
                }),
                stepSize: m.stepSize,
                minSize: m.minSize,
                name: m.symbol
            })
        );
        console2.log("listed market", id, m.symbol);
    }
}
