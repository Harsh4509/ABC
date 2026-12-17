// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginState} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice TradeExecutor cash and settlement: realized losses, debt, and accruals booked on fills.
contract TradeExecutorSettlementTest is TradeExecutorTestBase {
    // ── cash & settlement: _bookFill ──

    function test_executeTradeIntent_whenRealizedLossExceedsCash_shouldBookDebt() public {
        // a 2-long MKT2 winner opened with 1,000 cash
        TradeIntent memory openWinner = _intentAs({account: SUB, sizeDelta: 2e18, collateral: 1000e6});
        openWinner.marketId = MKT2;
        _exec(_signAs(TRADER_PK, openWinner), _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 2e18);
        // open the 10-long MKT backed by MKT2 profit
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: 10e18})),
            // MKT2 mark raises to 2000
            _bundle2({markA: MARK, execA: MARK, markB: 2000e18, execB: 0}),
            10e18
        );
        assertEq(am.balanceOf(SUB), 1000e6);
        int256 lpBefore = am.balanceOf(am.lpAccount());
        assertEq(
            uint8(margin.classify(SUB, _mktQuotes2({markA: MARK, execA: 0, markB: 2000e18, execB: 0}))),
            uint8(MarginState.HEALTHY)
        );

        // MKT drops to 1,850 resulting in a loss of (1850-2000)*10 = -1500
        // MKT2 mark remains at 2000, resulting in a profit of (2000-1000)*2 = 2000
        // Closing MKT realizes a loss that exceeds cash 1000: the full loss moves, leaving -500
        TradeIntent memory closeLoser = _intent({sizeDelta: CLOSE_ALL});
        _exec(
            _signAs(TRADER_PK, closeLoser), _bundle2({markA: 1850e18, execA: 1850e18, markB: 2000e18, execB: 0}), 10e18
        );
        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), -500e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore + 1500e6);
        // equity −500 + 2,000 = 1,500 ≥ IMR 400 on the surviving MKT2 leg
        assertEq(
            uint8(margin.classify(SUB, _mktQuotes2({markA: 1850e18, execA: 0, markB: 2000e18, execB: 0}))),
            uint8(MarginState.HEALTHY)
        );
    }

    function test_executeTradeIntent_whenLossFundedInSameIntent_shouldSettleInFull() public {
        // a 2-long MKT2 winner opened with 1,000 cash
        TradeIntent memory openWinner = _intentAs({account: SUB, sizeDelta: 2e18, collateral: 1000e6});
        openWinner.marketId = MKT2;
        _exec(_signAs(TRADER_PK, openWinner), _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 2e18);
        // open the 10-long MKT backed by MKT2 profit
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: 10e18})),
            // MKT2 mark raises to 2000
            _bundle2({markA: MARK, execA: MARK, markB: 2000e18, execB: 0}),
            10e18
        );
        assertEq(am.balanceOf(SUB), 1000e6);
        assertEq(
            uint8(margin.classify(SUB, _mktQuotes2({markA: MARK, execA: 0, markB: 2000e18, execB: 0}))),
            uint8(MarginState.HEALTHY)
        );

        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = am.balanceOf(am.lpAccount());

        // MKT drops to 1,850 resulting in a loss of (1850-2000)*10 = -1500
        // MKT2 mark remains at 2000, resulting in a profit of (2000-1000)*2 = 2000
        // funded with exactly the 500 gap first, the close passes
        _execFunding(
            _signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})),
            _bundle2({markA: 1850e18, execA: 0, markB: 2000e18, execB: 0})
        );
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})),
            _bundle2({markA: 1850e18, execA: 1850e18, markB: 2000e18, execB: 0}),
            10e18
        );
        assertEq(_positionSizeOn(SUB, MKT), 0);
        assertEq(_positionSizeOn(SUB, MKT2), 2e18);
        assertEq(am.balanceOf(SUB), 0); // 1,000 + 500 - 1,500
        assertEq(am.balanceOf(MAIN), mainBefore - 500e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore + 1500e6);
        assertEq(
            uint8(margin.classify(SUB, _mktQuotes2({markA: 1850e18, execA: 0, markB: 2000e18, execB: 0}))),
            uint8(MarginState.HEALTHY)
        );
    }

    function test_executeTradeIntent_whenProfitFundsSameIntentRelease_shouldExecute() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = am.balanceOf(am.lpAccount());

        // MKT mark raises to 2200 resulting in a profit of (2200-2000)*10 = 2000, which the
        // withdrawal that follows releases
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})), _bundle({mark: 2200e18, exec: 2200e18}), 10e18);
        _fundAt(SUB, -4000e6, 2200e18);
        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), 1000e6); // 3,000 + realized 2,000 - 4,000
        assertEq(am.balanceOf(MAIN), mainBefore + 4000e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore - 2000e6);
    }

    function test_executeTradeIntent_whenAccrualsPending_shouldSettleNetOnReduce() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _openFundedAs({account: SUB2, size: -10e18, collateral: 3000e6});
        vm.warp(vm.getBlockTimestamp() + 1000);
        _pushRoll(MKT, 3e18); // longs receive $3, shorts pay $3 per unit
        _pushBorrow(MKT, -0.0005e18, MARK); // shorts pay 0.0005 × 2,000 = $1 per unit
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay, shorts receive 0.0001 × 2,000 = $0.20 per unit
        int256 lpBefore = am.balanceOf(am.lpAccount());

        // long: roll = 10 × $3 = +30; funding = 10 × -$0.20 = -2
        // realized 2 × (1900-2000) = -200
        // net = -172
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: -2e18})), _bundle({mark: 1900e18, exec: 1900e18}), 2e18);
        assertEq(_positionSize(), 8e18);
        assertEq(am.balanceOf(SUB), 2828e6); // 3,000 - 200 + 30 - 2

        // short: roll = 10 × -$3 = -30; borrow = 10 × -$1 = -10; funding = 10 × $0.20 = +2
        // realized 2 × (2000-2100) = -200
        // net = -238
        TradeIntent memory o = _intentAs({account: SUB2, sizeDelta: 2e18, collateral: 0});
        _exec(_signAs(TRADER_PK, o), _bundle({mark: 2100e18, exec: 2100e18}), 2e18);
        assertEq(_positionSizeOf(SUB2), -8e18);
        assertEq(am.balanceOf(SUB2), 2762e6); // 3,000 - 200 - 30 - 10 + 2

        assertEq(am.balanceOf(am.lpAccount()), lpBefore + 172e6 + 238e6);
    }

    function test_executeTradeIntent_whenRollPushTipsMmrBorder_shouldGate() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3340e6});
        // at MKT price 1700, the account is at the MMR border (340 == 340)
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: 1700e18, exec: 0}))), uint8(MarginState.RESTRICTED));

        // a one-cent roll against the longs tips the account under the MMR
        // (-$0.01 × 10 units = -0.1)
        _pushRoll(MKT, -0.01e18);
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: 1700e18, exec: 0}))), uint8(MarginState.LIQUIDATABLE));
        assertEq(positionManager.pendingCashflow(SUB, MKT), -0.1e18);
    }

    function test_executeTradeIntent_whenFundingPushTipsMmrBorder_shouldGate() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3340e6});
        // at MKT price 1700, the account is at the MMR border (340 == 340)
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: 1700e18, exec: 0}))), uint8(MarginState.RESTRICTED));

        // the push lands without any trade and tips the account under the MMR
        // (-0.0001 × 1,700 × 10 units = -1.7)
        _pushFunding(MKT, -0.0001e18, 1700e18);
        assertEq(uint8(margin.classify(SUB, _mktQuotes({mark: 1700e18, exec: 0}))), uint8(MarginState.LIQUIDATABLE));
        assertEq(positionManager.pendingCashflow(SUB, MKT), -1.7e18);
    }

    // ── debt: a realized loss beyond the balance ──

    function test_executeTradeIntent_whenClosingWinnerInDebt_shouldRepayThenRelease() public {
        _hedgeInDebt();
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = am.balanceOf(am.lpAccount());

        // MKT2 realizes (2000-1000)*2 = +2,000 into -500: the balance lands at 1,500, which
        // the withdrawal that follows releases
        TradeIntent memory closeWinner = _intent({sizeDelta: CLOSE_ALL});
        closeWinner.marketId = MKT2;
        _exec(_signAs(TRADER_PK, closeWinner), _bundleFor({id: MKT2, mark: 2000e18, exec: 2000e18}), 2e18);
        _execFunding(
            _signFundingAs(TRADER_PK, _fundingIntent({amount: -1500e6})), _bundleFor({id: MKT2, mark: 2000e18, exec: 0})
        );

        assertEq(_positionSizeOn(SUB, MKT2), 0);
        assertEq(am.balanceOf(SUB), 0);
        assertEq(am.balanceOf(MAIN), mainBefore + 1500e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore - 2000e6);
    }

    function test_executeTradeIntent_whenRiskAddInDebtStaysHealthy_shouldExecute() public {
        _hedgeInDebt();
        // equity -500 + 2,000 = 1,500 ≥ IMR 200 + 400
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: 1e18})),
            _bundle2({markA: MARK, execA: MARK, markB: 2000e18, execB: 0}),
            1e18
        );
        assertEq(_positionSize(), 1e18);
        assertEq(am.balanceOf(SUB), -500e6);
    }

    function test_executeTradeIntent_whenRiskAddInDebtLeavesUnhealthy_shouldRevert() public {
        _hedgeInDebt();
        // equity 1,500 < IMR 3,000 + 400
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InsufficientMargin.selector, SUB));
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: 15e18})),
            _bundle2({markA: MARK, execA: MARK, markB: 2000e18, execB: 0}),
            15e18
        );
    }

    function test_executeTradeIntent_whenLastLegClosesInDebt_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        // a fill at 1,650 realizes (1650-2000)*10 = -3,500 vs 3,000: an empty book owing 500
        TradeIntent memory closeAll = _intent({sizeDelta: CLOSE_ALL});
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: 1650e18}), closeAll, 10e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITradeExecutor.WouldWorsenMarginState.selector, uint8(MarginState.HEALTHY), uint8(MarginState.BACKSTOP)
            )
        );
        _execSigned(_signAs(TRADER_PK, closeAll), b);
    }

    function test_executeTradeIntent_whenLastLegProfitShortOfDebt_shouldRevert() public {
        _hedgeInDebt();
        // a fill at 1,200 realizes (1200-1000)*2 = +400 vs debt 500: an empty book owing 100
        TradeIntent memory closeWinner = _intent({sizeDelta: CLOSE_ALL});
        closeWinner.marketId = MKT2;
        PriceBundle memory b = _withFill(_bundleFor({id: MKT2, mark: 2000e18, exec: 1200e18}), closeWinner, 2e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITradeExecutor.WouldWorsenMarginState.selector, uint8(MarginState.HEALTHY), uint8(MarginState.BACKSTOP)
            )
        );
        _execSigned(_signAs(TRADER_PK, closeWinner), b);
    }
}
