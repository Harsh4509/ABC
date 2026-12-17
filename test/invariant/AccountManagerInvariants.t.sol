// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {StdInvariant} from "forge-std/StdInvariant.sol";

import {IAccountManager, SubStatus, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../base/AccountManagerTestBase.sol";
import {AccountManagerHandler} from "./handlers/AccountManagerHandler.sol";

/// @notice The ledger's accounting, escrow, withdrawal and subaccount invariants under random
///         deposits, withdrawals, subaccount churn, LP flows, profit and loss, seizures,
///         commissions and debt write-offs driven by AccountManagerHandler.
contract AccountManagerInvariantsTest is StdInvariant, AccountManagerTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    AccountManagerHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new AccountManagerHandler(
            manager,
            token,
            tradeExecutor,
            accountExecutor,
            liquidationExecutor,
            lp,
            [treasury, partner],
            [alice, bob],
            [pkOf[alice], pkOf[bob]]
        );

        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = handler.deposit.selector;
        selectors[1] = handler.requestWithdrawal.selector;
        selectors[2] = handler.openSubaccount.selector;
        selectors[3] = handler.closeSubaccount.selector;
        selectors[4] = handler.depositFromLP.selector;
        selectors[5] = handler.moveFor.selector;
        selectors[6] = handler.seizeToLP.selector;
        selectors[7] = handler.applyProfit.selector;
        selectors[8] = handler.applyLoss.selector;
        selectors[9] = handler.chargeCommission.selector;
        selectors[10] = handler.writeOffDebtIfFlat.selector;
        selectors[11] = handler.payWithdrawal.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// Internal ledger operations are zero-sum; only deposits/LP topups and paid withdrawals
    /// are permitted to change the aggregate ledger.
    function invariant_NetAccountingEqualsExternalFlows() public view {
        assertEq(manager.totalDeposits(), handler.externalInflows() - handler.externalOutflows());
    }

    /// Every unit of collateral recorded in the ledger is backed one-for-one by escrowed tokens.
    function invariant_EscrowBalanceEqualsTotalCollateral() public view {
        assertEq(token.balanceOf(address(manager)), manager.totalDeposits());
    }

    /// The signed sum of all known account balances plus the escrowed withdrawal requests equals
    /// the aggregate collateral counter.
    function invariant_AccountBalancesSumToTotalCollateral() public view {
        int256 sum;
        uint256 count = handler.accountCount();
        for (uint256 i; i < count; ++i) {
            sum += manager.balanceOf(handler.accountAt(i));
        }
        assertEq(sum + int256(manager.pendingWithdrawals()), int256(manager.totalDeposits()));
    }

    /// Collateral leaves the escrow only through payWithdrawal: every other function the handler
    /// drives, across all three doors and the LP, leaves the token balance at least where the
    /// inflows put it.
    function invariant_OnlyPaidWithdrawalsLeaveTheEscrow() public view {
        assertEq(token.balanceOf(address(manager)), handler.externalInflows() - handler.externalOutflows());
    }

    /// pendingWithdrawals is exactly the amount held by requests not yet PAID.
    function invariant_PendingWithdrawalsMatchOpenRequests() public view {
        uint256 open;
        uint256 count = handler.withdrawalCount();
        for (uint256 i; i < count; ++i) {
            IAccountManager.WithdrawalRequest memory r = manager.withdrawalOf(handler.withdrawalIds(i));
            if (r.status != WithdrawalStatus.PAID) open += r.amount;
        }
        assertEq(manager.pendingWithdrawals(), open);
    }

    /// PAID is terminal: a paid request never changes status again.
    function invariant_SettledWithdrawalsAreTerminal() public view {
        uint256 count = handler.withdrawalCount();
        for (uint256 i; i < count; ++i) {
            bytes32 id = handler.withdrawalIds(i);
            WithdrawalStatus settled = handler.settled(id);
            if (settled != WithdrawalStatus.NONE) assertEq(uint8(manager.withdrawalOf(id).status), uint8(settled));
        }
    }

    /// Only the LP account and subaccounts may go negative: masters' mains, the commission
    /// recipients' included, never do.
    function invariant_OnlyLPAndSubsGoNegative() public view {
        uint256 count = handler.accountCount();
        bytes32 lpAccount = handler.lp().mainOf();
        for (uint256 i; i < count; ++i) {
            bytes32 account = handler.accountAt(i);
            if (account == lpAccount || !account.isMain()) continue;
            assertGe(manager.balanceOf(account), 0);
        }
    }

    /// Once a subaccount is closed, no operation can return it to OPEN or NONE, and the close
    /// swept its balance to main, so it never holds collateral again.
    function invariant_ClosedSubsAreTerminalAndEmpty() public view {
        uint256 count = handler.accountCount();
        for (uint256 i; i < count; ++i) {
            bytes32 account = handler.accountAt(i);
            if (handler.wasClosed(account)) {
                assertEq(uint8(manager.subStatusOf(account)), uint8(SubStatus.CLOSED));
                assertEq(manager.balanceOf(account), 0);
            }
        }
    }

    /// A subaccount's margin mode is the one recorded at open, for its whole life.
    function invariant_ModeIsFixedAtOpen() public view {
        for (uint256 i; i < 2; ++i) {
            bytes32[] memory subs = handler.subsOf(handler.actorAt(i));
            for (uint256 j; j < subs.length; ++j) {
                assertEq(uint8(manager.modeOf(subs[j])), uint8(handler.modeAtOpen(subs[j])));
            }
        }
    }

    /// Allocation is monotonic: nextSubId is exactly one beyond every allocated subaccount id.
    function invariant_NextSubIdStrictlyTracksAllocation() public view {
        for (uint256 i; i < 2; ++i) {
            address actor = handler.actorAt(i);
            uint256 opened = handler.openedCount(actor);
            bool hasAnyAccount = handler.mainOpened(actor) || opened > 0;
            assertEq(manager.nextSubId(actor), hasAnyAccount ? opened + 1 : 0);
        }
    }

    /// Any account discovered through a successful state transition has left NONE forever.
    function invariant_KnownAccountsNeverReturnToNone() public view {
        uint256 count = handler.accountCount();
        for (uint256 i; i < count; ++i) {
            assertTrue(manager.subStatusOf(handler.accountAt(i)) != SubStatus.NONE);
        }
    }
}
