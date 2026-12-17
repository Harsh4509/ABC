// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginState} from "src/interfaces/IMargin.sol";
import {FundingIntent, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice TradeExecutor margin envelope: every operation shape gated by the account state,
///         the MMR border and risk-down rules.
contract TradeExecutorMarginGatesTest is TradeExecutorTestBase {
    // ── margin envelope: _applyFill ──
    // baseline 10-long @ 2,000 with 3,000 collateral; the mark sets the state:
    // 2,000 HEALTHY (eq 3,000 >= imr 2,000) | 1,850 RESTRICTED (eq 1,500)
    // 1,720 LIQUIDATABLE (eq 200, mmr 344)  | 1,705 BACKSTOP (eq 50 < bmr 85.25)

    // ── state × operation batteries: every operation shape against a fresh baseline ──

    function test_executeTradeIntent_whenHealthy_shouldGateAllOperations() public {
        _healthyBattery({isLong: true});
        _healthyBattery({isLong: false});
    }

    function test_executeTradeIntent_whenRestricted_shouldGateAllOperations() public {
        // long RESTRICTED at 1,850, short at 2,150: eq 1,500 < imr on both books
        _restrictedBattery({isLong: true, px: 1850e18});
        _restrictedBattery({isLong: false, px: 2150e18});
    }

    function test_executeTradeIntent_whenLiquidatable_shouldGateAllOperations() public {
        // long at 1,720 (eq 200, mmr 344), short at 2,280 (eq 200, mmr 456)
        _belowMmrBattery({isLong: true, px: 1720e18, pre: MarginState.LIQUIDATABLE});
        _belowMmrBattery({isLong: false, px: 2280e18, pre: MarginState.LIQUIDATABLE});
    }

    function test_executeTradeIntent_whenBackstop_shouldGateAllOperations() public {
        // long at 1,705 (eq 50 < bmr 85.25), short at 2,295 (eq 50 < bmr 114.75)
        _belowMmrBattery({isLong: true, px: 1705e18, pre: MarginState.BACKSTOP});
        _belowMmrBattery({isLong: false, px: 2295e18, pre: MarginState.BACKSTOP});
    }

    function test_executeTradeIntent_whenFreeOnMmrLine_shouldGateByOneWei() public {
        // eq 340 == mmr 340 at 1,700
        _mmrBorder({isLong: true, px: 1700e18, collateral: 3340e6});
        // eq 460 == mmr 460 at 2,300
        _mmrBorder({isLong: false, px: 2300e18, collateral: 3460e6});
    }

    function test_executeTradeIntent_whenOpenExceedsMargin_shouldRevert() public {
        // eq 1,999 < imr 2,000 blocks the open
        TradeIntent memory thin = _fundedIntent({sizeDelta: 10e18, collateral: 1999e6});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(_signAs(TRADER_PK, thin), _bundle({mark: MARK, exec: MARK}), 10e18);

        _exec(
            _signAs(TRADER_PK, _fundedIntent({sizeDelta: 10e18, collateral: 2000e6})),
            _bundle({mark: MARK, exec: MARK}),
            10e18
        );
        assertEq(_positionSize(), 10e18);
        // eq 2,000 == imr 2,000: HEALTHY is inclusive
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));
    }

    function test_executeTradeIntent_whenRiskDownWorsensState_shouldRevert() public {
        // a band-less -8 filled at 1,650 against mark 2,000 burns 2,800 cash ->
        // eq 200 < post imr 400: HEALTHY -> RESTRICTED
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        TradeIntent memory abusive = _intent({sizeDelta: -8e18});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.WouldWorsenMarginState.selector, uint8(0), uint8(1)));
        _exec(_signAs(TRADER_PK, abusive), _bundle({mark: MARK, exec: 1650e18}), 8e18);
    }

    function test_executeTradeIntent_whenEqualReverse_shouldCountAsRiskAdd() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: 1850e18, exec: 0}))), uint8(MarginState.RESTRICTED));

        TradeIntent memory rev = _intent({sizeDelta: -20e18});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(_signAs(TRADER_PK, rev), _bundle({mark: 1850e18, exec: 1850e18}), 20e18);

        // the same reversal from HEALTHY lands HEALTHY and flows
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: -20e18})), _bundle({mark: MARK, exec: MARK}), 20e18);
        assertEq(_positionSize(), -10e18);
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));
    }

    function _healthyBattery(bool isLong) internal {
        int256 side = isLong ? int256(1) : int256(-1);

        // plain deposit passes
        bytes32 account = _freshBook(side * 10e18);
        _fundAt(account, 500e6, MARK);
        assertEq(am.balanceOf(account), 3500e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // withdraw => riskAdd: -1,001 breaks (eq 1,999 < imr 2,000), -1,000 lands exactly
        // on the line (eq 2,000 == imr 2,000) and arrives on the main account
        account = _freshBook(side * 10e18);
        FundingIntent memory f = _fundingIntentAs(account, -1001e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execFunding(_signFundingAs(TRADER_PK, f), _bundle({mark: MARK, exec: 0}));
        int256 mainBefore = am.balanceOf(MAIN);
        _fundAt(account, -1000e6, MARK);
        assertEq(am.balanceOf(account), 2000e6);
        assertEq(am.balanceOf(MAIN), mainBefore + 1000e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // position size increase => riskAdd: +6 needs imr 3,200 > eq 3,000, +1 fits (imr 2,200)
        account = _freshBook(side * 10e18);
        TradeIntent memory o = _intentAs({account: account, sizeDelta: side * 6e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, MARK, 6e18);
        _execAt(_intentAs({account: account, sizeDelta: side * 1e18, collateral: 0}), MARK, 1e18);
        assertEq(_positionSizeOf(account), side * 11e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // deposit then increase => riskAdd: +500 then +10 stays short (imr 4,000 > eq 3,500),
        // +200 more then +1 stays HEALTHY (imr 2,200 <= eq 3,700)
        account = _freshBook(side * 10e18);
        o = _intentAs({account: account, sizeDelta: side * 10e18, collateral: 500e6});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, MARK, 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * 1e18, collateral: 200e6}), MARK, 1e18);
        assertEq(_positionSizeOf(account), side * 11e18);
        assertEq(am.balanceOf(account), 3700e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // reduce => risk-down, stays HEALTHY
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -2e18, collateral: 0}), MARK, 2e18);
        assertEq(_positionSizeOf(account), side * 8e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // deposit then reduce => risk-down
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -2e18, collateral: 200e6}), MARK, 2e18);
        assertEq(_positionSizeOf(account), side * 8e18);
        assertEq(am.balanceOf(account), 3200e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // reduce then withdraw => the withdrawal is riskAdd against the smaller book:
        // -1,500 breaks (eq 1,500 < imr 1,600), -100 holds (eq 2,900 >= imr 1,600)
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -2e18, collateral: 0}), MARK, 2e18);
        FundingIntent memory out = _fundingIntentAs(account, -1500e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execFunding(_signFundingAs(TRADER_PK, out), _bundle({mark: MARK, exec: 0}));
        _fundAt(account, -100e6, MARK);
        assertEq(_positionSizeOf(account), side * 8e18);
        assertEq(am.balanceOf(account), 2900e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // smaller reverse => the flip makes it riskAdd: imr 600 <= eq 3,000
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -13e18, collateral: 0}), MARK, 13e18);
        assertEq(_positionSizeOf(account), side * -3e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));

        // larger reverse => riskAdd: -26 needs imr 3,200 > eq 3,000,
        // -25 stays HEALTHY (imr 3,000 == eq 3,000)
        account = _freshBook(side * 10e18);
        o = _intentAs({account: account, sizeDelta: side * -26e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, MARK, 26e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -25e18, collateral: 0}), MARK, 25e18);
        assertEq(_positionSizeOf(account), side * -15e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: MARK, exec: 0}))), uint8(MarginState.HEALTHY));
    }

    function _restrictedBattery(bool isLong, uint192 px) internal {
        int256 side = isLong ? int256(1) : int256(-1);

        // REVERTS:
        bytes32 account = _freshBook(side * 10e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));

        // withdraw => riskAdd: eq 1,000 can never reach imr
        FundingIntent memory f = _fundingIntentAs(account, -500e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execFunding(_signFundingAs(TRADER_PK, f), _bundle({mark: px, exec: 0}));

        // position size increase => riskAdd: post imr grows past eq 1,500
        TradeIntent memory o = _intentAs({account: account, sizeDelta: side * 1e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, px, 1e18);

        // larger reverse => riskAdd: post imr far above eq 1,500
        o = _intentAs({account: account, sizeDelta: side * -25e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, px, 25e18);

        // HAPPY PATHS:
        // deposit => funding passes: +200 leaves eq 1,700 below imr -> stays RESTRICTED;
        // +500 more lifts eq to 2,200 >= imr -> HEALTHY
        _fundAt(account, 200e6, px);
        assertEq(am.balanceOf(account), 3200e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));

        _fundAt(account, 500e6, px);
        assertEq(am.balanceOf(account), 3700e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));

        // deposit then increase => riskAdd may never land RESTRICTED: +400 leaves eq 1,900
        // below post imr -> reverts; +500 more lifts eq to 2,400 >= post imr -> HEALTHY
        account = _freshBook(side * 10e18);
        o = _intentAs({account: account, sizeDelta: side * 1e18, collateral: 400e6});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, px, 1e18);

        _execAt(_intentAs({account: account, sizeDelta: side * 1e18, collateral: 500e6}), px, 1e18);
        assertEq(_positionSizeOf(account), side * 11e18);
        assertEq(am.balanceOf(account), 3900e6);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));

        // reduce => risk-down: eq stays 1,500 at an at-mark fill
        // the landing state is decided by how much imr is reduced:
        // -1 keeps it above eq on both sides -> RESTRICTED
        // -3 more drops it below -> HEALTHY
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -1e18, collateral: 0}), px, 1e18);
        assertEq(_positionSizeOf(account), side * 9e18);
        assertEq(am.balanceOf(account), 2850e6); // 3,000 - realized 1 × 150
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));

        _execAt(_intentAs({account: account, sizeDelta: side * -3e18, collateral: 0}), px, 3e18);
        assertEq(_positionSizeOf(account), side * 6e18);
        assertEq(am.balanceOf(account), 2400e6); // - realized 3 × 150
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));

        // reduce at a degrading fill when free/MMR is worsened => reverts
        account = _freshBook(side * 10e18);
        uint192 execBoundary = isLong ? 1700e18 : 2300e18;
        o = _intentAs({account: account, sizeDelta: side * -2e18, collateral: 0});
        vm.expectRevert(
            abi.encodeWithSelector(
                // the 2-wei loss ceils to one whole token unit on the ledger
                ITradeExecutor.HealthWorsened.selector,
                int256(1200e18) - int256(ScaleLib.SCALE),
                uint256(isLong ? 296e18 : 344e18)
            )
        );
        _exec(_signAs(TRADER_PK, o), _bundle({mark: px, exec: isLong ? execBoundary - 1 : execBoundary + 1}), 2e18);

        o = _intentAs({account: account, sizeDelta: side * -2e18, collateral: 0});
        _exec(_signAs(TRADER_PK, o), _bundle({mark: px, exec: execBoundary}), 2e18);
        assertEq(_positionSizeOf(account), side * 8e18);
        assertEq(am.balanceOf(account), 2400e6); // 3,000 - realized 2 × 300
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));

        // reduce + deposit => risk-down: -1 & +100 leaves eq 1,600 below imr -> stays RESTRICTED;
        // -3 & +200 more drops it below eq 1,800 -> HEALTHY
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -1e18, collateral: 100e6}), px, 1e18);
        assertEq(_positionSizeOf(account), side * 9e18);
        assertEq(am.balanceOf(account), 2950e6); // 3,000 + 100 - realized 1 × 150
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));

        _execAt(_intentAs({account: account, sizeDelta: side * -3e18, collateral: 200e6}), px, 3e18);
        assertEq(_positionSizeOf(account), side * 6e18);
        assertEq(am.balanceOf(account), 2700e6); // + 200 - realized 3 × 150
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));

        // reduce then withdraw => the withdrawal is riskAdd, so a RESTRICTED landing reverts:
        // after -2, -100 leaves eq 1,400 below imr; after -9 it sheds enough -> HEALTHY
        account = _freshBook(side * 10e18);
        _execAt(_intentAs({account: account, sizeDelta: side * -2e18, collateral: 0}), px, 2e18);
        FundingIntent memory out = _fundingIntentAs(account, -100e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execFunding(_signFundingAs(TRADER_PK, out), _bundle({mark: px, exec: 0}));

        _execAt(_intentAs({account: account, sizeDelta: side * -7e18, collateral: 0}), px, 7e18);
        _fundAt(account, -100e6, px);
        assertEq(_positionSizeOf(account), side * 1e18);
        assertEq(am.balanceOf(account), 1550e6); // 3,000 - realized 9 × 150 - 100
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));

        // smaller reverse => the flip makes it riskAdd, so RESTRICTED landings revert even
        // when |size| shrinks
        // 9 opposite units need imr above eq 1,500 -> reverts
        // 3 land HEALTHY -> HEALTHY
        account = _freshBook(side * 10e18);
        o = _intentAs({account: account, sizeDelta: side * -19e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, account));
        _execAt(o, px, 19e18);

        _execAt(_intentAs({account: account, sizeDelta: side * -13e18, collateral: 0}), px, 13e18);
        assertEq(_positionSizeOf(account), side * -3e18);
        assertEq(am.balanceOf(account), 1500e6); // 3,000 - realized 10 × 150
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.HEALTHY));
    }

    function _belowMmrBattery(bool isLong, uint192 px, MarginState pre) internal {
        int256 side = isLong ? int256(1) : int256(-1);

        bytes32 account = _freshBook(side * 10e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(pre));
        bytes memory blocked = abi.encodeWithSelector(ITradeExecutor.OpNotAllowedInState.selector, uint8(pre));

        FundingIntent memory f = _fundingIntentAs(account, -500e6); // withdraw
        vm.expectRevert(blocked);
        _execFunding(_signFundingAs(TRADER_PK, f), _bundle({mark: px, exec: 0}));

        TradeIntent memory o = _intentAs({account: account, sizeDelta: side * 1e18, collateral: 0}); // increase
        vm.expectRevert(blocked);
        _execAt(o, px, 1e18);

        o = _intentAs({account: account, sizeDelta: side * -2e18, collateral: 0}); // reduce
        vm.expectRevert(blocked);
        _execAt(o, px, 2e18);

        o = _intentAs({account: account, sizeDelta: side * -13e18, collateral: 0}); // reverse
        vm.expectRevert(blocked);
        _execAt(o, px, 13e18);
    }

    function _mmrBorder(bool isLong, uint192 px, int256 collateral) internal {
        int256 side = isLong ? int256(1) : int256(-1);

        // exactly ON the line -> RESTRICTED, a reduce flows
        bytes32 onLine = _openSub(alice);
        _openFundedAs({account: onLine, size: side * 10e18, collateral: collateral});
        assertEq(uint8(margin.classify(onLine, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.RESTRICTED));
        _execAt(_intentAs({account: onLine, sizeDelta: side * -1e18, collateral: 0}), px, 1e18);
        assertEq(_positionSizeOf(onLine), side * 9e18);

        // one wei under -> LIQUIDATABLE, the same reduce is gated
        bytes32 under = _openSub(alice);
        _openFundedAs({account: under, size: side * 10e18, collateral: collateral - 1});
        assertEq(uint8(margin.classify(under, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.LIQUIDATABLE));
        TradeIntent memory o = _intentAs({account: under, sizeDelta: side * -1e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.OpNotAllowedInState.selector, uint8(2)));
        _execAt(o, px, 1e18);
    }
}
