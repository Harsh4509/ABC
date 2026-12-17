// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginState, MarketQuote} from "src/interfaces/IMargin.sol";
import {ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice Trade door edges the main suites leave open, each on the short side or at an exact
///         boundary: an off-step short is refused, a reduce-only sell on a short is refused, a
///         GTC remainder of exactly one step stays open, and a rescue may land HEALTHY.
contract TradeExecutorEdgesTest is TradeExecutorTestBase {
    uint96 internal constant STEP = 1e18;

    function test_executeTradeIntent_whenShortSignedSizeOffStep_shouldRevert() public {
        marketRegistry.setSizeRules(MKT, STEP, 0);
        _fundSub(3000e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SignedSizeOffStep.selector, 7.5e18, STEP));
        _execAt(_marketIntent({sizeDelta: -7.5e18}), MARK, 7e18);
    }

    function test_executeTradeIntent_whenReduceOnlySellOnAShort_shouldRevert() public {
        _openFundedAs({account: SUB, size: -10e18, collateral: 3000e6});
        TradeIntent memory o = _marketIntent({sizeDelta: -2e18});
        o.reduceOnly = true;
        vm.expectRevert(ITradeExecutor.ReduceOnlyViolation.selector);
        _execAt(o, MARK, 2e18);
    }

    /// @dev A GTC limit of 3 steps filled by 2 leaves exactly one step: not dust, so the intent
    ///      keeps its progress and holds the lane.
    function test_executeTradeIntent_whenGtcRemainderIsExactlyOneStep_shouldStayInProgress() public {
        marketRegistry.setSizeRules(MKT, STEP, 0);
        _fundSub(3000e6);
        TradeIntent memory o = _limitIntent({sizeDelta: 3e18, limit: MARK});
        o.allowPartial = true;
        _execAt(o, MARK, 2e18);

        uint192 lane = NonceLib.getLane(o.nonce);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 2e18, "a one-step remainder was treated as dust");
        assertEq(tradeExecutor.inProgress(alice, lane), _digestOf(o));

        _execAt(o, MARK, 1e18);
        assertEq(_positionSize(), 3e18);
        assertEq(tradeExecutor.laneOf(alice, lane).filled, 0);
    }

    /// @dev A margin-in from LIQUIDATABLE that clears IMR lands HEALTHY, which is a rescue too.
    function test_executeFundingIntent_whenRescueLandsHealthy_shouldSucceed() public {
        bytes32 account = _freshBook(10e18);
        uint192 px = 1720e18; // equity 200 < MMR 344
        MarketQuote[] memory p = _mktQuotes({mark: px, exec: 0});
        assertEq(uint8(margin.classify(account, p)), uint8(MarginState.LIQUIDATABLE));

        _fundAt(account, 5000e6, px); // equity 5,200 ≥ IMR 1,720
        assertEq(uint8(margin.classify(account, p)), uint8(MarginState.HEALTHY));
    }
}
