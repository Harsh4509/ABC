// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {CashLib} from "src/libraries/CashLib.sol";

import {CallRecorder} from "../helpers/CallRecorder.sol";

/// @notice PositionManager mock mirroring the production contract's Executor-facing surface:
///         one net position per (account, market), per-market split factor with lazy rescale
///         (splitAdjustedPosition returns CURRENT-scale values; mutations persist the rebase),
///         realized PnL converted to USD at the touch's fx like production,
///         configurable pending accrual cash that liquidate/closeAtMark settle and return in
///         the DeltaResult. Cash and realized PnL are 1e18, floorDiv rounding like production.
contract MockPositionManager {
    using SafeCast for int256;
    using SafeCast for uint256;

    // production error shapes (same selectors as PositionManager's)
    error NoPosition(bytes32 account, uint16 marketId);
    error NotStrictReduction(bytes32 account, uint16 marketId);
    error ZeroDelta();

    CallRecorder public immutable recorder;

    struct Slot {
        int128 sizeRaw; // at sSnapshot scale
        uint128 entryRaw; // at sSnapshot scale
        uint128 sSnapshot;
        int256 pending; // unsettled accrual cash, 1e18
        bool exists;
    }

    mapping(bytes32 => mapping(uint16 => Slot)) internal slots;
    mapping(bytes32 => uint16[]) internal marketList;
    mapping(uint16 => uint128) internal splitFactor; // 0 => 1e18

    constructor(CallRecorder recorder_) {
        recorder = recorder_;
    }

    // ── test helpers ──
    function setPosition(bytes32 account, uint16 marketId, int128 size, uint128 entryPrice) external {
        Slot storage s = slots[account][marketId];
        if (!s.exists) {
            marketList[account].push(marketId);
            s.exists = true;
        }
        s.sizeRaw = size;
        s.entryRaw = entryPrice;
        s.sSnapshot = _S(marketId);
    }

    function setPending(bytes32 account, uint16 marketId, int256 pending) external {
        require(slots[account][marketId].exists, "no position");
        slots[account][marketId].pending = pending;
    }

    /// @dev Changes the market-wide split factor; existing positions keep their snapshot and
    ///      are rescaled in view / on settle, mirroring the lazy production semantics.
    function setSplit(uint16 marketId, uint128 s) external {
        require(s != 0, "zero split");
        splitFactor[marketId] = s;
    }

    /// @dev Test-only removal (production removes via close paths).
    function clearPosition(bytes32 account, uint16 marketId) external {
        if (slots[account][marketId].exists) _remove(account, marketId);
    }

    /// @dev Current-scale size shorthand for assertions.
    function sizeOf(bytes32 account, uint16 marketId) external view returns (int256 size) {
        (size,) = splitAdjustedPosition(account, marketId);
    }

    // ── IPositionManager surface consumed by Margin ──
    function splitAdjustedPosition(bytes32 account, uint16 marketId)
        public
        view
        returns (int256 size, uint256 entryPrice)
    {
        Slot storage s = slots[account][marketId];
        if (!s.exists || s.sizeRaw == 0) return (0, 0);
        (int128 sz, uint128 entry) = _rescaled(s, marketId);
        return (int256(sz), uint256(entry));
    }

    function countOf(bytes32 account) external view returns (uint256 n) {
        uint16[] storage list = marketList[account];
        for (uint256 i; i < list.length; ++i) {
            if (slots[account][list[i]].exists) ++n;
        }
    }

    function pendingCashflow(bytes32 account, uint16 marketId) external view returns (int256) {
        return slots[account][marketId].pending;
    }

    function openPositionsOf(bytes32 account) external view returns (IPositionManager.OpenPosition[] memory open) {
        uint16[] storage list = marketList[account];
        uint256 n;
        for (uint256 i; i < list.length; ++i) {
            if (slots[account][list[i]].exists) ++n;
        }
        open = new IPositionManager.OpenPosition[](n);
        uint256 k;
        for (uint256 i; i < list.length; ++i) {
            uint16 marketId = list[i];
            Slot storage s = slots[account][marketId];
            if (!s.exists) continue;
            (int256 size, uint256 entryPrice) = splitAdjustedPosition(account, marketId);
            open[k++] = IPositionManager.OpenPosition(marketId, size, entryPrice, s.pending);
        }
    }

    // ── IPositionManager surface consumed by the Executor ──
    /// @dev Production semantics: settle first (accruals + split rebase), then strict reduce
    ///      against the SETTLED size — opposite sign, never past zero. Realizes at execPrice.
    function liquidate(
        bytes32 account,
        uint16 marketId,
        int256 sizeDelta,
        uint256 execPrice,
        IMarketRegistry.Mark calldata mark
    ) external returns (IPositionManager.DeltaResult memory result) {
        recorder.record(string.concat("pm.liquidate:", _str(marketId)));
        if (sizeDelta == 0) revert ZeroDelta();
        Slot storage s = slots[account][marketId];
        if (!s.exists || s.sizeRaw == 0) revert NoPosition(account, marketId);

        result.accrualCashflow = _settle(s, marketId);

        int256 size = int256(s.sizeRaw);
        int256 newSize = size + sizeDelta;
        if ((sizeDelta > 0) == (size > 0) || (newSize != 0 && (newSize > 0) != (size > 0))) {
            revert NotStrictReduction(account, marketId);
        }

        result.realizedPnl = CashLib.toUsd(
            _floorDiv(-sizeDelta * (execPrice.toInt256() - uint256(s.entryRaw).toInt256()), 1e18), mark.fx
        );
        result.sizeAfter = newSize.toInt128();
        result.entryAfter = s.entryRaw;
        if (newSize == 0) {
            _remove(account, marketId);
        } else {
            s.sizeRaw = newSize.toInt128();
        }
    }

    /// @dev Production semantics: settle, realize the WHOLE side at mark, delete.
    function closeAtMark(bytes32 account, uint16 marketId, IMarketRegistry.Mark calldata mark)
        external
        returns (IPositionManager.DeltaResult memory result)
    {
        recorder.record(string.concat("pm.closeAtMark:", _str(marketId)));
        Slot storage s = slots[account][marketId];
        if (!s.exists || s.sizeRaw == 0) revert NoPosition(account, marketId);

        result.accrualCashflow = _settle(s, marketId);
        result.realizedPnl = CashLib.toUsd(
            _floorDiv(int256(s.sizeRaw) * (mark.price.toInt256() - uint256(s.entryRaw).toInt256()), 1e18), mark.fx
        );
        _remove(account, marketId);
    }

    // ── internals ──
    /// @dev Persist the split rebase (size × ratio, entry ÷ ratio — zero-PnL by construction)
    ///      and settle pending accrual cash, like production _settlePosition.
    function _settle(Slot storage s, uint16 marketId) internal returns (int256 owed) {
        (int128 size, uint128 entry) = _rescaled(s, marketId);
        s.sizeRaw = size;
        s.entryRaw = entry;
        s.sSnapshot = _S(marketId);
        owed = s.pending;
        s.pending = 0;
    }

    function _remove(bytes32 account, uint16 marketId) internal {
        delete slots[account][marketId];
        uint16[] storage list = marketList[account];
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == marketId) {
                list[i] = list[list.length - 1];
                list.pop();
                break;
            }
        }
    }

    function _S(uint16 marketId) internal view returns (uint128) {
        uint128 s = splitFactor[marketId];
        return s == 0 ? uint128(1e18) : s;
    }

    function _rescaled(Slot storage s, uint16 marketId) internal view returns (int128 size, uint128 entry) {
        uint128 sNow = _S(marketId);
        if (sNow == s.sSnapshot) return (s.sizeRaw, s.entryRaw);
        size = (int256(s.sizeRaw) * uint256(sNow).toInt256() / uint256(s.sSnapshot).toInt256()).toInt128();
        entry = (uint256(s.entryRaw) * uint256(s.sSnapshot) / uint256(sNow)).toUint128();
    }

    function _floorDiv(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b;
        if (a % b != 0 && (a < 0) != (b < 0)) q--;
    }

    function _str(uint16 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        bytes memory b;
        while (v != 0) {
            b = abi.encodePacked(uint8(48 + (v % 10)), b);
            v /= 10;
        }
        return string(b);
    }
}
