// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {CLOSE_ALL, OrderType, TimeInForce, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "./TradeExecutorTestBase.sol";

/// @notice Shared base for what each order type does when it is filled: the type table as data
///         (_shapeOf) and the fixtures the shape, fill and price tests derive their matrices from.
abstract contract TradeExecutorOrdersTestBase is TradeExecutorTestBase {
    using NonceLib for uint256;

    /// @dev What a type requires of the signed shape: one row per type of the table.
    struct Shape {
        bool hasTrigger; // arms at a trigger: the conditional types
        bool hasBound; // the bound is the limit, nonzero: the limit types
        bool reduces; // reduceOnly or CLOSE_ALL: the exits, stop-losses and take-profits
        bool iocOk;
        bool gtcOk;
    }

    uint8 internal constant TYPES = 8;

    // ── the type table ──

    /// @dev The table, one row per type: hasTrigger, hasBound, reduces, iocOk, gtcOk.
    function _shapeOf(OrderType t) internal pure returns (Shape memory) {
        if (t == OrderType.MARKET) return Shape(false, false, false, true, false);
        if (t == OrderType.LIMIT) return Shape(false, true, false, true, true);
        if (t == OrderType.STOP_MARKET) return Shape(true, false, false, true, false);
        if (t == OrderType.STOP_LIMIT) return Shape(true, true, false, false, true);
        if (t == OrderType.SL_MARKET) return Shape(true, false, true, true, false);
        if (t == OrderType.SL_LIMIT) return Shape(true, true, true, false, true);
        if (t == OrderType.TP_MARKET) return Shape(true, false, true, true, false);
        return Shape(true, true, true, false, true); // TP_LIMIT
    }

    function _typeName(OrderType t) internal pure returns (string memory) {
        if (t == OrderType.MARKET) return "MARKET";
        if (t == OrderType.LIMIT) return "LIMIT";
        if (t == OrderType.STOP_MARKET) return "STOP_MARKET";
        if (t == OrderType.STOP_LIMIT) return "STOP_LIMIT";
        if (t == OrderType.SL_MARKET) return "SL_MARKET";
        if (t == OrderType.SL_LIMIT) return "SL_LIMIT";
        if (t == OrderType.TP_MARKET) return "TP_MARKET";
        return "TP_LIMIT";
    }

    /// @dev The type's canonical valid intent on `account`: one unit, every price at MARK, the
    ///      type's own time in force, partial fills allowed. An exit sells one unit of a long,
    ///      reduce-only.
    function _canonical(OrderType t, bytes32 account) internal returns (TradeIntent memory o) {
        Shape memory s = _shapeOf(t);
        o = _marketIntent({sizeDelta: s.reduces ? -1e18 : int256(1e18)});
        o.account = account;
        o.orderType = t;
        if (s.hasTrigger) o.triggerPrice = MARK;
        if (s.hasTrigger || s.hasBound) o.priceBound = MARK;
        if (!s.iocOk) o.timeInForce = TimeInForce.GTC;
        o.reduceOnly = s.reduces;
    }

    function _label(OrderType t, TimeInForce tif, bool allowPartial) internal pure returns (string memory) {
        return
            string.concat(_typeName(t), tif == TimeInForce.IOC ? " IOC" : " GTC", allowPartial ? " partial" : " whole");
    }

    /// @dev `got` is the outcome of a _tryExec: a revert selector, or zero on success.
    function _assertResult(bytes4 got, bytes4 expected, string memory label) internal pure {
        assertEq(bytes32(got), bytes32(expected), label);
    }
}
