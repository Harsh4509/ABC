// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager} from "./IAccountManager.sol";
import {IMargin} from "./IMargin.sol";
import {IPositionManager} from "./IPositionManager.sol";
import {IPricingBase} from "./IPricingBase.sol";

/**
 * @notice The commission the keeper charges on a trade fill or a partial liquidation, set off
 *         chain per operation.
 * @param rate WAD fraction of the USD notional filled at the exec price; 0 charges nothing and
 *        ignores the shares. On a trade, at most the intent's maxCommissionRate and the market's
 *        cap; on a liquidation, at most the cap of every reduced market.
 * @param shares Who receives it and in what parts (see IAccountManager.chargeCommission).
 */
struct Commission {
    uint64 rate;
    IAccountManager.CommissionShare[] shares;
}

/**
 * @title IExecutorBase
 * @notice What the position-moving doors (trade, liquidation) share on top of the pricing
 *         base: the downstream wiring and the fill errors.
 */
interface IExecutorBase is IPricingBase {
    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when a fill is required but the market's quote carries no exec price.
    error MissingExec(uint16 marketId);
    /**
     * @notice Thrown when a signed fill is on the wrong side: on a trade, a buy fill for an
     *         intent that sells now or a sell fill for one that buys; on a liquidation, a fill
     *         that adds to the position instead of reducing it.
     */
    error WrongFillSide(uint16 marketId);
    /// @notice Thrown when a fill, a trigger or a forced close targets a CLOSED session.
    error MarketClosed(uint16 marketId);
    /**
     * @notice Thrown when the commission rate exceeds `max`: on a trade the lower of the
     *         intent's maxCommissionRate and the market's cap, on a liquidation a reduced
     *         market's cap.
     */
    error CommissionTooHigh(uint64 rate, uint64 max);

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The Margin risk engine.
     * @return The Margin contract.
     */
    function margin() external view returns (IMargin);

    /**
     * @notice The account ledger.
     * @return The AccountManager contract.
     */
    function accountManager() external view returns (IAccountManager);

    /**
     * @notice The position manager.
     * @return The PositionManager contract.
     */
    function positionManager() external view returns (IPositionManager);
}
