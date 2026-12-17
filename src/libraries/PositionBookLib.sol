// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {IMarketRegistry, SPLIT_ONE} from "../interfaces/IMarketRegistry.sol";
import {IPositionManager} from "../interfaces/IPositionManager.sol";

/**
 * @title PositionBookLib
 * @notice The footprint a position record leaves on its market's book, read from the
 *         stored fields. The book is the sum of footprints over live records, so a
 *         mutation moves it by the footprint after the touch minus the footprint before.
 */
library PositionBookLib {
    using SafeCast for uint256;

    /**
     * @notice A record's contribution to its market's book.
     * @param baseLong Base units if the record is long, else 0.
     * @param baseShort Base units if the record is short, else 0.
     * @param costBasis size × entry, signed like size; units × price.
     * @param accrualLong baseLong × the record's accrual snapshot; units × index.
     * @param accrualShort baseShort × the record's accrual snapshot; units × index.
     * @param livePositions 1 if the record holds a live position, else 0.
     */
    struct Footprint {
        uint256 baseLong;
        uint256 baseShort;
        int256 costBasis;
        int256 accrualLong;
        int256 accrualShort;
        uint256 livePositions;
    }

    /**
     * @notice The footprint of a record. Base units are |size| × 1e18 / splitFactorSnapshot,
     *         the scale positions accrue at; a split leaves them unchanged until the record's
     *         next settle rewrites size and snapshot together.
     * @param pos The position.
     * @return f The footprint.
     */
    function footprintOf(IPositionManager.Position memory pos) internal pure returns (Footprint memory f) {
        if (pos.size == 0) return f;
        f.livePositions = 1;
        uint256 base = SignedMath.abs(pos.size) * SPLIT_ONE / pos.splitFactorSnapshot;
        int256 accrual = base.toInt256() * pos.accrualSnapshot;
        f.costBasis = int256(pos.size) * int256(uint256(pos.entryPrice));
        if (pos.size > 0) {
            f.baseLong = base;
            f.accrualLong = accrual;
        } else {
            f.baseShort = base;
            f.accrualShort = accrual;
        }
    }

    /**
     * @notice The change of a record's footprint across a touch, as the registry consumes it.
     * @param before The footprint read before the touch.
     * @param after_ The footprint of the record after the touch; empty for a deleted record.
     * @return d The signed change of every footprint field.
     */
    function diff(Footprint memory before, Footprint memory after_)
        internal
        pure
        returns (IMarketRegistry.BookDelta memory d)
    {
        d.baseLong = after_.baseLong.toInt256() - before.baseLong.toInt256();
        d.baseShort = after_.baseShort.toInt256() - before.baseShort.toInt256();
        d.costBasis = after_.costBasis - before.costBasis;
        d.accrualLong = after_.accrualLong - before.accrualLong;
        d.accrualShort = after_.accrualShort - before.accrualShort;
        // forge-lint: disable-next-line(unsafe-typecast)
        d.livePositions = int256(after_.livePositions) - int256(before.livePositions);
    }
}
