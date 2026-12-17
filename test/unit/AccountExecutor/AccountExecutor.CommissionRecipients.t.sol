// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, MarginMode, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice AccountExecutor withdrawals by commission recipients.
contract AccountExecutorCommissionRecipientsTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    /// A recipient collects commission on its main account and withdraws it like any master:
    /// signed request, approval through the timelock, tokens paid to its own address.
    function test_CommissionRecipient_WithdrawsWhatItEarnedToItself() public {
        _openAccountAs(bobPk, bob);
        _earnCommission(bob, 25e6);
        assertEq(am.balanceOf(bob.mainOf()), 25e6);

        bytes32 id = _requestWithdrawalAs(bobPk, bob, 25e6);
        assertEq(am.balanceOf(bob.mainOf()), 0);
        assertEq(am.pendingWithdrawals(), 25e6);

        _approveAndPay(id);

        assertEq(token.balanceOf(bob), 25e6, "paid to the recipient's own address");
        assertEq(uint8(am.withdrawalOf(id).status), uint8(WithdrawalStatus.PAID));
        assertEq(am.pendingWithdrawals(), 0);
        assertEq(token.balanceOf(address(am)), am.totalDeposits(), "escrow matches the ledger");
    }

    /// A master can be paid commission once it has opened an account with its own signed
    /// intent, and not before.
    function test_CommissionRecipient_IsPaidOnlyOnceItOpensAnAccount() public {
        _deposit(25e6);
        bytes32 sub = _openSub(MarginMode.CROSS);
        vm.prank(tradeExecutor);
        am.moveFor(alice.mainOf(), sub, 25e6);
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](1);
        shares[0] = IAccountManager.CommissionShare({recipient: bob, share: 1e18});

        vm.prank(tradeExecutor);
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, bob));
        am.chargeCommission(sub, 25e6, shares);

        _openAccountAs(bobPk, bob);
        vm.prank(tradeExecutor);
        am.chargeCommission(sub, 25e6, shares);

        assertEq(am.balanceOf(bob.mainOf()), 25e6);
    }

    /// A treasury held in a smart wallet such as a Safe: its owner signs through 1271 and the
    /// tokens land in the wallet.
    function test_CommissionRecipient_WhenSmartWallet_WithdrawsToTheWallet() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob); // bob's key controls the wallet
        _openAccountAs(bobPk, address(wallet));
        _earnCommission(address(wallet), 40e6);

        _approveAndPay(_requestWithdrawalAs(bobPk, address(wallet), 40e6));

        assertEq(token.balanceOf(address(wallet)), 40e6);
        assertEq(token.balanceOf(bob), 0, "the wallet is paid, not its signer");
        assertEq(am.balanceOf(address(wallet).mainOf()), 0);
    }

    /// A recipient cannot take out more than it earned.
    function test_CommissionRecipient_CannotWithdrawMoreThanItEarned() public {
        _openAccountAs(bobPk, bob);
        _earnCommission(bob, 25e6);

        AccountIntent memory o = _intentBy(bob, AccountOpKind.WITHDRAW);
        o.account = bob.mainOf();
        o.amount = 25e6 + 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccountManager.InsufficientBalance.selector, bob.mainOf(), uint256(25e6 + 1), uint256(25e6)
            )
        );
        _exec(_signAs(bobPk, o), NO_PERMIT);
    }

    /// @dev `master` opens its account with a signed OPEN_SUB intent from `pk`.
    function _openAccountAs(uint256 pk, address master) internal {
        AccountIntent memory o = _intentBy(master, AccountOpKind.OPEN_SUB);
        o.account = master.mainOf();
        o.mode = MarginMode.CROSS;
        _exec(_signAs(pk, o), NO_PERMIT);
    }

    /// @dev Alice deposits `amount` into a new subaccount, and the trade door charges all of it as
    ///      commission paid to `recipient`.
    function _earnCommission(address recipient, uint256 amount) internal {
        _deposit(amount);
        bytes32 sub = _openSub(MarginMode.CROSS);
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](1);
        shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: 1e18});
        vm.startPrank(tradeExecutor);
        am.moveFor(alice.mainOf(), sub, amount);
        am.chargeCommission(sub, amount, shares);
        vm.stopPrank();
    }

    /// @dev `master` requests a withdrawal of `amount` from its main, signed with `pk`; returns
    ///      the request id.
    function _requestWithdrawalAs(uint256 pk, address master, uint256 amount) internal returns (bytes32 id) {
        AccountIntent memory o = _intentBy(master, AccountOpKind.WITHDRAW);
        o.account = master.mainOf();
        o.amount = amount;
        id = _digest(o);
        _exec(_signAs(pk, o), NO_PERMIT);
    }
}
