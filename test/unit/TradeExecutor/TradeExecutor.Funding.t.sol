// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IMargin, MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {INonceLanes} from "src/interfaces/INonceLanes.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {FundingIntent, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice The funding door: signed collateral moves between main and a subaccount. Who may sign
///         them, how they sequence with trades, which bundles they need, and the margin states
///         that admit a deposit or a withdrawal.
contract TradeExecutorFundingTest is TradeExecutorTestBase {
    using NonceLib for uint256;

    // ── shape, signature, sequence ──

    function test_executeFundingIntent_whenAmountZero_shouldRevert() public {
        vm.expectRevert(ITradeExecutor.NothingToApply.selector);
        _fundSub(0);
    }

    function test_executeFundingIntent_whenBothWays_shouldMoveCollateralAndEmit() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        int256 mainBefore = am.balanceOf(MAIN);

        FundingIntent memory topUp = _fundingIntent({amount: 500e6});
        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.FundingExecuted(_nextSeq(), SUB, alice, topUp.nonce);
        _execFunding(_signFundingAs(TRADER_PK, topUp), _bundle({mark: MARK, exec: 0}));
        assertEq(am.balanceOf(SUB), 3500e6);
        assertEq(am.balanceOf(MAIN), mainBefore - 500e6);

        FundingIntent memory pull = _fundingIntent({amount: -500e6});
        vm.expectEmit(address(tradeExecutor));
        emit ITradeExecutor.FundingExecuted(_nextSeq(), SUB, alice, pull.nonce);
        _execFunding(_signFundingAs(TRADER_PK, pull), _bundle({mark: MARK, exec: 0}));
        assertEq(am.balanceOf(SUB), 3000e6);
        assertEq(am.balanceOf(MAIN), mainBefore);
    }

    function test_executeFundingIntent_whenOutsideWindow_shouldRevert() public {
        FundingIntent memory early = _fundingIntent({amount: 500e6});
        early.notBefore = uint64(vm.getBlockTimestamp()) + 1;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.NotYetValid.selector, early.notBefore));
        _execFunding(_signFundingAs(TRADER_PK, early), _bundle({mark: MARK, exec: 0}));

        FundingIntent memory late = _fundingIntent({amount: 500e6});
        late.validUntil = uint64(vm.getBlockTimestamp()) - 1;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.Expired.selector, late.validUntil));
        _execFunding(_signFundingAs(TRADER_PK, late), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenSignatureNotSigners_shouldRevert() public {
        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _execFunding(_signFundingAs(OTHER_PK, _fundingIntent({amount: 500e6})), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenSharingALaneWithTrades_shouldSequenceWithThem() public {
        // seq 0 funds, seq 1 opens, seq 2 returns collateral: one lane, three intents
        FundingIntent memory deposit = _fundingIntent({amount: 3000e6});
        uint192 lane = deposit.nonce.getLane();
        TradeIntent memory open = _inLane(_marketIntent({sizeDelta: 1e18}), lane, 1);
        FundingIntent memory withdraw = _fundingIntentAs(SUB, -1000e6);
        withdraw.nonce = NonceLib.pack(lane, 2);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, open.nonce, 0));
        _execAt(open, MARK, 1e18);

        _execFunding(_signFundingAs(TRADER_PK, deposit), _bundle({mark: MARK, exec: 0}));
        _execAt(open, MARK, 1e18);
        _execFunding(_signFundingAs(TRADER_PK, withdraw), _bundle({mark: MARK, exec: 0}));
        assertEq(tradeExecutor.nextSeq(alice, lane), 3);
        assertEq(am.balanceOf(SUB), 2000e6);

        // a consumed seq is dead for a funding too
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, deposit.nonce, 3));
        _execFunding(_signFundingAs(TRADER_PK, deposit), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenSeqHeldByPartialGtc_shouldRevert() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        uint192 lane = limit.nonce.getLane();
        _execAt(limit, MARK, 4e18);

        FundingIntent memory topUp = _fundingIntentAs(SUB, 500e6);
        topUp.nonce = NonceLib.pack(lane, 0);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.SeqInProgress.selector, topUp.nonce));
        _execFunding(_signFundingAs(TRADER_PK, topUp), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenCanceledLane_shouldRevert() public {
        FundingIntent memory topUp = _fundingIntent({amount: 500e6});
        uint192 lane = topUp.nonce.getLane();
        vm.prank(alice);
        tradeExecutor.invalidateLane(lane);
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _execFunding(_signFundingAs(TRADER_PK, topUp), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenOnClosedSession_shouldApply() public {
        // funding needs no exec price for the market: rescues still flow while closed
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: MKT, mark: MARK, exec: 0, fx: 1e18, fillDelta: 0, session: Session.CLOSED});

        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), _signQuotes(p));
        assertEq(am.balanceOf(SUB), 3500e6);
    }

    // ── account and authority ──

    function test_executeFundingIntent_whenAccountIsMain_shouldRevert() public {
        FundingIntent memory o = _fundingIntent({amount: 500e6});
        o.account = MAIN;
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, MAIN));
        _execFunding(_signFundingAs(TRADER_PK, o), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenSubaccountUnknown_shouldRevert() public {
        // the target subaccount must exist — funding cannot conjure it into existence
        FundingIntent memory o = _fundingIntent({amount: 500e6});
        o.account = _acct(alice, 99);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, o.account));
        _execFunding(_signFundingAs(TRADER_PK, o), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeFundingIntent_whenSubDelegateDeposits_shouldRevert() public {
        _grant(SUB, true);
        int256 mainBefore = am.balanceOf(MAIN);

        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), SUB));
        _execFunding(_signFundingAs(DELEGATE_PK, _delegateFunding(SUB, 800e6)), _bundle({mark: MARK, exec: 0}));

        assertEq(am.balanceOf(MAIN), mainBefore); // main is out of the sub delegate's reach
    }

    function test_executeFundingIntent_whenSubDelegateWithdraws_shouldReturnCollateralToMain() public {
        _fundSub(800e6); // the master funds the sub
        _grant(SUB, true);
        int256 mainBefore = am.balanceOf(MAIN);

        _execFunding(_signFundingAs(DELEGATE_PK, _delegateFunding(SUB, -300e6)), _bundle({mark: MARK, exec: 0}));
        assertEq(am.balanceOf(SUB), 500e6);
        assertEq(am.balanceOf(MAIN), mainBefore + 300e6);
    }

    // ── bundle and marks ──

    function test_executeFundingIntent_whenBundleEmpty_shouldFundUnlessPositionHeld() public {
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), _signQuotes(new MarketQuote[](0)));
        assertEq(am.balanceOf(SUB), 500e6);

        // when sub account has open position, should revert
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        vm.expectRevert(IMargin.MissingMark.selector);
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), _signQuotes(new MarketQuote[](0)));
    }

    function test_executeFundingIntent_shouldReadAccrualWithoutSettling() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 1e18); // longs receive $1 per unit
        assertEq(positionManager.pendingCashflow(SUB, MKT), 10e18); // 10 units × $1 pending

        // a margin-in reads the leg's pending cash for the margin check and settles nothing
        PriceBundle memory b = _bundle({mark: MARK, exec: 0});
        uint16[] memory held = new uint16[](1);
        held[0] = MKT;
        vm.expectCall(address(marketRegistry), abi.encodeCall(IMarketRegistry.accrualsOf, (held)));
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), b);

        // exactly the deposit: the pending roll is neither settled nor re-anchored
        assertEq(am.balanceOf(SUB), 3500e6);
        (IPositionManager.Position memory pos,) = positionManager.positionOf(SUB, MKT);
        assertEq(pos.accrualSnapshot, 0);
    }

    function test_executeFundingIntent_shouldLeavePendingAccrualsUnsettled() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _pushRoll(MKT, 3e18); // longs receive $3 per unit
        _pushFunding(MKT, -0.0001e18, MARK); // longs pay 0.0001 × 2,000 = $0.20 per unit

        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), _bundle({mark: MARK, exec: 0}));
        assertEq(am.balanceOf(SUB), 3500e6); // exactly the deposit — no accruals realized

        // roll = 10 × $3 = +30; funding = 10 × -$0.20 = -2; realized on the next touch of the size
        assertEq(positionManager.pendingCashflow(SUB, MKT), 28e18);
    }

    // ── margin state ──

    function test_executeFundingIntent_whenLiquidatableRescueTooSmall_shouldRevert() public {
        // the rescue bar is the MMR line, to the wei:
        // long at 1,720: eq 200 + x must reach mmr 344; short at 2,280: mmr 456
        _rescueBar({isLong: true, px: 1720e18, bar: 144e6}); // 200 + 144 = 344
        _rescueBar({isLong: false, px: 2280e18, bar: 256e6}); // 200 + 256 = 456
    }

    function _rescueBar(bool isLong, uint192 px, int256 bar) internal {
        bytes32 account = _freshBook((isLong ? int256(1) : int256(-1)) * 10e18);
        MarketQuote[] memory p = _mktQuotes({mark: px, exec: 0});
        assertEq(uint8(margin.classify(account, p)), uint8(MarginState.LIQUIDATABLE));

        // one wei under the MMR line still lands LIQUIDATABLE
        FundingIntent memory small = _fundingIntentAs(account, bar - 1);
        vm.expectRevert(ITradeExecutor.RescueTooSmall.selector);
        _execFunding(_signFundingAs(TRADER_PK, small), _bundle({mark: px, exec: 0}));

        // landing exactly ON the MMR line -> RESTRICTED
        _fundAt(account, bar, px);
        assertEq(am.balanceOf(account), 3000e6 + bar);
        assertEq(uint8(margin.classify(account, p)), uint8(MarginState.RESTRICTED));
    }

    function test_executeFundingIntent_whenBackstop_shouldRevert() public {
        // long at 1,705 (eq 50 < bmr 85.25), short at 2,295 (eq 50 < bmr 114.75)
        _backstopFundingBlocked({isLong: true, px: 1705e18});
        _backstopFundingBlocked({isLong: false, px: 2295e18});
    }

    function _backstopFundingBlocked(bool isLong, uint192 px) internal {
        bytes32 account = _freshBook((isLong ? int256(1) : int256(-1)) * 10e18);
        assertEq(uint8(margin.classify(account, _mktQuotes({mark: px, exec: 0}))), uint8(MarginState.BACKSTOP));

        // the pre-state gate blocks funding outright: even a rescue landing HEALTHY reverts
        FundingIntent memory f = _fundingIntentAs(account, 5000e6);
        vm.expectRevert(
            abi.encodeWithSelector(ITradeExecutor.OpNotAllowedInState.selector, uint8(MarginState.BACKSTOP))
        );
        _execFunding(_signFundingAs(TRADER_PK, f), _bundle({mark: px, exec: 0}));
    }

    // ── debt ──

    function test_executeFundingIntent_whenWithdrawingInDebt_shouldRevert() public {
        _hedgeInDebt();
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InsufficientBalance.selector, SUB, 1e6, int256(-500e6)));
        _execFunding(
            _signFundingAs(TRADER_PK, _fundingIntent({amount: -1e6})), _bundleFor({id: MKT2, mark: 2000e18, exec: 0})
        );
    }

    function test_executeFundingIntent_whenDepositingInDebt_shouldRepayFromTheCredit() public {
        _hedgeInDebt();
        int256 mainBefore = am.balanceOf(MAIN);
        int256 lpBefore = am.balanceOf(am.lpAccount());

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(MAIN, SUB, TransferKind.MARGIN, 800e6);
        _execFunding(
            _signFundingAs(TRADER_PK, _fundingIntent({amount: 800e6})), _bundleFor({id: MKT2, mark: 2000e18, exec: 0})
        );

        assertEq(am.balanceOf(SUB), 300e6);
        assertEq(am.balanceOf(MAIN), mainBefore - 800e6);
        assertEq(am.balanceOf(am.lpAccount()), lpBefore); // already credited with the loss
    }
}
