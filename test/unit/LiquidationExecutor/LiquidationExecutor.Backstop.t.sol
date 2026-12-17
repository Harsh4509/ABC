// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice backstopLiquidate: free-bucket gate, close OPEN legs at mark, debt booked beyond the
///         balance and written off as bad debt once flat, closed legs surviving behind their
///         kept reserve, order independence; the subaccount always stays open.
/// Default fixture = Liquidations §2.6-A: collateral 1,500; 1 BTC entry 60,000 (mark 58,800);
/// 10 ETH entry 3,000 (mark 2,985) → equity 150 < BMR 351.435 → BACKSTOP.
contract LiquidationExecutorBackstopTest is MarginTestBase {
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        fund(sub, 1500e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(px(BTC, 58_800e18));
        ps.push(px(ETH, 2985e18));
    }

    function test_RevertWhen_AboveBackstop() public {
        fund(sub, 500e6); // equity 650 ≥ bmr 351.435
        PriceBundle memory b = bundle(ps);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.AboveBackstop.selector, int256(650e18), uint256(351_435_000e12))
        );
        backstop(sub, b);
    }

    function test_RevertWhen_EquityExactlyBmr() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 210e6);
        setPos(s2, BTC, 1e18, 50_000e18); // flat → eq 210 == bmr 210 → normal path territory
        MarketQuote[] memory p = quotes1(px(BTC, 50_000e18));
        PriceBundle memory b = bundle(p);
        vm.expectRevert(
            abi.encodeWithSelector(ILiquidationExecutor.AboveBackstop.selector, int256(210e18), uint256(210e18))
        );
        backstop(s2, b);
    }

    function test_RevertWhen_EmptyBook() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 100e6);
        MarketQuote[] memory none = new MarketQuote[](0);
        PriceBundle memory b = bundle(none);
        // eq = 100 ≥ bmr = 0 — an empty book can never be below backstop (balances are unsigned)
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.AboveBackstop.selector, int256(100e18), uint256(0)));
        backstop(s2, b);
    }

    /// §2.6-A: the trader receives nothing — remaining equity IS the seizure.
    function test_HappySeize_ResidualSwept_NoBadDebt() public {
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.SEIZURE, 150e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), sub, 150e18);
        backstop(sub, bundle(ps));
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 1500e6); // 1,350 loss + 150 residual
        assertEq(pm.countOf(sub), 0);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }

    /// A CLOSING leg is closed at mark like an open one: only a CLOSED leg rides through.
    function test_ClosingLeg_ClosedAtMarkLikeOpen() public {
        MarketQuote[] memory p = quotes2(pxClosing(BTC, 58_800e18, 0), px(ETH, 2985e18));
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.SEIZURE, 150e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), sub, 150e18);
        backstop(sub, bundle(p));
        assertEq(am.balanceOf(sub), 0);
        assertEq(pm.countOf(sub), 0);
    }

    function test_CallOrder_CloseEachLeg_NetSettleOnce() public {
        // ledger side, in order: net loss once, residual sweep
        vm.expectEmit(true, true, true, false, address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.PNL, 0);
        vm.expectEmit(true, true, true, false, address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.SEIZURE, 0);
        backstop(sub, bundle(ps));
        assertCall(0, "pm.closeAtMark:1"); // settle + realize at mark inside the PM
        assertCall(1, "pm.closeAtMark:2");
        assertEq(rec.count(), 2);
    }

    function test_BadDebt_GapThroughZero() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1500e6);
        setPos(s2, CL, 200e18, 78e18);
        MarketQuote[] memory p = quotes1(px(CL, 68e18)); // live reopen mark
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.BAD_DEBT, 500e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, -500e18);
        backstop(s2, bundle(p));
        assertEq(am.balanceOf(s2), 0); // the −500 is written off onto the LP
        assertEq(am.balanceOf(am.lpAccount()), 1500e6); // all that was collectible
        assertEq(uint8(am.subStatusOf(s2)), uint8(SubStatus.OPEN));
    }

    /// §2.5: closed legs are NEVER force-realized at frozen prints. The open leg's loss can
    /// impair the reserve (here: wipe it), but the frozen leg and the subaccount survive to
    /// meet their cliff at reopen — the frozen +1,000 stays unrealized and the loss beyond the
    /// balance stays as a negative balance, repaid from it at reopen.
    function test_ClosedLegSurvives_OpenLegLossImpairsReserve() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 100e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 59,200 → −800 (open)
        setPos(s2, AAPL, 100e18, 200e18); // frozen at 210 → +1,000 counts; reserve 1.5%×21,000 = 315
        MarketQuote[] memory p = quotes2(px(BTC, 59_200e18), pxC(AAPL, 210e18));
        MarginSnapshot memory snap = margin.state(s2, p);
        int256 eq0 = snap.equity;
        uint256 rsv0 = snap.reserve;
        assertEq(eq0, 300e18); // 100 − 800 + 1,000 — full frozen UPnL
        assertEq(rsv0, 315e18);
        // free = −15 < BMR_open 248.64 → BACKSTOP; only BTC is closable

        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, 300e18); // frozen leg remains: no write-off
        backstop(s2, bundle(p));

        assertEq(am.balanceOf(s2), -700e6); // reserve fully impaired: 800 lost against 100
        assertEq(am.balanceOf(am.lpAccount()), 800e6); // 100 collected + 700 owed
        assertEq(pm.sizeOf(s2, AAPL), 100e18); // frozen leg rides through
        assertEq(uint8(am.subStatusOf(s2)), uint8(SubStatus.OPEN)); // survives holding it
    }

    /// The sweep takes only what sits ABOVE the kept reserve; the reserve stays with the
    /// surviving closed leg.
    function test_ClosedLegSurvives_ResidualAboveKeptReserveSwept() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 2000e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,500 → −1,500 (open)
        setPos(s2, AAPL, 100e18, 200e18); // frozen at 195 → −500; reserve 292.5
        MarketQuote[] memory p = quotes2(px(BTC, 58_500e18), pxC(AAPL, 195e18));
        MarginSnapshot memory snap2 = margin.state(s2, p);
        int256 eq0 = snap2.equity;
        uint256 rsv0 = snap2.reserve;
        assertEq(eq0, 0); // 2,000 − 1,500 − 500
        assertEq(rsv0, 292_500e15); // free = −292.5 < BMR_open → BACKSTOP

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(s2, am.lpAccount(), TransferKind.SEIZURE, 207_500e3);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, 0); // balance 500 − kept 292.5
        backstop(s2, bundle(p));

        assertEq(am.balanceOf(s2), 292_500e3); // the kept reserve stays with the leg
        assertEq(pm.sizeOf(s2, AAPL), 100e18);
        assertEq(uint8(am.subStatusOf(s2)), uint8(SubStatus.OPEN));
    }

    /// badDebt must not depend on which leg settles first — cash effects aggregate in memory
    /// and settle net once. Mirrored market-id assignment ⇒ identical outcome.
    function test_OrderIndependence_MirroredLegOrder() public {
        uint16 M10 = 10;
        uint16 M11 = 11;
        addMarket(M10, 2.4e16);
        addMarket(M11, 2.4e16);

        bytes32 a = openSub(alice);
        bytes32 b = openSub(alice);
        fund(a, 100e6);
        fund(b, 100e6);
        // A: loss leg on the LOWER id (settles first); B: loss leg on the HIGHER id
        setPos(a, M10, 1e18, 60_000e18); // mark 59,000 → −1,000
        setPos(a, M11, 1e18, 50_000e18); // mark 50,400 → +400
        setPos(b, M10, 1e18, 50_000e18); // mark 50,400 → +400
        setPos(b, M11, 1e18, 60_000e18); // mark 59,000 → −1,000

        backstop(a, bundle(quotes2(px(M10, 59_000e18), px(M11, 50_400e18))));
        int256 lpAfterA = am.balanceOf(am.lpAccount());
        backstop(b, bundle(quotes2(px(M10, 50_400e18), px(M11, 59_000e18))));
        int256 lpDeltaB = am.balanceOf(am.lpAccount()) - lpAfterA;

        // both: net −600 vs balance 100 → applied 100, badDebt −500, residual 0
        assertEq(lpAfterA, 100e6);
        assertEq(lpDeltaB, 100e6);
        assertEq(am.balanceOf(a), 0);
        assertEq(am.balanceOf(b), 0);
    }

    /// Decided (§2.5): a 100%-closed book cannot be backstopped during closure at all —
    /// frozen prints clear no risk; the full cliff applies at reopen, under live prices.
    function test_AllClosedLegsBook_NothingToBackstop() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 100e6);
        setPos(s2, AAPL, 100e18, 200e18);
        MarketQuote[] memory p = quotes1(pxC(AAPL, 190e18)); // −1,000 frozen loss → deep below BMR
        PriceBundle memory b = bundle(p);
        vm.expectRevert(ILiquidationExecutor.NothingToBackstop.selector);
        backstop(s2, b);
        assertEq(pm.sizeOf(s2, AAPL), 100e18); // nothing happened
        assertEq(uint8(am.subStatusOf(s2)), uint8(SubStatus.OPEN));
    }

    /// Pending accruals count at the gate AND settle into the net during the seize.
    function test_PendingAccruals_GateAndSettlement() public {
        pm.setPending(sub, BTC, -50e18);
        int256 eqGate = margin.state(sub, ps).equity;
        assertEq(eqGate, 100e18); // 150 − 50
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(sub, am.lpAccount(), TransferKind.SEIZURE, 100e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), sub, 100e18); // net −1,400 → residual 100
        backstop(sub, bundle(ps));
        assertEq(am.balanceOf(am.lpAccount()), 1500e6);
    }

    /// The frozen leg reopens at a loss: the backstop closes it, the book is flat, and the
    /// debt carried from Friday plus the new loss is written off.
    function test_FrozenLegDebt_WrittenOffWhenReopenFlattens() public {
        bytes32 s2 = _frozenWinnerInDebt();
        MarketQuote[] memory p = quotes1(px(AAPL, 190e18)); // −1,000: equity −1,700 < BMR 99.75

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.BAD_DEBT, 1700e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, -1700e18);
        backstop(s2, bundle(p));

        assertEq(pm.countOf(s2), 0);
        assertEq(am.balanceOf(s2), 0);
        assertEq(am.balanceOf(am.lpAccount()), 100e6); // 1,800 credited, 1,700 written off
    }

    /// The frozen leg reopens at a profit that covers the debt: the profit lifts the balance
    /// back above zero and the rest is seized.
    function test_FrozenLegProfit_RepaysDebtThenResidualSeized() public {
        bytes32 s2 = _frozenWinnerInDebt();
        MarketQuote[] memory p = quotes1(px(AAPL, 208e18)); // +800: equity 100 < BMR 109.2

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.PNL, 800e6);
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(s2, am.lpAccount(), TransferKind.SEIZURE, 100e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, 100e18);
        backstop(s2, bundle(p));

        assertEq(pm.countOf(s2), 0);
        assertEq(am.balanceOf(s2), 0);
        assertEq(am.balanceOf(am.lpAccount()), 100e6); // 800 − 800 paid out + 100 seized
    }

    /// @dev Friday backstop of test_ClosedLegSurvives_OpenLegLossImpairsReserve: BTC closed,
    ///      AAPL 100 @ 200 still open, the sub at −700, the LP at 800 (100 collected + 700 owed).
    function _frozenWinnerInDebt() internal returns (bytes32 s2) {
        s2 = openSub(alice);
        fund(s2, 100e6);
        setPos(s2, BTC, 1e18, 60_000e18);
        setPos(s2, AAPL, 100e18, 200e18);
        backstop(s2, bundle(quotes2(px(BTC, 59_200e18), pxC(AAPL, 210e18))));
        assertEq(am.balanceOf(s2), -700e6);
    }
}
