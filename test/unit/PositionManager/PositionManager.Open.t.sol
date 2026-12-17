// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {PositionManagerTestBase} from "../../base/PositionManagerTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";

/// @notice PositionManager.applyDelta guards and opening a position, including the per-account
///         market cap.
contract PositionManagerOpenTest is PositionManagerTestBase {
    // applyDelta · guards

    function test_applyDelta_whenDeltaZero_shouldRevert() public {
        vm.expectRevert(IPositionManager.ZeroDelta.selector);
        _delta(ALICE_SUB_1, MKT, 0, MARK, MARK);
    }

    function test_applyDelta_whenMainAccount_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.InvalidAccount.selector, AccountLib.mainOf(alice)));
        _delta(AccountLib.mainOf(alice), MKT, 1e18, MARK, MARK);
    }

    function test_applyDelta_whenMarketUnknown_shouldRevert() public {
        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotListed.selector, uint16(99)));
        positionManager.applyDelta(ALICE_SUB_1, 99, 1e18, MARK, _mark(MARK));
    }

    function test_applyDelta_whenMarketReduceOnly_shouldBlockNewRiskAndAllowReduces() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        vm.prank(riskAdmin);
        marketRegistry.setStatus(MKT, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        // fresh open, increase and reverse are fresh risk → blocked
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _delta(ALICE_SUB_2, MKT, 1e18, MARK, MARK);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _delta(ALICE_SUB_1, MKT, 1e18, MARK, MARK);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotOpenForRisk.selector, MKT));
        _delta(ALICE_SUB_1, MKT, -16e18, MARK, MARK);

        // reduces and closes still flow
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT, -4e18, 2341e18, MARK);
        assertEq(r.sizeAfter, 6e18);
        r = _delta(ALICE_SUB_1, MKT, -6e18, 2341e18, MARK);
        assertEq(r.versionAfter, 2);
    }

    function test_applyDelta_whenMarketPaused_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        vm.prank(operator);
        marketRegistry.pauseMarkets(marketIds(MKT));

        // user operations through applyDelta are blocked
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _delta(ALICE_SUB_2, MKT, 1e18, MARK, MARK);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _delta(ALICE_SUB_1, MKT, -5e18, 2341e18, MARK);
    }

    function test_applyDelta_whenMarketDelisted_shouldRevert() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _forceDelist(MKT);

        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketNotListed.selector, MKT));
        positionManager.applyDelta(ALICE_SUB_1, MKT, -5e18, MARK, _mark(MARK));
    }

    function test_applyDelta_whenCallerNotExecutor_shouldRevert() public {
        vm.prank(rando);
        vm.expectRevert(IPositionManager.NotTradeExecutor.selector);
        positionManager.applyDelta(ALICE_SUB_1, MKT, 1e18, MARK, _mark(MARK));
    }

    // applyDelta · open

    function test_applyDelta_whenOpened_shouldEmitPositionUpdated() public {
        bytes32 id = positionManager.positionIdOf(ALICE_SUB_1, MKT, 1);
        vm.expectEmit(true, true, true, true);
        emit IPositionManager.PositionUpdated(ALICE_SUB_1, MKT, id, 10e18, 10e18, 2341e18, 1e18, 0, 0);
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
    }

    function test_applyDelta_whenOpened_shouldSeedPositionRecord() public {
        // a split, a roll, a funding entry and a borrow entry land before anyone opens
        vm.prank(operator);
        marketRegistry.pushSplit(MKT, 2e18);
        _pushRoll(MKT, 3e18); // $3 to longs, −$3 to shorts per current unit at S = 2
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay 0.0001 × $2,000 per current unit at S = 2
        _pushBorrow(MKT, -0.0002e18, MARK); // shorts pay 0.0002 × $2,000 per current unit at S = 2
        IMarketRegistry.MarketState memory state = marketRegistry.stateOf(MKT);
        assertEq(state.splitFactor, 2e18);
        assertEq(state.accLong, 5.6e18); // 6 − 0.4
        assertEq(state.accShort, -6.4e18); // −6 + 0.4 − 0.8
        assertEq(state.openInterestLong, 0);
        assertEq(state.openInterestShort, 0);

        // open a long position: a fresh open has nothing to settle
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        (IPositionManager.Position memory pos,) = positionManager.positionOf(ALICE_SUB_1, MKT);
        assertEq(pos.size, 10e18);
        assertEq(pos.entryPrice, 2341e18);
        assertEq(pos.accrualSnapshot, state.accLong);
        assertEq(pos.splitFactorSnapshot, state.splitFactor);
        uint16[] memory openMarkets = positionManager.openMarketsOf(ALICE_SUB_1);
        assertEq(openMarkets.length, 1);
        assertEq(openMarkets[0], MKT);

        // open a short position
        _open(ALICE_SUB_2, MKT, -4e18, 2341e18);
        (pos,) = positionManager.positionOf(ALICE_SUB_2, MKT);
        assertEq(pos.size, -4e18);
        assertEq(pos.entryPrice, 2341e18);
        assertEq(pos.accrualSnapshot, state.accShort);
        assertEq(pos.splitFactorSnapshot, state.splitFactor);
        openMarkets = positionManager.openMarketsOf(ALICE_SUB_2);
        assertEq(openMarkets.length, 1);
        assertEq(openMarkets[0], MKT);

        state = marketRegistry.stateOf(MKT);
        assertEq(state.openInterestLong, 5e18); // 10 current units at S = 2
        assertEq(state.openInterestShort, 2e18);

        // no pending cashflow at open
        assertEq(positionManager.pendingCashflow(ALICE_SUB_1, MKT), 0);
        assertEq(positionManager.pendingCashflow(ALICE_SUB_2, MKT), 0);
    }

    function test_applyDelta_whenMaxMarketsReached_shouldRevert() public {
        vm.prank(riskAdmin);
        positionManager.setMaxMarketsPerAccount(1);

        _open(ALICE_SUB_1, MKT, 1e18, MARK);
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.TooManyMarkets.selector, ALICE_SUB_1));
        _delta(ALICE_SUB_1, MKT2, 1e18, MARK, MARK);
    }

    function test_applyDelta_whenMaxMarketsLowered_shouldNotTrapPositions() public {
        _open(ALICE_SUB_1, MKT, 10e18, 2341e18);
        _open(ALICE_SUB_1, MKT2, -4e18, 361e18);

        // the cap drops below the two live markets
        vm.prank(riskAdmin);
        positionManager.setMaxMarketsPerAccount(1);

        // increases still allowed over the cap
        IPositionManager.DeltaResult memory r = _delta(ALICE_SUB_1, MKT2, -1e18, 361e18, MARK2);
        assertEq(r.sizeAfter, -5e18);

        // a reverse is fresh risk: while over the cap is blocked
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.TooManyMarkets.selector, ALICE_SUB_1));
        _delta(ALICE_SUB_1, MKT2, 10e18, 361e18, MARK2);

        // reduces and closes never touch the cap
        r = _delta(ALICE_SUB_1, MKT, -4e18, 2341e18, MARK);
        assertEq(r.sizeAfter, 6e18);
        r = _delta(ALICE_SUB_1, MKT, -6e18, 2341e18, MARK);
        assertEq(r.versionAfter, 2);
        assertEq(positionManager.countOf(ALICE_SUB_1), 1);
    }

    /// @dev Three live markets against a cap lowered to one: a fourth market is refused even
    ///      though the count is above the cap, not at it.
    function test_applyDelta_whenOpenCountAboveALoweredCap_shouldRefuseANewMarket() public {
        uint16 mkt3 = _list();
        uint16 mkt4 = _list();
        _open(ALICE_SUB_1, MKT, 1e18, MARK);
        _open(ALICE_SUB_1, MKT2, 1e18, MARK);
        _open(ALICE_SUB_1, mkt3, 1e18, MARK);
        vm.prank(riskAdmin);
        positionManager.setMaxMarketsPerAccount(1);

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.TooManyMarkets.selector, ALICE_SUB_1));
        _open(ALICE_SUB_1, mkt4, 1e18, MARK);
    }
}
