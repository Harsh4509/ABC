// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {CLOSE_ALL, ITradeExecutor, OrderType, TimeInForce, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorOrdersTestBase} from "../../base/TradeExecutorOrdersTestBase.sol";

/// @notice TradeExecutor._verifyOrder: the shape each order type's signed intent must have.
///         The matrices derive every combination from the type table; the tests by hand cover
///         the rules with a story.
contract TradeExecutorOrderShapeTest is TradeExecutorOrdersTestBase {
    // ── the table ──
    function test_executeTradeIntent_whenEveryTypeTifAndPartialCombination_shouldFollowTheTable() public {
        _fund(alice, 1_000_000e6); // one fresh book per cell: 32 × 10 units of long OI
        marketRegistry.setOiCaps(MKT, 10_000_000e18, 10_000_000e18);
        for (uint8 t; t < TYPES; ++t) {
            for (uint8 tif; tif < 2; ++tif) {
                for (uint8 fillMode; fillMode < 2; ++fillMode) {
                    _checkCombination(OrderType(t), TimeInForce(tif), fillMode == 1);
                }
            }
        }
    }

    function test_executeTradeIntent_whenOneShapeFieldIsOff_shouldRejectItPerType() public {
        _fund(alice, 1_000_000e6); // one fresh book per perturbation
        for (uint8 t; t < TYPES; ++t) {
            _checkPerturbations(OrderType(t));
        }
    }

    // ── the rules with a story ──

    function test_executeTradeIntent_whenTakeProfitClosesAll_shouldExecute() public {
        // CLOSE_ALL reduces by definition: reduceOnly is not required
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory tp = _takeProfitIntent({sizeDelta: CLOSE_ALL, trigger: 2100e18, limit: 2100e18});
        tp.reduceOnly = false;
        _execAt(tp, 2100e18, 10e18);
        assertEq(_positionSize(), 0);

        _openFundedAs({account: SUB, size: 10e18, collateral: 0});
        TradeIntent memory tpMarket = _takeProfitMarketIntent({sizeDelta: CLOSE_ALL, trigger: 2100e18, bound: 0});
        tpMarket.reduceOnly = false;
        _execAt(tpMarket, 2100e18, 10e18);
        assertEq(_positionSize(), 0);
    }

    function test_executeTradeIntent_whenStopEntryOpens_shouldExecute() public {
        // a breakout buy: arm above the market, fill with slippage room past the stop
        _fundSub(500e6);
        _execAt(_stopIntent({sizeDelta: 1e18, trigger: 2100e18, bound: 2150e18}), 2120e18, 1e18);
        assertEq(_positionSize(), 1e18);

        _execAt(_stopLimitIntent({sizeDelta: 1e18, trigger: 2100e18, limit: 2110e18}), 2105e18, 1e18);
        assertEq(_positionSize(), 2e18);
    }

    function test_executeTradeIntent_whenSlippageBoundOnWrongSideOfTrigger_shouldRevertOnEitherSide() public {
        // a stop sell's bound must be at or below its trigger, a take-profit buy's at or above
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _expectInvalidIntent(_stopIntent({sizeDelta: -1e18, trigger: 1900e18, bound: 1950e18}));

        _openFundedAs({account: SUB2, size: -10e18, collateral: 3000e6});
        TradeIntent memory tpBuy = _takeProfitMarketIntent({sizeDelta: 1e18, trigger: 1900e18, bound: 1850e18});
        tpBuy.account = SUB2;
        _expectInvalidIntent(tpBuy);
    }

    /// @dev The canonical intent on a fresh 10-long book.
    function _fresh(OrderType t) internal returns (TradeIntent memory) {
        return _canonical(t, _freshBook(10e18));
    }

    // ── shape matrices ──

    /// @dev One cell of the type × TIF × allowPartial table, on a fresh book.
    function _checkCombination(OrderType t, TimeInForce tif, bool allowPartial) internal {
        bytes32 account = _freshBook(10e18);
        TradeIntent memory o = _canonical(t, account);
        o.timeInForce = tif;
        o.allowPartial = allowPartial;
        string memory label = _label(t, tif, allowPartial);

        bytes4 expected = _tableSays(t, tif);
        _assertResult(_tryExecAt(o, MARK, 1e18), expected, label);
        if (expected != 0) return;
        assertEq(_positionSizeOf(account), 10e18 + o.sizeDelta, label);
        assertEq(am.balanceOf(account), 3000e6, label);
    }

    /// @dev The table's verdict on a cell: the time in force the type takes.
    function _tableSays(OrderType t, TimeInForce tif) internal pure returns (bytes4) {
        Shape memory s = _shapeOf(t);
        bool tifOk = tif == TimeInForce.IOC ? s.iocOk : s.gtcOk;
        return tifOk ? bytes4(0) : ITradeExecutor.InvalidIntent.selector;
    }

    /// @dev From the type's canonical intent, one field off at a time.
    function _checkPerturbations(OrderType t) internal {
        Shape memory s = _shapeOf(t);
        TradeIntent memory o;

        // the trigger is present exactly on the conditional types
        o = _fresh(t);
        o.triggerPrice = s.hasTrigger ? 0 : MARK;
        _assertShape(o, ITradeExecutor.InvalidIntent.selector, t, "trigger flipped");

        // a limit is its bound; the market types may waive theirs
        o = _fresh(t);
        o.priceBound = 0;
        _assertShape(o, s.hasBound ? ITradeExecutor.InvalidIntent.selector : bytes4(0), t, "no bound");

        if (s.hasTrigger) {
            bool sells = s.reduces;
            // one wei beyond the trigger: slippage room on a market type, a limit past the
            // trigger on a limit type
            o = _fresh(t);
            o.priceBound = sells ? MARK - 1 : MARK + 1;
            _assertShape(o, bytes4(0), t, "bound beyond trigger");

            // one wei short of the trigger: a market type could never fill at its trigger; a
            // limit type rests there and fills at its limit
            o = _fresh(t);
            o.priceBound = sells ? MARK + 1 : MARK - 1;
            if (s.hasBound) {
                _assertResult(
                    _tryExecAt(o, o.priceBound, 1e18), 0, string.concat(_typeName(t), ": bound short of trigger")
                );
            } else {
                _assertShape(o, ITradeExecutor.InvalidIntent.selector, t, "bound short of trigger");
            }
        }

        // an exit reduces; every other type may
        o = _fresh(t);
        if (s.reduces) {
            o.reduceOnly = false;
            _assertShape(o, ITradeExecutor.InvalidIntent.selector, t, "exit not reduce-only");
        } else {
            o.reduceOnly = true;
            o.sizeDelta = -1e18;
            _assertShape(o, bytes4(0), t, "reduce-only");
        }

        // the reserved fields are empty on every type until an upgrade gives them a meaning; one
        // book serves both, since the check reverts before anything is filled
        o = _fresh(t);
        o.reserved = 1;
        _assertShape(o, ITradeExecutor.ReservedNotZero.selector, t, "reserved set");
        o.reserved = 0;
        o.reservedData = bytes32(uint256(1));
        _assertShape(o, ITradeExecutor.ReservedNotZero.selector, t, "reservedData set");
    }

    function _assertShape(TradeIntent memory o, bytes4 expected, OrderType t, string memory what) internal {
        _assertResult(_tryExecAt(o, MARK, 1e18), expected, string.concat(_typeName(t), ": ", what));
    }

    // ── by hand ──

    function _expectInvalidIntent(TradeIntent memory o) internal {
        vm.expectRevert(ITradeExecutor.InvalidIntent.selector);
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
    }
}
