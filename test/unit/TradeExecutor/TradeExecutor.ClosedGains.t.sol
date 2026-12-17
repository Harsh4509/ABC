// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {FundingIntent, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice TradeExecutor on closing and closed sessions: profit nobody can realize funds no new risk.
contract TradeExecutorClosedGainsTest is TradeExecutorTestBase {
    // ── closing and closed gains: profit nobody can realize funds no new risk ──

    function test_executeTradeIntent_whenFillOnClosingSession_shouldExecute() public {
        // the same fill that a CLOSED session refuses executes while CLOSING
        _fundSub(500e6);
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.CLOSING});
        _exec(_signAs(TRADER_PK, _limitIntent({sizeDelta: 1e18, limit: 2100e18})), _signQuotes(p), 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenRiskAddFundedByClosedGain_shouldRevert() public {
        // 10 @ 2,000 with 3,000; MKT closes at 2,500 (+5,000): equity 8,000, closedGains 5,000
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        PriceBundle memory frozen = _signQuotes(_sessions(Session.CLOSED, 2500e18, Session.OPEN, MARK));

        // +3 on MKT2: IMR 2,500 + 600 = 3,100 > 8,000 − 5,000 even though equity covers it
        TradeIntent memory o = _intent({sizeDelta: 3e18});
        o.marketId = MKT2;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(_signAs(TRADER_PK, o), frozen, 3e18);

        // +2 fits: IMR 2,900 ≤ 3,000
        o = _intent({sizeDelta: 2e18});
        o.marketId = MKT2;
        _exec(_signAs(TRADER_PK, o), frozen, 2e18);
        assertEq(_positionSizeOn(SUB, MKT2), 2e18);
    }

    function test_executeTradeIntent_whenRiskAddFundedByOpenGain_shouldExecute() public {
        // the trade the closed session refused: with MKT open at 2,500 the +5,000 counts
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory o = _intent({sizeDelta: 3e18});
        o.marketId = MKT2;
        _exec(_signAs(TRADER_PK, o), _signQuotes(_sessions(Session.OPEN, 2500e18, Session.OPEN, MARK)), 3e18);
        assertEq(_positionSizeOn(SUB, MKT2), 3e18);
    }

    function test_executeTradeIntent_whenRiskAddFundedByClosingGain_shouldRevert() public {
        // CLOSING at 2,500 with a fill: the leg trades, but its +5,000 funds no new risk
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({
            marketId: MKT, mark: 2500e18, exec: 2500e18, fx: 1e18, fillDelta: 0, session: Session.CLOSING
        });
        PriceBundle memory closing = _signQuotes(p);

        // +3 on the closing leg itself: IMR 13 × 2,500 × 10% = 3,250 > 3,000
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: 3e18})), closing, 3e18);

        // +1 fits: IMR 2,750 ≤ 3,000
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: 1e18})), closing, 1e18);
        assertEq(_positionSize(), 11e18);

        // reducing the closing leg realizes its profit: −5 at 2,500 against the blended entry
        // 22,500 / 11 banks 5 × 454.5454 = 2,272.727272 (rounded down to units)
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: -5e18})), closing, 5e18);
        assertEq(_positionSize(), 6e18);
        assertEq(am.balanceOf(SUB), 5_272_727_272);
    }

    function test_executeFundingIntent_whenWithdrawingAgainstClosedGain_shouldRevert() public {
        // 10 @ 2,000 with 3,000; MKT closes at 2,500: IMR 2,500, spendable 8,000 − 5,000 = 3,000
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: MKT, mark: 2500e18, exec: 0, fx: 1e18, fillDelta: 0, session: Session.CLOSED});
        PriceBundle memory frozen = _signQuotes(p);

        // −600 leaves 2,400 < 2,500 even though equity 7,400 is far above IMR
        FundingIntent memory f = _fundingIntent({amount: -600e6});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _execFunding(_signFundingAs(TRADER_PK, f), frozen);

        // −500 lands exactly on the line
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: -500e6})), frozen);
        assertEq(am.balanceOf(SUB), 2500e6);
    }

    function test_executeTradeIntent_whenRiskDownOrDepositWithClosedGain_shouldIgnoreTheGain() public {
        // 10 MKT @ 2,000 and 3 MKT2 @ 2,000 with 3,000: IMR 2,600. MKT closes at 2,500:
        // equity 8,000 is HEALTHY vs IMR 3,100, while 8,000 − 5,000 is not
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory o = _intent({sizeDelta: 3e18});
        o.marketId = MKT2;
        _exec(_signAs(TRADER_PK, o), _signQuotes(_sessions(Session.OPEN, MARK, Session.OPEN, MARK)), 3e18);
        PriceBundle memory frozen = _signQuotes(_sessions(Session.CLOSED, 2500e18, Session.OPEN, MARK));

        // a risk add is refused ...
        o = _intent({sizeDelta: 1e18});
        o.marketId = MKT2;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(_signAs(TRADER_PK, o), frozen, 1e18);

        // ... while a reduce on the open leg (HEALTHY stays HEALTHY on full equity) and a
        // plain deposit both go through
        o = _intent({sizeDelta: -1e18});
        o.marketId = MKT2;
        _exec(_signAs(TRADER_PK, o), frozen, 1e18);
        assertEq(_positionSizeOn(SUB, MKT2), 2e18);
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), frozen);
        assertEq(am.balanceOf(SUB), 3500e6);
    }

    /// @dev MKT and MKT2 marks with explicit sessions; an OPEN or CLOSING print also fills at its mark.
    function _sessions(Session a, uint192 markA, Session b, uint192 markB)
        internal
        view
        returns (MarketQuote[] memory p)
    {
        p = new MarketQuote[](2);
        p[0] = MarketQuote({
            marketId: MKT, mark: markA, exec: a == Session.CLOSED ? 0 : markA, fx: 1e18, fillDelta: 0, session: a
        });
        p[1] = MarketQuote({
            marketId: MKT2, mark: markB, exec: b == Session.CLOSED ? 0 : markB, fx: 1e18, fillDelta: 0, session: b
        });
    }
}
