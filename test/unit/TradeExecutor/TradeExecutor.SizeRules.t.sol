// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";

using RegistryViews for MarketRegistry;

/// @notice A market's size rules on the full stack: the step size every signed size and every
///         fill is a multiple of, and the min size a trade may leave open. A fill that closes
///         the position is exempt from both, a liquidation's reductions are held to the same
///         rules, and the keeper may close a position smaller than the min at the mark.
contract TradeExecutorSizeRulesTest is TradeExecutorTestBase {
    using NonceLib for uint256;

    uint96 internal constant STEP = 1e18;
    uint96 internal constant MIN = 5e18;

    function setUp() public override {
        super.setUp();
        marketRegistry.setSizeRules(MKT, STEP, MIN);
    }

    /* ============================================================ */
    /* ======================== step size ========================= */
    /* ============================================================ */

    function test_executeTradeIntent_whenSignedSizeOffStep_shouldRevert() public {
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SignedSizeOffStep.selector, 7.5e18, STEP));
        _execAt(_intent({sizeDelta: 7.5e18}), MARK, 7.5e18);
    }

    function test_executeTradeIntent_whenSignedSizeOffStepAndFillOnStep_shouldRevert() public {
        // a fill on the step does not rescue a signed size off it
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SignedSizeOffStep.selector, 7.5e18, STEP));
        _execAt(_marketIntent({sizeDelta: 7.5e18}), MARK, 7e18);
    }

    function test_executeTradeIntent_whenFillOffStep_shouldRevert() public {
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, int256(6.5e18), STEP));
        _execAt(_marketIntent({sizeDelta: 8e18}), MARK, 6.5e18);
    }

    function test_executeTradeIntent_whenSignedSizeAndFillOnStep_shouldExecute() public {
        _fundSub(3000e6);
        _execAt(_marketIntent({sizeDelta: 8e18}), MARK, 6e18);
        assertEq(_positionSize(), 6e18);
    }

    /* ============================================================ */
    /* ========================= min size ========================= */
    /* ============================================================ */

    function test_executeTradeIntent_whenOpenBelowMinSize_shouldRevert() public {
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(4e18), MIN));
        _execAt(_intent({sizeDelta: 4e18}), MARK, 4e18);
    }

    function test_executeTradeIntent_whenFirstPartialFillBelowMinSize_shouldRevert() public {
        // the min is held on the position, so only the fill that opens it has to reach it
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(4e18), MIN));
        _execAt(limit, MARK, 4e18);

        _execAt(limit, MARK, 5e18);
        _execAt(limit, MARK, 1e18);
        assertEq(_positionSize(), 6e18);
    }

    function test_executeTradeIntent_whenPlainOrderLeavesBelowMinSize_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(3e18), MIN));
        _execAt(_intent({sizeDelta: -7e18}), MARK, 7e18);

        _execAt(_intent({sizeDelta: -5e18}), MARK, 5e18);
        assertEq(_positionSize(), 5e18);
    }

    function test_executeTradeIntent_whenReversalLandsBelowMinSize_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, -int256(3e18), MIN));
        _execAt(_intent({sizeDelta: -13e18}), MARK, 13e18);

        _execAt(_intent({sizeDelta: -15e18}), MARK, 15e18);
        assertEq(_positionSize(), -5e18);
    }

    /* ============================================================ */
    /* ================= reduceOnly below the min ================= */
    /* ============================================================ */

    function test_executeTradeIntent_whenReduceOnlyLeavesBelowMinSize_shouldRevert() public {
        // 10 long, a stop-loss for 7: the 3 left are below the min, and it may fill no more
        // than it signed
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory sl = _stopLossIntent({sizeDelta: -7e18, trigger: 1900e18});

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(3e18), MIN));
        _execAt(sl, 1900e18, 7e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 10e18, 7e18));
        _execAt(sl, 1900e18, 10e18);
        assertEq(_positionSize(), 10e18);
    }

    function test_executeTradeIntent_whenReduceOnlySignedSizeExceedsPosition_shouldCloseWholePosition() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory sl = _stopLossIntent({sizeDelta: -12e18, trigger: 1900e18});

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, sl.nonce, true, 10e18);
        _execAt(sl, 1900e18, 10e18);
        assertEq(_positionSize(), 0);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
    }

    function test_executeTradeIntent_whenReduceOnlyLeavesAtLeastMinSize_shouldReduceBySignedSize() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory exit = _intent({sizeDelta: -5e18});
        exit.reduceOnly = true;

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 10e18, 5e18));
        _execAt(exit, MARK, 10e18);

        _execAt(exit, MARK, 5e18);
        assertEq(_positionSize(), 5e18);
    }

    function test_executeTradeIntent_whenPositionShrankUnderStopLoss_shouldRevertUntilItLeavesMinSize() public {
        // the stop-loss leaves 6 of 12 when it is signed; the trader then reduces to 8, and
        // the 2 it would now leave are below the min
        _openFundedAs({account: SUB, size: 12e18, collateral: 3000e6});
        SignedTradeIntent memory sl = _signAs(TRADER_PK, _stopLossIntent({sizeDelta: -6e18, trigger: 1900e18}));
        _execAt(_intent({sizeDelta: -4e18}), MARK, 4e18);
        PriceBundle memory b = _bundle({mark: 1900e18, exec: 1900e18});

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(2e18), MIN));
        _exec(sl, b, 6e18);

        // back at 11 it leaves exactly the min
        _execAt(_intent({sizeDelta: 3e18}), MARK, 3e18);
        _exec(sl, b, 6e18);
        assertEq(_positionSize(), 5e18);
    }

    function test_executeTradeIntent_whenReduceOnlyPartialFillLeavesBelowMinSize_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory tp = _takeProfitIntent({sizeDelta: -7e18, trigger: 2100e18, limit: 2100e18});
        uint192 lane = tp.nonce.getLane();

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(4e18), MIN));
        _execAt(tp, 2100e18, 6e18);

        // 5 of the 7 leave the min; the last 2 would leave 3, so the intent stays open
        _execAt(tp, 2100e18, 5e18);
        assertEq(_positionSize(), 5e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 5e18);

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(3e18), MIN));
        _execAt(tp, 2100e18, 2e18);
        assertEq(tradeExecutor.laneOf(alice, lane).next, 0);
    }

    /* ============================================================ */
    /* ==================== full-close exemption ================== */
    /* ============================================================ */

    function test_executeTradeIntent_whenPositionOffStep_shouldCloseWithExactSize() public {
        // the rules land under a live position that is off the step
        marketRegistry.setSizeRules(MKT, 0, 0);
        _openFundedAs({account: SUB, size: 7.3e18, collateral: 3000e6});
        marketRegistry.setSizeRules(MKT, STEP, MIN);

        // a partial reduce is held to the step and the min
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SignedSizeOffStep.selector, 2.3e18, STEP));
        _execAt(_intent({sizeDelta: -2.3e18}), MARK, 2.3e18);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(4.3e18), MIN));
        _execAt(_intent({sizeDelta: -3e18}), MARK, 3e18);

        // the fill that closes it is exempt, whatever the intent's flags
        _execAt(_intent({sizeDelta: -7.3e18}), MARK, 7.3e18);
        assertEq(_positionSize(), 0);
    }

    function test_executeTradeIntent_whenPositionOffStep_shouldCloseWithCloseAll() public {
        marketRegistry.setSizeRules(MKT, 0, 0);
        _openFundedAs({account: SUB, size: 7.3e18, collateral: 3000e6});
        marketRegistry.setSizeRules(MKT, STEP, MIN);

        _execAt(_intent({sizeDelta: CLOSE_ALL}), MARK, 7.3e18);
        assertEq(_positionSize(), 0);
    }

    function test_executeTradeIntent_whenPositionOffStep_shouldCloseWithOversizedReduceOnly() public {
        marketRegistry.setSizeRules(MKT, 0, 0);
        _openFundedAs({account: SUB, size: 7.3e18, collateral: 3000e6});
        marketRegistry.setSizeRules(MKT, STEP, MIN);

        _execAt(_stopLossIntent({sizeDelta: -9.9e18, trigger: 1900e18}), 1900e18, 7.3e18);
        assertEq(_positionSize(), 0);
    }

    /* ============================================================ */
    /* ========================== splits ========================== */
    /* ============================================================ */

    function test_executeTradeIntent_whenSignedSizeSpansWholeForwardSplit_shouldStayOnStep() public {
        _fundSub(3000e6);
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: 5e18}));
        marketRegistry.pushSplit(MKT, 4e18); // 5 signed -> 20 current units, on the step

        _exec(si, _bundle({mark: 500e18, exec: 500e18}), 20e18);
        assertEq(_positionSize(), 20e18);
    }

    function test_executeTradeIntent_whenSignedSizeSpansUnevenSplit_shouldRevertUntilStepMoves() public {
        _fundSub(3000e6);
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: 5e18}));
        marketRegistry.pushSplit(MKT, 1.5e18); // 5 signed -> 7.5 current units, off the step
        PriceBundle memory b = _bundle({mark: 1300e18, exec: 1300e18});

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SignedSizeOffStep.selector, 7.5e18, STEP));
        _exec(si, b, 7.5e18);

        // a step that divides the old step times the ratio puts the intent back on it
        marketRegistry.setSizeRules(MKT, 0.5e18, 2.5e18);
        _exec(si, b, 7.5e18);
        assertEq(_positionSize(), 7.5e18);
    }

    function test_executeTradeIntent_whenFullCloseExitSpansUnevenSplit_shouldClose() public {
        // an exit for the whole position needs no step: it closes at any scale
        _openFundedAs({account: SUB, size: 5e18, collateral: 3000e6});
        SignedTradeIntent memory sl = _signAs(TRADER_PK, _stopLossIntent({sizeDelta: -5e18, trigger: 1900e18}));
        marketRegistry.pushSplit(MKT, 1.5e18); // 5 units -> 7.5 units

        _exec(sl, _bundle({mark: 1300e18, exec: 1300e18}), 7.5e18);
        assertEq(_positionSize(), 0);
    }

    function test_executeTradeIntent_whenMinSizeNotMovedAtReverseSplit_shouldRevertPartialExitUntilItMoves() public {
        // 24 long with a stop-loss for 16; after a 1:4 reverse split the position is 6, the
        // stop-loss 4, and the 2 it would leave are below the unchanged min
        _openFundedAs({account: SUB, size: 24e18, collateral: 8000e6});
        SignedTradeIntent memory sl = _signAs(TRADER_PK, _stopLossIntent({sizeDelta: -16e18, trigger: 1900e18}));
        marketRegistry.pushSplit(MKT, 0.25e18);
        PriceBundle memory b = _bundle({mark: 8000e18, exec: 8000e18});

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(2e18), MIN));
        _exec(sl, b, 4e18);

        marketRegistry.setSizeRules(MKT, 0.25e18, 1.25e18);
        _exec(sl, b, 4e18);
        assertEq(_positionSize(), 2e18);
    }

    function test_executeTradeIntent_whenGtcRemainderBelowStep_shouldComplete() public {
        // 10 signed are 3 current units after the split; filling 2 records ceil(2 / 0.3)
        // signed units, and what is left converts to one wei under a step: nothing on the
        // step could ever fill it, so the intent completes
        marketRegistry.setSizeRules(MKT, STEP, 0);
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        marketRegistry.pushSplit(MKT, 0.3e18);

        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, alice, limit.nonce, true, 6_666_666_666_666_666_667);
        _execAt(limit, 6000e18, 2e18);
        assertEq(_positionSize(), 2e18);
        LaneState memory l = tradeExecutor.laneOf(alice, lane);
        assertEq(l.next, 1);
        assertEq(l.filled, 0);
    }

    /* ============================================================ */
    /* ======================= liquidations ======================= */
    /* ============================================================ */

    function test_liquidate_whenReductionOffStepOrLeavesBelowMinSize_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        PriceBundle memory b = _bundle({mark: 1720e18, exec: 1720e18});

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.SizeOffStep.selector, MKT, -int256(5.37e18), STEP));
        _liquidateUnits(5.37e18, b);

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.BelowMinSize.selector, MKT, int256(4e18), MIN));
        _liquidateUnits(6e18, b);

        _liquidateUnits(5e18, b);
        assertEq(_positionSize(), 5e18);
    }

    function test_liquidate_whenWholePositionOffStep_shouldClose() public {
        // the step moves under a live position: 10 is no multiple of 3
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        marketRegistry.setSizeRules(MKT, 3e18, 6e18);

        _liquidateUnits(10e18, _bundle({mark: 1720e18, exec: 1720e18}));
        assertEq(_positionSize(), 0);
    }

    /* ============================================================ */
    /* ======================== dust closes ======================= */
    /* ============================================================ */

    function test_closeDust_whenReverseSplitLeavesPositionBelowMinSize_shouldCloseAtMark() public {
        // 16 long at 2,000 are 4 at 8,000 after a 1:4 reverse split, below the unchanged min
        _openFundedAs({account: SUB, size: 16e18, collateral: 6000e6});
        marketRegistry.pushSplit(MKT, 0.25e18);

        // closed at mark 8,400: realized 4 × 400 = 1,600
        vm.expectEmit(address(positionManager));
        emit IPositionManager.PositionUpdated(
            SUB, MKT, positionManager.positionIdOf(SUB, MKT, 1), -4e18, 0, 8400e18, 1e18, 1600e18, 0
        );
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.DustClosed(_nextLiqSeq(), SUB, MKT);
        vm.prank(keeper);
        liquidationExecutor.closeDust(SUB, MKT, _bundle({mark: 8400e18, exec: 0}), 0);

        assertEq(_positionSize(), 0);
        assertEq(am.balanceOf(SUB), 7600e6);
        assertEq(marketRegistry.livePositionsOf(MKT), 0);
    }

    function test_closeDust_whenPositionAtLeastMinSize_shouldRevertUntilMinSizeRises() public {
        _openFundedAs({account: SUB, size: 5e18, collateral: 3000e6});
        PriceBundle memory b = _bundle({mark: MARK, exec: 0});

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, MKT, 5e18, MIN));
        liquidationExecutor.closeDust(SUB, MKT, b, 0);

        marketRegistry.setSizeRules(MKT, STEP, 6e18);
        vm.prank(keeper);
        liquidationExecutor.closeDust(SUB, MKT, b, 0);
        assertEq(_positionSize(), 0);
    }

    function test_closeDust_whenMarketHasNoMinSize_shouldRevert() public {
        _openFundedAs({account: SUB, size: 5e18, collateral: 3000e6});
        marketRegistry.setSizeRules(MKT, STEP, 0);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, MKT, 5e18, uint96(0)));
        liquidationExecutor.closeDust(SUB, MKT, _bundle({mark: MARK, exec: 0}), 0);
    }

    /// @dev Liquidates `units` of the long on MKT, the fill signed into the bundle.
    function _liquidateUnits(uint256 units, PriceBundle memory b) internal {
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: MKT, fillDelta: -int256(units)});
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, _withPlan(b, plan), _noCommission());
    }
}
