// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {IntentSigning} from "script/lib/IntentSigning.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {AccountIntent, AccountOpKind, IAccountExecutor, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, MarginMode, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {MarginSnapshot, MarginState, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {INonceLanes} from "src/interfaces/INonceLanes.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {SystemTestBase} from "../base/SystemTestBase.sol";
import {proxyAdminOf} from "../helpers/Proxies.sol";

/// @notice End-to-end user journeys on a production-shaped deployment: every action goes through a
///         keeper door with the user's signature, prices come from signed bundles, payouts go
///         through the withdrawal timelock, and each journey ends with the token-level
///         conservation check.
contract JourneysE2ETest is SystemTestBase {
    using AccountLib for address;

    /* ============================================================ */
    /* ===================== Trader lifecycle ===================== */
    /* ============================================================ */

    function test_journey_traderDepositsTradesWinsAndWithdrawsEverything() public {
        bytes32 sub = _onboard(ALICE_PK, 20_000e6);
        _fundSub(ALICE_PK, sub, 10_000e6);
        _trade(ALICE_PK, sub, BTC, 1e18); // 1 BTC long @ 50,000, 2% IMR = 1,000

        _setMark(BTC, 52_000e18);
        _trade(ALICE_PK, sub, BTC, CLOSE_ALL); // +2,000
        assertEq(am.balanceOf(sub), 12_000e6);
        assertEq(positions.countOf(sub), 0);

        _fundSub(ALICE_PK, sub, -12_000e6);
        _closeSubVia(ALICE_PK, sub);
        assertEq(uint8(am.subStatusOf(sub)), uint8(2)); // CLOSED

        bytes32 id = _requestWithdrawal(ALICE_PK, alice, 22_000e6);
        assertEq(am.balanceOf(alice.mainOf()), 0);
        assertEq(am.pendingWithdrawals(), 22_000e6);
        _assertConservation();

        _approveAndPay(id);
        assertEq(usdc.balanceOf(alice), 22_000e6, "the trader leaves with deposit + profit");
        assertEq(am.pendingWithdrawals(), 0);
        assertEq(uint8(am.withdrawalOf(id).status), uint8(WithdrawalStatus.PAID));
        assertEq(am.balanceOf(lp.mainOf()), 5_000_000e6 - 2000e6, "the LP paid the profit");
        _assertConservation();
        _assertBookMatches(BTC);
    }

    function test_journey_twoTradersOnOppositeSidesNetToZeroAgainstTheLP() public {
        bytes32 a = _onboard(ALICE_PK, 50_000e6);
        bytes32 b = _onboard(BOB_PK, 50_000e6);
        _fundSub(ALICE_PK, a, 20_000e6);
        _fundSub(BOB_PK, b, 20_000e6);
        _trade(ALICE_PK, a, ETH, 10e18);
        _trade(BOB_PK, b, ETH, -10e18);

        // funding: the long pays the short, the LP keeps only the markup
        IMarketRegistry.FundingUpdate[] memory f = new IMarketRegistry.FundingUpdate[](1);
        f[0] = IMarketRegistry.FundingUpdate(ETH, -0.001e18, 0.0005e18, 2000e18);
        vm.prank(operator);
        registry.pushFunding(f);

        _setMark(ETH, 2300e18);
        _trade(ALICE_PK, a, ETH, CLOSE_ALL);
        _trade(BOB_PK, b, ETH, CLOSE_ALL);

        // price PnL nets out; the LP earns the markup on both sides: 2 × 10 × 0.0005 × 2,000 = 20
        int256 lpGain = am.balanceOf(lp.mainOf()) - int256(5_000_000e6);
        assertEq(lpGain, 20e6, "LP keeps exactly the funding markup");
        assertEq(am.balanceOf(a) + am.balanceOf(b), 40_000e6 - 20e6);
        _assertConservation();
        _assertBookMatches(ETH);
    }

    function test_journey_fxQuotedMarketPaysInUsdAtTheCloseFx() public {
        bytes32 sub = _onboard(ALICE_PK, 10_000e6);
        _fundSub(ALICE_PK, sub, 10_000e6);
        _trade(ALICE_PK, sub, NIKKEI, 1e18); // 1 unit @ 40,000 yen

        _setMark(NIKKEI, 41_000e18); // +1,000 yen
        _fx[NIKKEI] = 0.007e18; // and the yen strengthens: pays at the close fx, not the open fx
        _trade(ALICE_PK, sub, NIKKEI, CLOSE_ALL);
        assertEq(am.balanceOf(sub), 10_007e6);
        _assertConservation();
    }

    /* ============================================================ */
    /* ===================== Liquidations ========================= */
    /* ============================================================ */

    function test_journey_crashLiquidatesPartiallyThenBackstopsAndTheLPWritesOffTheDebt() public {
        bytes32 sub = _onboard(ALICE_PK, 3000e6);
        _fundSub(ALICE_PK, sub, 3000e6);
        _trade(ALICE_PK, sub, BTC, 2e18); // 100,000 notional, IMR 2,000, MMR 1,000, BMR 500

        // a 1.3% drop: equity 1,700, below IMR, above MMR: RESTRICTED, the trader cannot add risk
        _setMark(BTC, 49_350e18);
        assertEq(uint8(_state(sub).state), uint8(MarginState.RESTRICTED));
        assertGt(_tryTrade(ALICE_PK, sub, BTC, 0.1e18).length, 0, "risk-add refused in RESTRICTED");

        // a 2.6% drop: equity 400 < MMR ~974; liquidatable but above BMR? BMR ~ 487 -> BACKSTOP
        _setMark(BTC, 49_000e18); // equity 1,000 vs MMR 980 -> RESTRICTED still
        _setMark(BTC, 48_800e18); // equity 600, MMR 976, BMR 488 -> LIQUIDATABLE
        assertEq(uint8(_state(sub).state), uint8(MarginState.LIQUIDATABLE));

        uint16[] memory ids = new uint16[](1);
        ids[0] = BTC;
        int256[] memory fills = new int256[](1);
        fills[0] = -1e18;
        PriceBundle memory plan = _liquidationBundle(ids, fills);
        vm.prank(keeper);
        liquidationDoor.liquidate(sub, plan, _noCommission());
        assertEq(_size(sub, BTC), 1e18, "half the book was cut");
        assertLt(uint8(_state(sub).state), uint8(MarginState.LIQUIDATABLE), "the cut restored the account");

        // the market gaps through the backstop: equity goes negative
        _setMark(BTC, 47_000e18);
        assertEq(uint8(_state(sub).state), uint8(MarginState.BACKSTOP));
        assertLt(_state(sub).equity, 0, "the loss exceeds the collateral");
        int256 lpBefore = am.balanceOf(lp.mainOf());
        int256 collateral = am.balanceOf(sub);
        PriceBundle memory all = _bundle();
        vm.prank(keeper);
        liquidationDoor.backstopLiquidate(sub, all);

        assertEq(positions.countOf(sub), 0, "backstop flattens the account");
        assertEq(am.balanceOf(sub), 0, "debt is written off, nothing is left");
        // the LP collects the collateral and nothing more: the rest of the loss is bad debt
        assertEq(am.balanceOf(lp.mainOf()) - lpBefore, collateral, "the LP absorbs the bad debt");
        _assertConservation();
        _assertBookMatches(BTC);
    }

    function test_journey_liquidationCannotTouchAHealthyNeighbourOfTheSameMaster() public {
        bytes32 risky = _onboard(ALICE_PK, 100_000e6);
        bytes32 safe = _openSubVia(ALICE_PK, MarginMode.ISOLATED);
        _fundSub(ALICE_PK, risky, 2000e6);
        _fundSub(ALICE_PK, safe, 50_000e6);
        _trade(ALICE_PK, risky, BTC, 1e18);
        _trade(ALICE_PK, safe, BTC, 1e18);

        _setMark(BTC, 48_700e18); // risky: equity 700 < MMR 487? no: MMR = 1% of 48,700 = 487
        _setMark(BTC, 48_400e18); // risky equity 400 < 484 -> LIQUIDATABLE; safe untouched
        assertGe(uint8(_state(risky).state), uint8(MarginState.LIQUIDATABLE));
        assertEq(uint8(_state(safe).state), uint8(MarginState.HEALTHY));

        uint16[] memory ids = new uint16[](1);
        ids[0] = BTC;
        int256[] memory fills = new int256[](1);
        fills[0] = -1e18;
        PriceBundle memory plan = _liquidationBundle(ids, fills);
        vm.prank(keeper);
        vm.expectRevert();
        liquidationDoor.liquidate(safe, plan, _noCommission());
        assertEq(_size(safe, BTC), 1e18);
        _assertConservation();
    }

    /* ============================================================ */
    /* ========================= LP door ========================== */
    /* ============================================================ */

    function test_journey_lpWithdrawsOnlyAgainstAFreshCompleteRoundAndNeverBeyondEquity() public {
        bytes32 sub = _onboard(ALICE_PK, 100_000e6);
        _fundSub(ALICE_PK, sub, 50_000e6);
        _trade(ALICE_PK, sub, BTC, 10e18);

        // the trader is up 50,000 unrealized: LP equity is down by it once the marks are pushed
        _setMark(BTC, 55_000e18);
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushAllMarks();
        assertEq(lpDoor.equity(), 5_000_000e18 - 50_000e18);
        assertEq(lpDoor.withdrawable(), 4_950_000e6);

        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(ILPEquity.ExceedsWithdrawable.selector, 4_950_001e6, 4_950_000e6));
        lpDoor.withdraw(4_950_001e6);

        // past max age the round no longer certifies the book
        vm.warp(vm.getBlockTimestamp() + LP_MAX_AGE + 1);
        assertEq(lpDoor.withdrawable(), 0);
        vm.prank(lp);
        vm.expectRevert();
        lpDoor.withdraw(1e6);

        _pushAllMarks();
        vm.prank(lp);
        lpDoor.withdraw(1_000_000e6);
        assertEq(usdc.balanceOf(lp), 1_000_000e6);
        _assertConservation();

        // the trader can still take the profit: the vault keeps it
        _trade(ALICE_PK, sub, BTC, CLOSE_ALL);
        _fundSub(ALICE_PK, sub, -100_000e6);
        bytes32 id = _requestWithdrawal(ALICE_PK, alice, 150_000e6);
        _approveAndPay(id);
        assertEq(usdc.balanceOf(alice), 150_000e6);
        _assertConservation();
    }

    function test_journey_lpCannotWithdrawTheTradersPendingPayouts() public {
        bytes32 sub = _onboard(ALICE_PK, 100_000e6);
        sub; // the trader only deposits
        _requestWithdrawal(ALICE_PK, alice, 100_000e6); // escrowed, not yet paid

        // the LP may take its own equity, never the escrowed request
        vm.warp(vm.getBlockTimestamp() + 1);
        _pushAllMarks();
        vm.prank(lp);
        lpDoor.withdraw(5_000_000e6);
        assertEq(usdc.balanceOf(address(am)), 100_000e6);
        _assertConservation();
    }

    /* ============================================================ */
    /* ========================== Halt ============================ */
    /* ============================================================ */

    function test_journey_haltingEveryDoorStopsTheDeploymentButLetsTradersCancel() public {
        bytes32 sub = _onboard(ALICE_PK, 10_000e6);
        _fundSub(ALICE_PK, sub, 5000e6);
        _trade(ALICE_PK, sub, BTC, 0.1e18);
        bytes32 id = _requestWithdrawal(ALICE_PK, alice, 1000e6);

        // three different halters stop the four doors
        vm.prank(securityAdmin);
        tradeDoor.halt();
        vm.prank(riskAdmin);
        liquidationDoor.halt();
        vm.prank(operator);
        accountDoor.halt();
        vm.prank(operator);
        lpDoor.halt();

        TradeIntent memory o = _tradeIntent(alice, sub, BTC, 0.1e18);
        (PriceBundle memory b, uint32 index) = _bundleWithFill(BTC, 0.1e18);
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        tradeDoor.executeTradeIntent(
            IntentSigning.signTradeIntent(ALICE_PK, o, address(tradeDoor)), b, index, _noCommission()
        );

        PriceBundle memory all = _bundle();
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        liquidationDoor.backstopLiquidate(sub, all);

        AccountIntent memory open = _accountIntent(alice, AccountOpKind.OPEN_SUB, alice.mainOf());
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        accountDoor.executeAccountIntent(IntentSigning.signAccountIntent(ALICE_PK, open, address(accountDoor)), "");

        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        lpDoor.pushMarks(all);
        vm.prank(lp);
        vm.expectRevert(IKeeperBase.Halted.selector);
        lpDoor.withdraw(1e6);

        // a ready payout cannot run through a halted account door
        bytes memory call_ = abi.encodeCall(IAccountExecutor.executeWithdrawal, (id));
        vm.prank(approver);
        withdrawalTimelock.schedule(address(accountDoor), 0, call_, bytes32(0), id, WITHDRAWAL_DELAY);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);
        vm.expectRevert(IKeeperBase.Halted.selector);
        withdrawalTimelock.execute(address(accountDoor), 0, call_, bytes32(0), id);

        // the trader still cancels their own lanes on a halted door
        uint192 lane = uint192(o.nonce >> 64);
        vm.prank(alice);
        tradeDoor.invalidateLane(lane);

        // halters cannot lift a halt; the security admin does
        vm.prank(operator);
        vm.expectRevert();
        accountDoor.unhalt();
        vm.prank(securityAdmin);
        accountDoor.unhalt();
        withdrawalTimelock.execute(address(accountDoor), 0, call_, bytes32(0), id);
        assertEq(usdc.balanceOf(alice), 1000e6);

        // after the cancel delay the halted-time cancel holds once trading resumes
        vm.prank(securityAdmin);
        tradeDoor.unhalt();
        vm.warp(vm.getBlockTimestamp() + CANCEL_DELAY);
        (b,) = _bundleWithFill(BTC, 0.1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        tradeDoor.executeTradeIntent(
            IntentSigning.signTradeIntent(ALICE_PK, o, address(tradeDoor)), b, index, _noCommission()
        );
        _assertConservation();
    }

    /* ============================================================ */
    /* ======================= Delegation ========================= */
    /* ============================================================ */

    function test_journey_delegateTradesTheSubUntilExpiryAndNeverReceivesFunds() public {
        bytes32 sub = _onboard(ALICE_PK, 10_000e6);
        _fundSub(ALICE_PK, sub, 5000e6);
        uint64 until = uint64(vm.getBlockTimestamp() + 1 days);
        _grant(ALICE_PK, sub, delegate, until);

        // the sub delegate trades for the master
        _trade(DELEGATE_PK, sub, ETH, 1e18);
        assertEq(_size(sub, ETH), 1e18);

        // but it cannot pull collateral out of main, nor request a withdrawal
        AccountIntent memory w = _accountIntent(delegate, AccountOpKind.WITHDRAW, alice.mainOf());
        w.amount = 1e6;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IAccountExecutor.Unauthorized.selector, delegate, alice.mainOf()));
        accountDoor.executeAccountIntent(IntentSigning.signAccountIntent(DELEGATE_PK, w, address(accountDoor)), "");

        // once the grant expires the delegate's signature is worthless
        vm.warp(until + 1);
        bytes memory err = _tryTrade(DELEGATE_PK, sub, ETH, CLOSE_ALL);
        assertEq(bytes4(err), ITradeExecutor.Unauthorized.selector);
        _trade(ALICE_PK, sub, ETH, CLOSE_ALL);
        _assertConservation();
    }

    function test_journey_mainDelegateWithdrawalPaysTheMasterNotTheDelegate() public {
        _onboard(ALICE_PK, 10_000e6);
        _grant(ALICE_PK, alice.mainOf(), delegate, 0);
        bytes32 id = _requestWithdrawal(DELEGATE_PK, alice, 4000e6);
        _approveAndPay(id);
        assertEq(usdc.balanceOf(alice), 4000e6);
        assertEq(usdc.balanceOf(delegate), 0);
        _assertConservation();
    }

    /* ============================================================ */
    /* ===================== Market lifecycle ===================== */
    /* ============================================================ */

    function test_journey_marketWindsDownIsForceClosedDelistedAndTheLPRoundSkipsIt() public {
        bytes32 a = _onboard(ALICE_PK, 20_000e6);
        bytes32 b = _onboard(BOB_PK, 20_000e6);
        _fundSub(ALICE_PK, a, 10_000e6);
        _fundSub(BOB_PK, b, 10_000e6);
        _trade(ALICE_PK, a, ETH, 2e18);
        _trade(BOB_PK, b, ETH, -1e18);

        vm.prank(riskAdmin);
        registry.setStatus(ETH, IMarketRegistry.MarketStatus.REDUCE_ONLY);
        assertGt(_tryTrade(ALICE_PK, a, ETH, 1e18).length, 0, "no new risk in REDUCE_ONLY");
        _trade(ALICE_PK, a, ETH, -1e18); // reducing is fine

        // delisting with open interest is refused
        vm.prank(riskAdmin);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.MarketHasPositions.selector, ETH, uint256(2)));
        registry.setStatus(ETH, IMarketRegistry.MarketStatus.DELISTED);

        _setMark(ETH, 2100e18);
        PriceBundle memory bundle = _bundle();
        vm.startPrank(keeper);
        liquidationDoor.forceClose(a, ETH, bundle, _indexOf(bundle, ETH));
        liquidationDoor.forceClose(b, ETH, bundle, _indexOf(bundle, ETH));
        vm.stopPrank();
        assertEq(positions.countOf(a), 0);
        assertEq(positions.countOf(b), 0);

        vm.prank(riskAdmin);
        registry.setStatus(ETH, IMarketRegistry.MarketStatus.DELISTED);
        assertEq(registry.listedCount(), 2);

        // a round now completes on the two markets left
        vm.warp(vm.getBlockTimestamp() + LP_WINDOW + 1);
        _pushAllMarks();
        assertTrue(lpDoor.currentRound().complete);
        assertEq(lpDoor.currentRound().covered, 2);
        _assertConservation();
        _assertBookMatches(ETH);
    }

    function test_journey_closedSessionFreezesALegAndTheBackstopKeepsItsReserve() public {
        bytes32 sub = _onboard(ALICE_PK, 10_000e6);
        _fundSub(ALICE_PK, sub, 4000e6);
        _trade(ALICE_PK, sub, NIKKEI, 1e18); // 260 USD notional at 0.0065
        _trade(ALICE_PK, sub, BTC, 2e18); // 100,000 notional

        _setSession(NIKKEI, Session.CLOSED);
        assertGt(_tryTrade(ALICE_PK, sub, NIKKEI, CLOSE_ALL).length, 0, "nothing fills in a closed session");

        _setMark(BTC, 48_000e18); // -4,000: equity ~0 -> BACKSTOP
        MarginSnapshot memory s = _state(sub);
        assertEq(uint8(s.state), uint8(MarginState.BACKSTOP));
        assertGt(s.reserve, 0);

        PriceBundle memory all = _bundle();
        vm.prank(keeper);
        liquidationDoor.backstopLiquidate(sub, all);
        assertEq(_size(sub, BTC), 0, "the open leg is closed");
        assertEq(_size(sub, NIKKEI), 1e18, "the closed leg rides through");
        _assertConservation();
        _assertBookMatches(BTC);
        _assertBookMatches(NIKKEI);
    }

    /* ============================================================ */
    /* ========================= Upgrade ========================== */
    /* ============================================================ */

    function test_journey_upgradingTheTradeDoorKeepsLanesSequenceAndPositions() public {
        bytes32 sub = _onboard(ALICE_PK, 10_000e6);
        _fundSub(ALICE_PK, sub, 5000e6);
        _trade(ALICE_PK, sub, BTC, 0.1e18);
        uint64 opSeq = tradeDoor.opSeq();
        uint192 lane = _lane[alice];
        uint64 next = tradeDoor.nextSeq(alice, lane);

        ProxyAdmin admin = proxyAdminOf(address(tradeDoor));
        TradeExecutor newImpl = new TradeExecutor();
        vm.prank(proxyAdminOwner);
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(tradeDoor)), address(newImpl), "");

        assertEq(tradeDoor.opSeq(), opSeq);
        assertEq(tradeDoor.nextSeq(alice, lane), next);
        assertTrue(tradeDoor.keepers(keeper));
        assertEq(tradeDoor.owner(), owner);
        _trade(ALICE_PK, sub, BTC, CLOSE_ALL);
        assertEq(tradeDoor.opSeq(), opSeq + 1);

        // the owner alone cannot upgrade: the proxy admin is a separate key
        vm.prank(owner);
        vm.expectRevert();
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(tradeDoor)), address(newImpl), "");
        _assertConservation();
    }

    /* ============================================================ */
    /* ======================== Commission ======================== */
    /* ============================================================ */

    function test_journey_commissionRecipientEarnsOnEveryFillAndWithdrawsIt() public {
        bytes32 sub = _onboard(ALICE_PK, 100_000e6);
        _onboard(CAROL_PK, 1e6); // the recipient needs an open main
        _fundSub(ALICE_PK, sub, 50_000e6);

        TradeIntent memory o = _tradeIntent(alice, sub, BTC, 1e18);
        _execTrade(ALICE_PK, o, _commissionTo(carol, 0.001e18)); // 50 on 50,000
        o = _tradeIntent(alice, sub, BTC, CLOSE_ALL);
        _execTrade(ALICE_PK, o, _commissionTo(carol, 0.0005e18)); // 25
        assertEq(am.balanceOf(carol.mainOf()), 1e6 + 75e6);
        assertEq(am.balanceOf(sub), 50_000e6 - 75e6);

        bytes32 id = _requestWithdrawal(CAROL_PK, carol, 76e6);
        _approveAndPay(id);
        assertEq(usdc.balanceOf(carol), 76e6);
        _assertConservation();
    }

    /* ============================================================ */
    /* ======================= Special accounts =================== */
    /* ============================================================ */

    /// @dev The LP's master is a special account: deposits, delegations, withdrawals and
    ///      commission are refused for it, and so is a subaccount. Every trade needs an open
    ///      subaccount, so the LP, the counterparty to every trade, cannot trade.
    function test_journey_lpCannotOpenATradingSubaccount() public {
        uint256 lpPk = 0x1A1A;
        address lp2 = vm.addr(lpPk);
        vm.prank(owner);
        am.setLP(lp2); // the old LP's ledger balance moves to the new LP main
        _track(lp2.mainOf());

        AccountIntent memory o = _accountIntent(lp2, AccountOpKind.OPEN_SUB, lp2.mainOf());
        SignedAccountIntent memory signed = IntentSigning.signAccountIntent(lpPk, o, address(accountDoor));
        vm.expectRevert(IAccountManager.CannotOpenSubaccountForLP.selector);
        vm.prank(keeper);
        accountDoor.executeAccountIntent(signed, "");

        assertEq(am.nextSubId(lp2), 1, "the LP master holds only its main");
        bytes32 wouldBeSub = lp2.toAccount(AccountLib.toSubId(MarginMode.CROSS, 1));
        assertEq(uint8(am.subStatusOf(wouldBeSub)), 0, "no trading subaccount exists");
        _assertConservation();
    }

    /// @dev A trader cannot be made the LP: its subaccounts would let the LP trade, and the
    ///      pool's balance would land next to them. A former LP is an ordinary master again and
    ///      opens subaccounts like anyone, with none of the pool's balance left on its main.
    function test_journey_traderCannotBecomeTheLPAndFormerLPTradesAsAUser() public {
        _execAccount(ALICE_PK, _accountIntent(alice, AccountOpKind.OPEN_SUB, alice.mainOf()), "");
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.LPHasSubaccounts.selector, alice));
        vm.prank(owner);
        am.setLP(alice);

        uint256 lpPk = 0x1A1A;
        address lp2 = vm.addr(lpPk);
        vm.prank(owner);
        am.setLP(lp2);
        _track(lp2.mainOf());
        address lp3 = makeAddr("lp3");
        vm.prank(owner);
        am.setLP(lp3);
        _track(lp3.mainOf());
        assertEq(am.balanceOf(lp2.mainOf()), 0, "the pool balance followed the LP");

        _execAccount(lpPk, _accountIntent(lp2, AccountOpKind.OPEN_SUB, lp2.mainOf()), "");
        bytes32 sub = lp2.toAccount(AccountLib.toSubId(MarginMode.CROSS, 1));
        _track(sub);
        assertEq(uint8(am.subStatusOf(sub)), 1, "the former LP opened a subaccount");
        assertEq(am.balanceOf(sub), 0);
        _assertConservation();
    }
}
