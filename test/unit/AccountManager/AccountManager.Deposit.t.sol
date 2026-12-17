// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

contract AccountManagerDepositTest is AccountManagerTestBase {
    using AccountLib for address;

    function testFuzz_DepositWithOptionalPermitLazilyOpensMainAndAccountsForTokens(uint128 rawAmount) public {
        uint256 amount = bound(uint256(rawAmount), 1, _tokens(1_000_000));
        bytes32 main = alice.mainOf();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(alice, amount, deadline);

        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(main);
        vm.expectEmit(true, false, false, true, address(manager));
        emit SubaccountOpened(_firstSub(alice));
        vm.expectEmit(true, true, false, true, address(manager));
        emit Deposit(main, alice, amount);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), amount, abi.encode(deadline, v, r, s));

        assertEq(uint8(manager.subStatusOf(main)), uint8(SubStatus.OPEN));
        assertEq(uint8(manager.subStatusOf(_firstSub(alice))), uint8(SubStatus.OPEN));
        assertEq(manager.nextSubId(alice), 2);
        assertEq(manager.balanceOf(main), int256(amount));
        assertEq(manager.mainBalanceOf(alice), int256(amount));
        assertEq(token.balanceOf(address(manager)), amount);
        _assertLedgerAndEscrow(amount);
    }

    function test_DepositRejectsZeroAmountAndOpensNothing() public {
        vm.expectRevert(IAccountManager.ZeroAmount.selector);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), 0, "");

        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.NONE));
        assertEq(uint8(manager.subStatusOf(_firstSub(alice))), uint8(SubStatus.NONE));
        assertEq(manager.nextSubId(alice), 0);
    }

    function test_RepeatedDepositDoesNotChangeLifecycleCounters() public {
        _deposit(alice, 5);
        _deposit(alice, 6);
        assertEq(manager.nextSubId(alice), 2); // the first sub, opened once with the main
        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.OPEN));
        assertEq(manager.balanceOf(alice.mainOf()), 11);
        _assertLedgerAndEscrow(11);
    }

    function test_DepositWithOptionalPermitRequiresAccountExecutor() public {
        (uint8 v, bytes32 r, bytes32 s) = _permit(alice, 5, vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(alice);
        manager.depositWithOptionalPermit(
            alice, alice.mainOf(), 5, abi.encode(vm.getBlockTimestamp() + 1 hours, v, r, s)
        );

        vm.expectRevert(IAccountManager.NotAccountExecutor.selector);
        vm.prank(tradeExecutor);
        manager.depositWithOptionalPermit(
            alice, alice.mainOf(), 5, abi.encode(vm.getBlockTimestamp() + 1 hours, v, r, s)
        );
    }

    function test_DepositWithOptionalPermitSurvivesFrontRunPermit() public {
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(alice, 9, deadline);
        // a third party consumes the permit first: the allowance is set, the nonce is burned
        vm.prank(bob);
        token.permit(alice, address(manager), 9, deadline, v, r, s);

        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), 9, abi.encode(deadline, v, r, s));
        assertEq(manager.balanceOf(alice.mainOf()), 9);
        _assertLedgerAndEscrow(9);
    }

    function test_DepositWithOptionalPermitRevertsWithoutValidPermitOrAllowance() public {
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        // signed by bob for alice's tokens: the permit is invalid and alice granted no allowance
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, alice, address(manager), 5, token.nonces(alice), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pkOf[bob], digest);

        vm.expectRevert();
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), 5, abi.encode(deadline, v, r, s));
        assertEq(manager.balanceOf(alice.mainOf()), 0);
    }

    function test_DepositWithOptionalPermitUsesAllowanceWhenPermitEmpty() public {
        vm.prank(alice);
        token.approve(address(manager), 7);

        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), 7, "");
        assertEq(manager.balanceOf(alice.mainOf()), 7);
        _assertLedgerAndEscrow(7);
    }

    function test_DepositWithOptionalPermitRevertsOnMalformedPermit() public {
        vm.prank(alice);
        token.approve(address(manager), 7);

        vm.expectRevert();
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, alice.mainOf(), 7, hex"1234");
        assertEq(manager.balanceOf(alice.mainOf()), 0);
    }

    function test_PauseBlocksDepositsButNotLPTopups() public {
        vm.prank(riskAdmin);
        manager.setDepositsPaused(true);

        (uint8 v, bytes32 r, bytes32 s) = _permit(alice, 1, vm.getBlockTimestamp() + 1 hours);
        vm.expectRevert(IAccountManager.DepositsPaused.selector);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(
            alice, alice.mainOf(), 1, abi.encode(vm.getBlockTimestamp() + 1 hours, v, r, s)
        );

        _depositLP(9);
        assertEq(manager.balanceOf(lp.mainOf()), 9);
        _assertLedgerAndEscrow(9);
    }

    function test_DepositWithOptionalPermitAcceptsAnErc1271WalletOwner() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob);
        token.mint(address(wallet), 50);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, address(wallet), address(manager), 50, token.nonces(address(wallet)), deadline)
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pkOf[bob], keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash)));

        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(address(wallet), address(wallet).mainOf(), 50, abi.encode(deadline, v, r, s));
        assertEq(manager.balanceOf(address(wallet).mainOf()), 50);
        assertEq(token.balanceOf(address(wallet)), 0);
        _assertLedgerAndEscrow(50);
    }

    function test_DepositFromAThirdPartyPayerCreditsTheMastersMain() public {
        _deposit(alice, 5);
        uint256 bobBefore = token.balanceOf(bob);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(bob, 8, deadline);

        vm.expectEmit(true, true, false, true, address(manager));
        emit Deposit(alice.mainOf(), bob, 8);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(bob, alice.mainOf(), 8, abi.encode(deadline, v, r, s));

        assertEq(manager.balanceOf(alice.mainOf()), 13);
        assertEq(token.balanceOf(bob), bobBefore - 8);
        assertEq(uint8(manager.subStatusOf(bob.mainOf())), uint8(SubStatus.NONE));
        _assertLedgerAndEscrow(13);
    }

    function test_DepositFromAThirdPartyPayerCannotOpenAMain() public {
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(bob, 5, deadline);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, alice, 0));
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(bob, alice.mainOf(), 5, abi.encode(deadline, v, r, s));
        assertEq(uint8(manager.subStatusOf(alice.mainOf())), uint8(SubStatus.NONE));
    }

    function test_DepositIntoASubaccountReverts() public {
        _deposit(alice, 5);
        bytes32 sub = alice.toAccount(_openSub(alice));
        vm.prank(alice);
        token.approve(address(manager), 5);

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.NotMainAccount.selector, sub));
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, sub, 5, "");
    }

    function test_DepositIntoTheLPAccountReverts() public {
        vm.prank(alice);
        token.approve(address(manager), 10);

        vm.expectRevert(IAccountManager.CannotDepositToSpecialAccount.selector);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(alice, lp.mainOf(), 5, "");
    }

    function test_DepositFromLPIsLPOnlyAndAccountsForTokens() public {
        vm.expectEmit(true, true, false, true, address(manager));
        emit Deposit(lp.mainOf(), lp, 12);
        _depositLP(12);
        assertEq(manager.balanceOf(lp.mainOf()), 12);
        _assertLedgerAndEscrow(12);

        vm.expectRevert(IAccountManager.NotLP.selector);
        vm.prank(alice);
        manager.depositFromLP(1);
    }
}
