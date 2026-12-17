// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {CLOSE_ALL, ITradeExecutor, OrderType, TimeInForce, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";

/// @notice The trade door's order-shape rules against an independent table: every order type,
///         with or without a trigger and a bound, IOC or GTC, reducing or not, reserved fields
///         set or clear, and a window that is open, not yet open or closed. The reference
///         decides the outcome; every other input is made valid, so a shape the table accepts
///         must fill and a shape it refuses must fail with the table's error.
contract TradeExecutorOrderShapeFuzzTest is FullStackTestBase {
    uint192 internal constant TRIGGER = MARK;

    struct Shape {
        uint8 orderType;
        bool hasTrigger;
        bool hasBound;
        bool gtc;
        bool reduceOnly;
        bool closeAll;
        bool reserved;
        bool reservedData;
        uint8 notBeforeCase; // 0: none, 1: past, 2: now, 3: future
        uint8 validUntilCase; // 0: none, 1: past, 2: now, 3: future
    }

    function setUp() public override {
        super.setUp();
        _openFundedAs({account: SUB, size: 10e18, collateral: 20_000e6});
    }

    /// @dev The table: what the door must answer for the shape, 0 when it must fill.
    function _expected(Shape memory s) internal pure returns (bytes4) {
        if (s.reserved || s.reservedData) return ITradeExecutor.ReservedNotZero.selector;
        OrderType t = OrderType(s.orderType);
        bool reduces = s.reduceOnly || s.closeAll;
        bool needTrigger = t != OrderType.MARKET && t != OrderType.LIMIT;
        bool needBound =
            t == OrderType.LIMIT || t == OrderType.STOP_LIMIT || t == OrderType.SL_LIMIT || t == OrderType.TP_LIMIT;
        bool needIoc =
            t == OrderType.MARKET || t == OrderType.STOP_MARKET || t == OrderType.SL_MARKET || t == OrderType.TP_MARKET;
        bool needGtc = t == OrderType.STOP_LIMIT || t == OrderType.SL_LIMIT || t == OrderType.TP_LIMIT;
        bool needReduce =
            t == OrderType.SL_MARKET || t == OrderType.SL_LIMIT || t == OrderType.TP_MARKET || t == OrderType.TP_LIMIT;
        if (needTrigger != s.hasTrigger) return ITradeExecutor.InvalidIntent.selector;
        if (needBound && !s.hasBound) return ITradeExecutor.InvalidIntent.selector;
        if (needIoc && s.gtc) return ITradeExecutor.InvalidIntent.selector;
        if (needGtc && !s.gtc) return ITradeExecutor.InvalidIntent.selector;
        if (needReduce && !reduces) return ITradeExecutor.InvalidIntent.selector;
        if (s.notBeforeCase == 3) return ITradeExecutor.NotYetValid.selector;
        if (s.validUntilCase == 1) return ITradeExecutor.Expired.selector;
        return bytes4(0);
    }

    function _build(Shape memory s) internal returns (TradeIntent memory o, uint256 fill) {
        bool reduces = s.reduceOnly || s.closeAll;
        o = _intent(s.closeAll ? CLOSE_ALL : (reduces ? int256(-1e18) : int256(1e18)));
        o.allowPartial = true;
        o.orderType = OrderType(s.orderType);
        o.reduceOnly = s.reduceOnly;
        o.timeInForce = s.gtc ? TimeInForce.GTC : TimeInForce.IOC;
        if (s.hasTrigger) o.triggerPrice = TRIGGER;
        // a bound every exec at MARK satisfies, on the adverse side of the trigger
        if (s.hasBound) o.priceBound = reduces ? MARK / 2 : MARK * 2;
        if (s.reserved) o.reserved = 1;
        if (s.reservedData) o.reservedData = bytes32(uint256(1));
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        uint64[4] memory times = [uint64(0), nowTs - 1, nowTs, nowTs + 1];
        o.notBefore = times[s.notBeforeCase];
        o.validUntil = times[s.validUntilCase];
        fill = s.closeAll ? 10e18 : 1e18;
    }

    function testFuzz_orderShape_shouldMatchTheTable(Shape memory s) public {
        s.orderType = uint8(bound(s.orderType, 0, uint8(type(OrderType).max)));
        s.notBeforeCase = uint8(bound(s.notBeforeCase, 0, 3));
        s.validUntilCase = uint8(bound(s.validUntilCase, 0, 3));
        (TradeIntent memory o, uint256 fill) = _build(s);
        bytes4 expected = _expected(s);
        bytes4 got = _tryExec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), fill);
        assertEq(got, expected, "the door and the table disagree on the shape");
    }

    /// @dev The full table, row by row, so every cell runs on every invocation, not only when
    ///      the fuzzer lands on it.
    function test_orderShape_everyRowOfTheTable() public {
        for (uint8 t; t <= uint8(type(OrderType).max); ++t) {
            for (uint256 bits; bits < 32; ++bits) {
                Shape memory s = Shape({
                    orderType: t,
                    hasTrigger: bits & 1 != 0,
                    hasBound: bits & 2 != 0,
                    gtc: bits & 4 != 0,
                    reduceOnly: bits & 8 != 0,
                    closeAll: bits & 16 != 0,
                    reserved: false,
                    reservedData: false,
                    notBeforeCase: 0,
                    validUntilCase: 0
                });
                uint256 snap = vm.snapshotState();
                (TradeIntent memory o, uint256 fill) = _build(s);
                bytes4 got = _tryExec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), fill);
                assertEq(got, _expected(s), string.concat("row ", vm.toString(t), "/", vm.toString(bits)));
                vm.revertToState(snap);
            }
        }
    }

    /// @dev The window edges: open from notBefore through validUntil inclusive.
    function test_orderWindow_edgesAreInclusive() public {
        for (uint8 nb; nb < 4; ++nb) {
            for (uint8 vu; vu < 4; ++vu) {
                Shape memory s;
                s.notBeforeCase = nb;
                s.validUntilCase = vu;
                uint256 snap = vm.snapshotState();
                (TradeIntent memory o, uint256 fill) = _build(s);
                bytes4 got = _tryExec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), fill);
                assertEq(got, _expected(s), string.concat("window ", vm.toString(nb), "/", vm.toString(vu)));
                vm.revertToState(snap);
            }
        }
    }
}
