// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

/// @notice Test-only reads of single MarketRegistry fields. The registry keeps only its whole-struct
///         views (configOf, stateOf) and the reads other contracts call, to stay small; these
///         rebuild the narrower reads the tests assert on from those views.
library RegistryViews {
    /// @dev The market's open interest, base units.
    function openInterestOf(MarketRegistry r, uint16 marketId) internal view returns (uint128 longOi, uint128 shortOi) {
        IMarketRegistry.MarketState memory s = r.stateOf(marketId);
        return (s.openInterestLong, s.openInterestShort);
    }

    /// @dev The market's live position count, across all accounts.
    function livePositionsOf(MarketRegistry r, uint16 marketId) internal view returns (uint256) {
        return r.stateOf(marketId).livePositions;
    }

    /// @dev The market's open-interest caps, USD notional.
    function oiCapsOf(MarketRegistry r, uint16 marketId) internal view returns (uint128 maxLong, uint128 maxShort) {
        IMarketRegistry.MarketConfig memory c = r.configOf(marketId);
        return (c.maxOINotionalLong, c.maxOINotionalShort);
    }

    /// @dev The market's accrual caps.
    function accrualCapsOf(MarketRegistry r, uint16 marketId)
        internal
        view
        returns (IMarketRegistry.AccrualCaps memory)
    {
        return r.configOf(marketId).accrualCaps;
    }

    /// @dev True only while the market is ACTIVE.
    function allowsNewRisk(MarketRegistry r, uint16 marketId) internal view returns (bool) {
        return r.statusOf(marketId) == IMarketRegistry.MarketStatus.ACTIVE;
    }

    /// @dev True while the market is ACTIVE or REDUCE_ONLY.
    function allowsTrading(MarketRegistry r, uint16 marketId) internal view returns (bool) {
        IMarketRegistry.MarketStatus s = r.statusOf(marketId);
        return s == IMarketRegistry.MarketStatus.ACTIVE || s == IMarketRegistry.MarketStatus.REDUCE_ONLY;
    }

    /// @dev Every market id ever assigned, in listing order: ids run from 1 to nextMarketId - 1.
    function allMarketIds(MarketRegistry r) internal view returns (uint16[] memory ids) {
        uint16 next = r.nextMarketId();
        ids = new uint16[](next - 1);
        for (uint16 id = 1; id < next; ++id) {
            ids[id - 1] = id;
        }
    }

    /// @dev A market's roll or dividend bound: the cap `fraction` of its stored mark, per current unit.
    function perUnitCap(MarketRegistry r, uint16 marketId, uint256 fraction) internal view returns (int256) {
        IMarketRegistry.MarketState memory s = r.stateOf(marketId);
        return int256(uint256(s.markValue) / s.splitFactor * fraction / 1e18);
    }
}
