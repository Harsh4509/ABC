// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {MarginMode} from "src/interfaces/IAccountManager.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {CLOSE_ALL, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice TradeExecutor market guards: market status, OI caps and isolated subaccounts.
contract TradeExecutorMarketGuardsTest is TradeExecutorTestBase {
    // ── market guards: PM status + OI caps through the pipeline ──

    function test_executeTradeIntent_whenMarketReduceOnly_shouldBlockNewRisk() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        TradeIntent memory increase = _intent({sizeDelta: 1e18});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _exec(_signAs(TRADER_PK, increase), _bundle({mark: MARK, exec: MARK}), 1e18);

        TradeIntent memory openFresh = _intentAs({account: SUB2, sizeDelta: 1e18, collateral: 500e6});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _exec(_signAs(TRADER_PK, openFresh), _bundle({mark: MARK, exec: MARK}), 1e18);

        TradeIntent memory rev = _intent({sizeDelta: -18e18});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _exec(_signAs(TRADER_PK, rev), _bundle({mark: MARK, exec: MARK}), 18e18);

        _exec(_signAs(TRADER_PK, _intent({sizeDelta: -2e18})), _bundle({mark: MARK, exec: MARK}), 2e18);
        assertEq(_positionSize(), 8e18);
    }

    function test_forceClose_whenMarketReduceOnly_shouldCloseAtMarkAndSettleAccruals() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        // funding charges the long 0.0001 × 2,000 × 10 units = 2
        _pushFunding(MKT, -0.0001e18, MARK);
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        // closed at mark 2,100: realized 10 × 100 = 1,000, net of the 2 funding = 998
        vm.expectEmit(address(positionManager));
        emit IPositionManager.PositionUpdated(
            SUB, MKT, positionManager.positionIdOf(SUB, MKT, 1), -10e18, 0, 2100e18, 1e18, 1000e18, -2e18
        );
        vm.expectEmit(true, true, true, true);
        emit ILiquidationExecutor.ForceClosed(_nextLiqSeq(), SUB, MKT);
        vm.prank(keeper);
        liquidationExecutor.forceClose(SUB, MKT, _bundle({mark: 2100e18, exec: 0}), 0);

        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), 3998e6);
        assertEq(marketRegistry.livePositionsOf(MKT), 0);
    }

    function test_executeTradeIntent_whenMarketPaused_shouldBlockTradesNotFunding() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        marketRegistry.pauseMarkets(marketIds(MKT));

        TradeIntent memory increase = _intent({sizeDelta: 1e18});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _exec(_signAs(TRADER_PK, increase), _bundle({mark: MARK, exec: MARK}), 1e18);

        TradeIntent memory openFresh = _intentAs({account: SUB2, sizeDelta: 1e18, collateral: 500e6});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _exec(_signAs(TRADER_PK, openFresh), _bundle({mark: MARK, exec: MARK}), 1e18);

        TradeIntent memory reduce = _intent({sizeDelta: -2e18});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _exec(_signAs(TRADER_PK, reduce), _bundle({mark: MARK, exec: MARK}), 2e18);

        TradeIntent memory rev = _intent({sizeDelta: -18e18});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _exec(_signAs(TRADER_PK, rev), _bundle({mark: MARK, exec: MARK}), 18e18);

        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), _bundle({mark: MARK, exec: 0}));
        assertEq(am.balanceOf(SUB), 3500e6);
    }

    function test_executeTradeIntent_whenOiCapWouldBeExceeded_shouldRevert() public {
        marketRegistry.setOiCaps(MKT, 25_000e18, 25_000e18);
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6}); // 10 units @ 2,000 => 20,000 OI

        // 3 units @ 2,000 => +6,000 OI => 26,000 OI
        TradeIntent memory tooBig = _intent({sizeDelta: 3e18});
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _exec(_signAs(TRADER_PK, tooBig), _bundle({mark: MARK, exec: MARK}), 3e18);
        // 2.5 units @ 2,000 => +5,000 OI => 25,000 OI => still within cap
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: 2.5e18})), _bundle({mark: MARK, exec: MARK}), 2.5e18);
        assertEq(_positionSize(), 12.5e18);
    }

    function test_executeTradeIntent_whenRallyPushesOverCap_shouldStillAllowReduce() public {
        marketRegistry.setOiCaps(MKT, 25_000e18, 25_000e18);
        _openFundedAs({account: SUB, size: 12e18, collateral: 3000e6}); // 12 units @ 2,000 => 24,000 OI

        // +0.5 units @ 2,200 => +1,100 OI => 25,100 OI
        TradeIntent memory increase = _intent({sizeDelta: 0.5e18});
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _exec(_signAs(TRADER_PK, increase), _bundle({mark: 2200e18, exec: 2200e18}), 0.5e18);

        // @2,200 12 units cap is exceeded reduce still allowed
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: -2e18})), _bundle({mark: 2200e18, exec: 2200e18}), 2e18);
        assertEq(_positionSize(), 10e18);
    }

    function test_executeTradeIntent_whenReverseLacksOppositeCapRoom_shouldRevert() public {
        marketRegistry.setOiCaps(MKT, 1_000_000e18, 1000e18);
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6}); // 10 units @ 2,000 => 20,000 OI

        // -11 units @ 2,000 => -2,000 OI exceeds short cap
        TradeIntent memory rev = _intent({sizeDelta: -11e18});
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.OpenInterestCapExceeded.selector, MKT));
        _exec(_signAs(TRADER_PK, rev), _bundle({mark: MARK, exec: MARK}), 11e18);
    }

    // ── isolated subaccounts: _requireSingleMarketIfIsolated ──

    function test_executeTradeIntent_whenIsolatedSubOpensSecondMarket_shouldRevert() public {
        bytes32 iso = _openSub(alice, MarginMode.ISOLATED);
        _openFundedAs({account: iso, size: 10e18, collateral: 3000e6});

        TradeIntent memory second = _intentAs({account: iso, sizeDelta: 1e18, collateral: 0});
        second.marketId = MKT2;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.IsolatedSubHasPosition.selector, iso));
        _exec(_signAs(TRADER_PK, second), _bundle2({markA: MARK, execA: 0, markB: 1000e18, execB: 1000e18}), 1e18);
    }

    function test_executeTradeIntent_whenIsolatedSubTradesItsOwnMarket_shouldExecute() public {
        bytes32 iso = _openSub(alice, MarginMode.ISOLATED);
        _openFundedAs({account: iso, size: 10e18, collateral: 3000e6});
        _execAt(_intentAs({account: iso, sizeDelta: 1e18, collateral: 0}), MARK, 1e18);
        assertEq(_positionSizeOn(iso, MKT), 11e18);
        _execAt(_intentAs({account: iso, sizeDelta: CLOSE_ALL, collateral: 0}), MARK, 11e18);
        assertEq(_positionSizeOn(iso, MKT), 0);

        // flat again: the sub may take a position in any single market
        TradeIntent memory reopen = _intentAs({account: iso, sizeDelta: 1e18, collateral: 0});
        reopen.marketId = MKT2;
        _exec(_signAs(TRADER_PK, reopen), _bundle2({markA: MARK, execA: 0, markB: 1000e18, execB: 1000e18}), 1e18);
        assertEq(_positionSizeOn(iso, MKT2), 1e18);
    }
}
