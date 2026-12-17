// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {INonceLanes} from "src/interfaces/INonceLanes.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {
    CLOSE_ALL,
    ITradeExecutor,
    RealizeIntent,
    SignedRealizeIntent,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";

/// @notice The realize door: a signed, size-neutral settle of one position's pending cashflow
///         into the subaccount's balance. Who may sign it, how it sequences with trades, that it
///         needs no bundle and passes no margin gate, and that the ledger and the book stay in
///         step with the LP's equity to the unit.
contract TradeExecutorRealizeTest is TradeExecutorTestBase {
    using NonceLib for uint256;

    uint256 internal constant BOOK_SCALE = 1e36;

    // ── cash, book and events ──

    function test_executeRealizeIntent_whenReceivable_shouldCreditTheBalanceFromTheLPAndEmit() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18); // longs receive $3 per unit: 10 × $3 pending
        assertEq(positionManager.pendingCashflow(SUB, MKT), 30e18);
        assertEq(marketRegistry.bookValue(), -30e18 * int256(BOOK_SCALE)); // the LP already owes it
        int256 lpBefore = am.balanceOf(am.lpAccount());
        (, bytes32 positionId) = positionManager.positionOf(SUB, MKT);

        RealizeIntent memory o = _realizeIntent();
        vm.expectEmit(address(positionManager));
        emit IPositionManager.PositionUpdated(SUB, MKT, positionId, 0, 10e18, 0, 0, 0, 30e18);
        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.RealizeExecuted(_nextSeq(), SUB, MKT, alice, o.nonce);
        _execRealize(_signRealizeAs(TRADER_PK, o));

        assertEq(am.balanceOf(SUB), 3030e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore - 30e6);
        assertEq(positionManager.pendingCashflow(SUB, MKT), 0);
        assertEq(marketRegistry.bookValue(), 0); // paid out, no longer owed

        // size, entry and epoch untouched; the record is re-anchored at the live index
        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.size, 10e18);
        assertEq(pos.entryPrice, MARK);
        assertEq(pos.accrualSnapshot, 3e18);
        assertEq(positionManager.liveVersion(SUB, MKT), 1);
    }

    function test_executeRealizeIntent_whenPayable_shouldChargeTheBalanceToTheLP() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, -3e18); // longs pay $3 per unit
        int256 lpBefore = am.balanceOf(am.lpAccount());

        _realize();

        assertEq(am.balanceOf(SUB), 2970e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore + 30e6);
        assertEq(positionManager.pendingCashflow(SUB, MKT), 0);
        assertEq(marketRegistry.bookValue(), 0);
    }

    function test_executeRealizeIntent_whenNothingPending_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntent());
        vm.expectRevert(ITradeExecutor.NothingToApply.selector);
        _execRealize(si);
    }

    function test_executeRealizeIntent_shouldLeaveTheMarkAlone() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);
        uint64 markAt = marketRegistry.stateOf(MKT).markAt;
        vm.warp(vm.getBlockTimestamp() + 100);

        _realize();

        assertEq(marketRegistry.stateOf(MKT).markAt, markAt); // no bundle, no refresh
    }

    /// The trader is credited floored to a unit and charged ceiled to a unit; what the book
    /// owes is exact. The LP's equity, ledger plus book, never loses from a realize and gains
    /// at most one unit of rounding.
    function test_executeRealizeIntent_whenCashNotWhole_shouldRoundTheUnitTowardTheLP() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});

        _pushRoll(MKT, 0.15e12); // 10 × 0.15e12 = 1.5 units pending
        int256 lpEquityBefore = _lpEquity();
        _realize();
        assertEq(am.balanceOf(SUB), 3000e6 + 1); // floored to 1 unit
        int256 lpEquityAfter = _lpEquity();
        assertGe(lpEquityAfter, lpEquityBefore);
        assertLe(lpEquityAfter, lpEquityBefore + 1e12);

        _pushRoll(MKT, -0.15e12); // 1.5 units owed
        lpEquityBefore = _lpEquity();
        _realize();
        assertEq(am.balanceOf(SUB), 3000e6 + 1 - 2); // ceiled to 2 units
        lpEquityAfter = _lpEquity();
        assertGe(lpEquityAfter, lpEquityBefore);
        assertLe(lpEquityAfter, lpEquityBefore + 1e12);
    }

    function test_executeRealizeIntent_whenSplitPending_shouldCatchUpAndRealize() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18); // 30 pending at the old scale
        marketRegistry.pushSplit(MKT, 2e18);

        _realize();
        assertEq(am.balanceOf(SUB), 3030e6);
        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.size, 20e18);
        assertEq(pos.entryPrice, 1000e18);
        assertEq(pos.splitFactorSnapshot, 2e18);

        // the next entry is per current unit: $1 on each of the 20 current units
        _pushRoll(MKT, 1e18);
        assertEq(positionManager.pendingCashflow(SUB, MKT), 20e18);
        _realize();
        assertEq(am.balanceOf(SUB), 3050e6);
    }

    // ── no gates: equity-neutral in every session and every margin state ──

    function test_executeRealizeIntent_shouldLeaveEveryMarginNumberUnchanged() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);

        MarketQuote[] memory open = _mktQuotes({mark: 2100e18, exec: 0});
        MarketQuote[] memory closed = _mktQuotes({mark: 2100e18, exec: 0});
        closed[0].session = Session.CLOSED;
        MarginSnapshot memory openBefore = margin.state(SUB, open);
        MarginSnapshot memory closedBefore = margin.state(SUB, closed);
        assertEq(closedBefore.closedGains, 1000e18); // the price gain alone is frozen

        _realize();

        _assertSameReading(openBefore, margin.state(SUB, open));
        _assertSameReading(closedBefore, margin.state(SUB, closed));
    }

    function test_executeRealizeIntent_whenLiquidatable_shouldApply() public {
        bytes32 account = _freshBook(10e18);
        _pushRoll(MKT, 1e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: 1720e18, exec: 0}))), uint8(MarginState.LIQUIDATABLE));

        _execRealize(_signRealizeAs(TRADER_PK, _realizeIntentAs(account, MKT)));
        assertEq(am.balanceOf(account), 3010e6);
    }

    function test_executeRealizeIntent_whenInDebt_shouldRepayFromTheCredit() public {
        _hedgeInDebt(); // SUB owes 500 and still holds 2 long on MKT2
        _pushRoll(MKT2, 5e18); // 2 × $5
        int256 lpBefore = am.balanceOf(am.lpAccount());

        _execRealize(_signRealizeAs(TRADER_PK, _realizeIntentAs(SUB, MKT2)));
        assertEq(am.balanceOf(SUB), -490e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore - 10e6);
    }

    // ── market and position ──

    function test_executeRealizeIntent_whenMarketPaused_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntent());
        marketRegistry.pauseMarkets(marketIds(MKT));

        vm.expectRevert(abi.encodeWithSelector(IPositionManager.MarketPaused.selector, MKT));
        _execRealize(si);
    }

    function test_executeRealizeIntent_whenNoPosition_shouldRevert() public {
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntent());
        vm.expectRevert(abi.encodeWithSelector(IPositionManager.NoPosition.selector, SUB, MKT));
        _execRealize(si);
    }

    function test_executeRealizeIntent_whenVersionNotLive_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);

        // an epoch is never 0: an unpinned intent is always stale
        RealizeIntent memory unpinned = _realizeIntent();
        unpinned.version = 0;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.StaleVersion.selector, 0, 1));
        _execRealize(_signRealizeAs(TRADER_PK, unpinned));

        RealizeIntent memory ahead = _realizeIntent();
        ahead.version = 2;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.StaleVersion.selector, 2, 1));
        _execRealize(_signRealizeAs(TRADER_PK, ahead));
    }

    function test_executeRealizeIntent_whenPositionClosedAndReopened_shouldDieWithItsEpoch() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        RealizeIntent memory signedAtEpochOne = _realizeIntent();

        _exec(_signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})), _bundle({mark: MARK, exec: MARK}), 10e18);
        _openFundedAs({account: SUB, size: 10e18, collateral: 0});
        _pushRoll(MKT, 3e18);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.StaleVersion.selector, 1, 2));
        _execRealize(_signRealizeAs(TRADER_PK, signedAtEpochOne));
    }

    // ── signature, account and authority ──

    function test_executeRealizeIntent_whenSignatureNotSigners_shouldRevert() public {
        SignedRealizeIntent memory si = _signRealizeAs(OTHER_PK, _realizeIntent());
        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _execRealize(si);
    }

    function test_executeRealizeIntent_whenSignerHasNoAuthority_shouldRevert() public {
        RealizeIntent memory o = _realizeIntent();
        o.signer = vm.addr(OTHER_PK);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.Unauthorized.selector, o.signer, SUB));
        _execRealize(_signRealizeAs(OTHER_PK, o));
    }

    function test_executeRealizeIntent_whenAccountIsMain_shouldRevert() public {
        RealizeIntent memory o = _realizeIntent();
        o.account = MAIN;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, MAIN));
        _execRealize(_signRealizeAs(TRADER_PK, o));
    }

    function test_executeRealizeIntent_whenSubaccountUnknown_shouldRevert() public {
        RealizeIntent memory o = _realizeIntent();
        o.account = _acct(alice, 99);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, o.account));
        _execRealize(_signRealizeAs(TRADER_PK, o));
    }

    function test_executeRealizeIntent_whenDelegateSigns_shouldApplyForSubAndMainDelegates() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        address delegate = vm.addr(DELEGATE_PK);

        _pushRoll(MKT, 1e18);
        _grant(SUB, true);
        _execRealize(_signRealizeAs(DELEGATE_PK, _delegateRealize()));
        assertEq(am.balanceOf(SUB), 3010e6);

        _pushRoll(MKT, 1e18);
        _grant(SUB, false);
        SignedRealizeIntent memory si = _signRealizeAs(DELEGATE_PK, _delegateRealize());
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.Unauthorized.selector, delegate, SUB));
        _execRealize(si);

        _grant(MAIN, true); // a delegate of main holds authority over every subaccount
        _execRealize(si);
        assertEq(am.balanceOf(SUB), 3020e6);
    }

    // ── sequence ──

    function test_executeRealizeIntent_whenSharingALaneWithTrades_shouldSequenceWithThem() public {
        // seq 0 funds, seq 1 opens, seq 2 realizes: one lane, three intents
        TradeIntent memory open = _fundedIntent({sizeDelta: 10e18, collateral: 3000e6});
        uint192 lane = open.nonce.getLane();
        RealizeIntent memory realize = _realizeIntent();
        realize.nonce = NonceLib.pack(lane, 1);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, realize.nonce, 0));
        _execRealize(_signRealizeAs(TRADER_PK, realize));

        _execAt(open, MARK, 10e18);
        _pushRoll(MKT, 3e18);
        _execRealize(_signRealizeAs(TRADER_PK, realize));
        assertEq(tradeExecutor.nextSeq(alice, lane), 2);

        // a consumed seq is dead for a realize too
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, realize.nonce, 2));
        _execRealize(_signRealizeAs(TRADER_PK, realize));
    }

    function test_executeRealizeIntent_whenSeqHeldByPartialGtc_shouldRevert() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        _execAt(limit, MARK, 4e18);
        _pushRoll(MKT, 3e18);

        RealizeIntent memory o = _realizeIntent();
        o.nonce = NonceLib.pack(lane, 0);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SeqInProgress.selector, o.nonce));
        _execRealize(_signRealizeAs(TRADER_PK, o));
    }

    function test_executeRealizeIntent_whenCanceledLane_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);
        RealizeIntent memory o = _realizeIntent();
        uint192 lane = o.nonce.getLane();
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _execRealize(_signRealizeAs(TRADER_PK, o));
    }

    // ── keeper gate ──

    function test_executeRealizeIntent_whenCallerNotKeeper_shouldRevert() public {
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntent());
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        tradeExecutor.executeRealizeIntent(si);
    }

    function test_executeRealizeIntent_whenHalted_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18);
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntent());
        tradeExecutor.halt();

        vm.expectRevert(IKeeperBase.Halted.selector);
        _execRealize(si);
    }

    // ── helpers ──

    /// @dev The LP's equity as LPEquity reads it: ledger balance in wad plus the book value in cash.
    function _lpEquity() internal view returns (int256) {
        return am.balanceOf(am.lpAccount()) * 1e12 + marketRegistry.bookValue() / int256(BOOK_SCALE);
    }

    function _assertSameReading(MarginSnapshot memory a, MarginSnapshot memory b) internal pure {
        assertEq(a.equity, b.equity);
        assertEq(a.imr, b.imr);
        assertEq(a.mmrOpen, b.mmrOpen);
        assertEq(a.bmrOpen, b.bmrOpen);
        assertEq(a.reserve, b.reserve);
        assertEq(a.closedGains, b.closedGains);
        assertEq(a.freeEquity, b.freeEquity);
        assertEq(a.spendable, b.spendable);
        assertEq(uint8(a.state), uint8(b.state));
    }

    /// @dev A realize of SUB's MKT position signed by the delegate.
    function _delegateRealize() internal returns (RealizeIntent memory o) {
        o = _realizeIntent();
        o.signer = vm.addr(DELEGATE_PK);
    }
}
