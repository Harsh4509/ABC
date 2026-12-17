// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SubStatus} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarginState, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../base/MarginTestBase.sol";
import {LiquidationHandler} from "./handlers/LiquidationHandler.sol";

/// @notice System invariants under random funding / trading / price / accrual / liquidation /
///         margin-factor sequences driven by LiquidationHandler.
contract LiquidationInvariantsTest is MarginTestBase {
    LiquidationHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new LiquidationHandler(am, pm, margin, liquidationExecutor, keeper, SIGNER_PK);
        targetContract(address(handler));
    }

    /// I1 — token-conservative accounting: no ledger operation creates or destroys value.
    /// Every balance in the system (trader main + subs + LP) plus the amount
    /// held by open withdrawal requests sums to the ledger total, which equals the escrowed tokens.
    function invariant_LedgerConservation() public view {
        int256 total = am.balanceOf(acct(handler.trader(), 0)) + am.balanceOf(am.lpAccount());
        uint256 n = handler.subCount();
        for (uint256 i; i < n; ++i) {
            total += am.balanceOf(handler.allSubs(i));
        }
        assertEq(total + int256(am.pendingWithdrawals()), int256(am.totalDeposits()), "ledger conservation violated");
        assertEq(token.balanceOf(address(am)), am.totalDeposits(), "escrow/ledger mismatch");
    }

    /// I2 — threshold ordering holds for the live book at current marks.
    function invariant_ThresholdOrdering() public view {
        MarketQuote[] memory quotes = handler.buildQuotes();
        MarginSnapshot memory snap = margin.state(handler.currentSub(), quotes);
        uint256 imr = snap.imr;
        uint256 mmr = snap.mmrOpen;
        uint256 bmr = snap.bmrOpen;
        assertLe(bmr, mmr, "bmr > mmr");
        assertLe(mmr, imr, "mmr > imr");
    }

    /// I2b — equal requirements remove the band between them. When every leg sits on MMR = IMR
    /// (open MMR plus the closed-leg reserve equals IMR) the account is never RESTRICTED; when
    /// open BMR equals open MMR it is never LIQUIDATABLE.
    function invariant_CollapsedBandsNeverReported() public view {
        MarketQuote[] memory quotes = handler.buildQuotes();
        bytes32 s = handler.currentSub();
        MarginSnapshot memory snap2 = margin.state(s, quotes);
        uint256 imr = snap2.imr;
        uint256 mmrOpen = snap2.mmrOpen;
        uint256 bmrOpen = snap2.bmrOpen;
        uint256 reserve = snap2.reserve;
        MarginState st = margin.classify(s, quotes);
        if (mmrOpen + reserve == imr) assertTrue(st != MarginState.RESTRICTED, "RESTRICTED with MMR = IMR");
        if (bmrOpen == mmrOpen) assertTrue(st != MarginState.LIQUIDATABLE, "LIQUIDATABLE with BMR = MMR");
    }

    /// I3 — success-path postconditions recorded by the handler (asserts are swallowed under
    /// fail_on_revert = false, so the handler flags instead).
    function invariant_NoRecordedViolations() public view {
        assertFalse(handler.violated(), handler.violationReason());
    }

    /// I4 — a closed subaccount is empty forever: zero balance, zero positions.
    function invariant_ClosedSubsAreEmpty() public view {
        uint256 n = handler.subCount();
        for (uint256 i; i < n; ++i) {
            bytes32 s = handler.allSubs(i);
            if (am.subStatusOf(s) == SubStatus.CLOSED) {
                assertEq(am.balanceOf(s), 0, "closed sub holds balance");
                assertEq(pm.countOf(s), 0, "closed sub holds positions");
            }
        }
    }

    /// I5 — only the LP account and a subaccount that still holds positions may be negative:
    /// every path that leaves a subaccount flat writes its negative balance off, and the
    /// trader's main never goes below zero.
    function invariant_NegativeBalanceOnlyOnLPOrSubWithPositions() public view {
        uint256 n = handler.subCount();
        for (uint256 i; i < n; ++i) {
            bytes32 s = handler.allSubs(i);
            if (am.balanceOf(s) < 0) assertGt(pm.countOf(s), 0, "flat sub left negative");
        }
        assertGe(am.balanceOf(acct(handler.trader(), 0)), 0, "trader main negative");
    }
}
