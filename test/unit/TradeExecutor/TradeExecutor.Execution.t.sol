// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketRegistry} from "src/MarketRegistry.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    FundingIntent,
    ITradeExecutor,
    SignedTradeIntent,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice TradeExecutor end to end: the full pipeline books the fill, emits IntentExecuted and
///         sequences operations.
contract TradeExecutorExecutionTest is TradeExecutorTestBase {
    // ── end-to-end: full pipeline + IntentExecuted ──

    function test_executeTradeIntent_whenMarketOpens_shouldRecordBookAndEmit() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 10e18, collateral: 3000e6});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, o.nonce, true, 10e18);
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 10e18);

        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.size, 10e18);
        assertEq(pos.entryPrice, 2000e18);
        assertEq(am.balanceOf(SUB), 3000e6);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 10e18);
        assertEq(shortOi, 0);

        // short mirror on SUB2
        TradeIntent memory s = _intentAs({account: SUB2, sizeDelta: -10e18, collateral: 3000e6});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB2, MKT, alice, s.nonce, true, 10e18);
        _exec(_signAs(TRADER_PK, s), _bundle({mark: MARK, exec: MARK}), 10e18);
        assertEq(_positionSizeOf(SUB2), -10e18);
        (longOi, shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 10e18);
        assertEq(shortOi, 10e18);
    }

    function test_executeTradeIntent_whenIncreased_shouldReaverageEntry() public {
        // limit buy +3 filling at 2,091: entry (10 × 2,000 + 3 × 2,091) / 13 = 2,021
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory inc = _limitIntent({sizeDelta: 3e18, limit: 2100e18});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, inc.nonce, true, 3e18);
        _exec(_signAs(TRADER_PK, inc), _bundle({mark: 2091e18, exec: 2091e18}), 3e18);

        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.size, 13e18);
        assertEq(pos.entryPrice, 2021e18);

        // short mirror: limit sell -3 filling at 1,909: entry 25,727 / 13 = 1,979
        _openFundedAs({account: SUB2, size: -10e18, collateral: 3000e6});
        TradeIntent memory inc2 = _limitIntent({sizeDelta: -3e18, limit: 1900e18});
        inc2.account = SUB2;
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB2, MKT, alice, inc2.nonce, true, 3e18);
        _exec(_signAs(TRADER_PK, inc2), _bundle({mark: 1909e18, exec: 1909e18}), 3e18);

        (pos,) = positionManager.positionOf(SUB2, MKT);
        assertEq(pos.size, -13e18);
        assertEq(pos.entryPrice, 1979e18);

        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 13e18);
        assertEq(shortOi, 13e18);
    }

    function test_executeTradeIntent_whenReducedAtProfitThenLoss_shouldRealize() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        // TP -4 fills at 2,200: realized 4 × 200 = +800
        TradeIntent memory tp = _takeProfitIntent({sizeDelta: -4e18, trigger: 2150e18, limit: 2150e18});
        vm.expectEmit(true, true, true, true);
        // realized 4 × 200 = +800 — reported by the same-tx PositionUpdated event
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, tp.nonce, true, 4e18);
        _exec(_signAs(TRADER_PK, tp), _bundle({mark: 2200e18, exec: 2200e18}), 4e18);
        assertEq(am.balanceOf(SUB), 3800e6);

        // SL -4 fills at 1,900: realized 4 × -100 = -400
        TradeIntent memory sl = _stopLossIntent({sizeDelta: -4e18, trigger: 1950e18});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, sl.nonce, true, 4e18);
        _exec(_signAs(TRADER_PK, sl), _bundle({mark: 1900e18, exec: 1900e18}), 4e18);

        assertEq(am.balanceOf(SUB), 3400e6);
        assertEq(_positionSize(), 2e18);
        assertEq(positionManager.liveVersion(SUB, MKT), 1);
        (uint128 longOi,) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 2e18);
    }

    function test_executeTradeIntent_whenClosed_shouldBumpEpochAndFreeOi() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        TradeIntent memory close = _limitIntent({sizeDelta: CLOSE_ALL, limit: 2100e18});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, close.nonce, true, 10e18);
        _exec(_signAs(TRADER_PK, close), _bundle({mark: 2100e18, exec: 2100e18}), 10e18);

        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), 4000e6);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 0);
    }

    function test_executeTradeIntent_whenReversed_shouldRealizeOldSideAndOpenResidual() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        // -25 at 2,100: the old 10 realize +1,000, the residual -15 opens at 2,100
        TradeIntent memory rev = _intent({sizeDelta: -25e18});
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, rev.nonce, true, 25e18);
        _exec(_signAs(TRADER_PK, rev), _bundle({mark: 2100e18, exec: 2100e18}), 25e18);

        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.size, -15e18);
        assertEq(pos.entryPrice, 2100e18);
        assertEq(am.balanceOf(SUB), 4000e6);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
        (uint128 longOi, uint128 shortOi) = marketRegistry.openInterestOf(MKT);
        assertEq(longOi, 0);
        assertEq(shortOi, 15e18);
    }

    function test_opSeq_whenOperationKindsMix_shouldKeepPerDoorSequences() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6}); // two operations each
        _openFundedAs({account: SUB2, size: 10e18, collateral: 3000e6});
        assertEq(tradeExecutor.opSeq(), 4);
        assertEq(liquidationExecutor.opSeq(), 0);

        // a funding intent: the trade door's sequence
        FundingIntent memory topUp = _fundingIntentAs(SUB, 100e6);
        vm.expectEmit(true, true, true, true);
        emit ITradeExecutor.FundingExecuted(_nextSeq(), SUB, alice, topUp.nonce);
        _execFunding(_signFundingAs(TRADER_PK, topUp), _bundle({mark: MARK, exec: 0}));
        assertEq(tradeExecutor.opSeq(), 5);

        // a failed liquidation consumes no sequence number on the liquidation door
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: MKT, fillDelta: -5e18});
        PriceBundle memory healthy = _bundle({mark: MARK, exec: MARK});
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.NotLiquidatable.selector, int256(3100e18), uint256(400e18))
        );
        liquidationExecutor.liquidate(SUB, _withPlan(healthy, plan), _noCommission());
        assertEq(liquidationExecutor.opSeq(), 0);

        // a liquidation starts the liquidation door's own sequence
        PriceBundle memory liqB = _bundle({mark: 1720e18, exec: 1720e18});
        vm.expectEmit(true, true, false, false); // topics only: opSeq + account
        emit ILiquidationExecutor.Liquidated(_nextLiqSeq(), SUB, 0, 0, 0, 0, 0, 0, 0, false);
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, _withPlan(liqB, plan), _noCommission());
        assertEq(liquidationExecutor.opSeq(), 1);

        // a backstop continues it; the trade door is untouched
        PriceBundle memory bsB = _bundle({mark: 1705e18, exec: 0});
        vm.expectEmit(true, true, false, false);
        emit ILiquidationExecutor.BackstopLiquidated(_nextLiqSeq(), SUB2, 0);
        vm.prank(keeper);
        liquidationExecutor.backstopLiquidate(SUB2, bsB);
        assertEq(liquidationExecutor.opSeq(), 2);
        assertEq(tradeExecutor.opSeq(), 5);
    }

    function test_executeTradeIntent_whenOpsSucceed_shouldSequenceGapFree() public {
        assertEq(tradeExecutor.opSeq(), 0);
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6}); // a funding, then a trade
        assertEq(tradeExecutor.opSeq(), 2);

        // a reverted op consumes no sequence number
        TradeIntent memory bad = _intent({sizeDelta: 0});
        SignedTradeIntent memory si = _signAs(TRADER_PK, bad);
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 0, 0));
        tradeExecutor.executeTradeIntent(si, b, 0, _noCommission());
        assertEq(tradeExecutor.opSeq(), 2);

        _execAt(_intent({sizeDelta: -2e18}), MARK, 2e18);
        assertEq(tradeExecutor.opSeq(), 3);
    }
}
