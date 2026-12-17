// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, OrderType, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorOrdersTestBase} from "../../base/TradeExecutorOrdersTestBase.sol";

/// @notice TradeExecutor._priceFill: the session and exec checks and the price bound every
///         order type is held to.
contract TradeExecutorOrderPriceTest is TradeExecutorOrdersTestBase {
    // ── the market's quote ──

    function test_executeTradeIntent_whenSessionClosed_shouldRevert() public {
        // a fill against a closed session
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.CLOSED});

        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, MKT));
        _exec(_signAs(TRADER_PK, o), _signQuotes(p), 1e18);
    }

    function test_executeTradeIntent_whenExecMissing_shouldRevert() public {
        _fundSub(500e6);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MissingExec.selector, MKT));
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: 1e18})), _bundle({mark: MARK, exec: 0}), 1e18);
    }

    // ── every fill is at or better than priceBound ──
    function test_executeTradeIntent_whenFilledAtAndBeyondTheBound_shouldHoldEveryTypeToIt() public {
        _fund(alice, 1_000_000e6); // one fresh book per type and side
        for (uint8 t; t < TYPES; ++t) {
            _checkBound(OrderType(t), true);
            _checkBound(OrderType(t), false);
        }
    }

    function test_executeTradeIntent_whenNoBoundSet_shouldFillAtAnyExec() public {
        // priceBound 0 waives the band on the market types: a buy 25% over the mark, a
        // take-profit under its level
        bytes32 account = _openSub(alice);
        _openFundedAs({account: account, size: 2e18, collateral: 3000e6});

        _assertResult(_tryExecAt(_canonical(OrderType.MARKET, account), 2500e18, 1e18), 0, "MARKET");
        TradeIntent memory stop = _canonical(OrderType.STOP_MARKET, account);
        stop.priceBound = 0;
        _assertResult(_tryExecAt(stop, 2500e18, 1e18), 0, "STOP_MARKET");
        TradeIntent memory takeProfit = _canonical(OrderType.TP_MARKET, account);
        takeProfit.priceBound = 0;
        _assertResult(_tryExecAt(takeProfit, 1900e18, 1e18), 0, "TP_MARKET");
        assertEq(_positionSizeOf(account), 3e18);
    }

    function test_executeTradeIntent_whenBandSpansSplit_shouldCompareSplitInvariant() public {
        // fill × sNow vs priceBound × sAtCreation
        TradeIntent memory o = _fundedIntent({sizeDelta: 2e18, collateral: 500e6});
        o.priceBound = 2010e18;
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        marketRegistry.pushSplit(MKT, 4e18);

        // 503 × 4 = 2,012 old-scale
        vm.expectRevert(
            abi.encodeWithSelector(ITradeExecutor.PriceOutsideBand.selector, uint192(503e18), uint192(2010e18))
        );
        _exec(si, _bundle({mark: 503e18, exec: 503e18}), 8e18);

        // 502.5 × 4 = 2,010 old-scale
        _exec(si, _bundle({mark: 502.5e18, exec: 502.5e18}), 8e18);
        assertEq(_positionSize(), 8e18);

        // reverse split: back to 1e18, then 0.25×
        marketRegistry.pushSplit(MKT, 0.25e18); // 4e18 -> 1e18, 8 units -> 2 @ 2,010
        TradeIntent memory o2 = _fundedIntent({sizeDelta: 2e18, collateral: 500e6});
        o2.priceBound = 2010e18;
        SignedTradeIntent memory si2 = _signAs(TRADER_PK, o2);
        marketRegistry.pushSplit(MKT, 0.25e18); // 2 units @ 2,010 -> 0.5 @ 8,040

        // 8,041 × 0.25 = 2,010.25 old-scale — above the signed 2,010 cap
        vm.expectRevert(
            abi.encodeWithSelector(ITradeExecutor.PriceOutsideBand.selector, uint192(8041e18), uint192(2010e18))
        );
        _exec(si2, _bundle({mark: 8041e18, exec: 8041e18}), 0.5e18);

        // 8,040 × 0.25 = 2,010 old-scale
        _exec(si2, _bundle({mark: 8040e18, exec: 8040e18}), 0.5e18);
        assertEq(_positionSize(), 1e18); // 0.5 rescaled + 0.5 applied
    }

    function test_executeTradeIntent_whenConditionalMarketTypeFilledBeyondBound_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        // stop at 1,900 with 20 of room
        TradeIntent memory stop = _stopIntent({sizeDelta: -2e18, trigger: 1900e18, bound: 1880e18});
        _expectOutsideBand(stop, 1879e18, 1880e18, 2e18);
        _execAt(stop, 1880e18, 2e18);
        assertEq(_positionSize(), 8e18);

        // take-profit at 2,100 with 20 of room: a fill under the level but inside the room passes
        TradeIntent memory takeProfit = _takeProfitMarketIntent({sizeDelta: -2e18, trigger: 2100e18, bound: 2080e18});
        _expectOutsideBand(takeProfit, 2079e18, 2080e18, 2e18);
        _execAt(takeProfit, 2080e18, 2e18);
        assertEq(_positionSize(), 6e18);
    }

    function test_executeTradeIntent_whenTriggerNotReached_shouldStillFill() public {
        // the trigger is the sequencer's instruction: the chain holds a fill to priceBound only
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _execAt(_stopLossIntent({sizeDelta: -2e18, trigger: 1900e18}), 1950e18, 2e18); // above the stop
        assertEq(_positionSize(), 8e18);

        _execAt(_limitIntent({sizeDelta: 1e18, limit: 2000e18}), 1900e18, 1e18); // better than the limit
        assertEq(_positionSize(), 9e18);
    }

    function test_executeTradeIntent_whenCloseAllConditionalOrder_shouldTakeSideFromPosition() public {
        // a long's take-profit sells: its bound is a floor under the level
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory closeLong = _takeProfitMarketIntent({sizeDelta: CLOSE_ALL, trigger: 2100e18, bound: 2080e18});
        _expectOutsideBand(closeLong, 2079e18, 2080e18, 10e18);
        _execAt(closeLong, 2080e18, 10e18);
        assertEq(_positionSize(), 0);

        // a short's take-profit buys: its bound is a cap over the level
        _openFundedAs({account: SUB2, size: -10e18, collateral: 3000e6});
        TradeIntent memory closeShort =
            _takeProfitMarketIntent({sizeDelta: CLOSE_ALL, trigger: 1900e18, bound: 1920e18});
        closeShort.account = SUB2;
        _expectOutsideBand(closeShort, 1921e18, 1920e18, 10e18);
        _execAt(closeShort, 1920e18, 10e18);
        assertEq(_positionSizeOf(SUB2), 0);
    }

    // ── price matrix ──

    /// @dev A fill at the bound passes, one wei beyond it reverts, one wei better passes; the
    ///      side is the signed size's. A take-profit reduces: it sells a long or buys back a
    ///      short.
    function _checkBound(OrderType t, bool buys) internal {
        int256 book = buys && _shapeOf(t).reduces ? -10e18 : int256(10e18);
        bytes32 account = _freshBook(book);
        string memory label = string.concat(_typeName(t), buys ? ": buy" : ": sell");

        TradeIntent memory o = _canonical(t, account);
        o.sizeDelta = buys ? int256(1e18) : -1e18;
        o.priceBound = MARK; // every type's bound, at the mark
        _assertResult(_tryExecAt(o, buys ? MARK + 1 : MARK - 1, 1e18), ITradeExecutor.PriceOutsideBand.selector, label);
        _assertResult(_tryExecAt(o, MARK, 1e18), 0, label);

        TradeIntent memory next = _canonical(t, account);
        next.sizeDelta = o.sizeDelta;
        next.priceBound = MARK;
        _assertResult(_tryExecAt(next, buys ? MARK - 1 : MARK + 1, 1e18), 0, label);
        assertEq(_positionSizeOf(account), book + 2 * o.sizeDelta, label);
    }

    function _expectOutsideBand(TradeIntent memory o, uint192 exec, uint192 acceptable, uint256 fillSize) internal {
        PriceBundle memory b = _withFill(_bundle({mark: exec, exec: exec}), o, fillSize);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.PriceOutsideBand.selector, exec, acceptable));
        _execSigned(_signAs(TRADER_PK, o), b);
    }
}
