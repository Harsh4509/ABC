// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind, IAccountExecutor} from "src/interfaces/IAccountExecutor.sol";
import {MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice AccountExecutor with ERC-1271 smart-wallet masters.
contract AccountExecutorSmartWalletTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;

    function test_SmartWallet_OpensSubAndDepositsWithErc1271Permit() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob); // bob's key controls the wallet
        token.mint(address(wallet), 1000e6);

        AccountIntent memory open = _intent(AccountOpKind.OPEN_SUB);
        open.signer = address(wallet);
        open.account = address(wallet).mainOf();
        _exec(_signAs(bobPk, open), NO_PERMIT);
        bytes32 sub = address(wallet).toAccount(AccountLib.toSubId(MarginMode.CROSS, 1));
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));

        // the token permit is the wallet's too: signed by its owner, validated by the token via 1271
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, address(wallet), address(am), 400e6, token.nonces(address(wallet)), deadline)
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(bobPk, keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash)));
        bytes memory permit = abi.encode(deadline, v, r, s);

        AccountIntent memory dep = _intent(AccountOpKind.DEPOSIT);
        dep.signer = address(wallet);
        dep.account = address(wallet).mainOf();
        dep.amount = 400e6;
        _exec(_signAs(bobPk, dep), permit);
        assertEq(am.balanceOf(address(wallet).mainOf()), 400e6);
        assertEq(token.balanceOf(address(wallet)), 600e6);
    }

    function test_SmartWallet_RejectsIntentsNotSignedByItsOwner() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob);
        AccountIntent memory open = _intent(AccountOpKind.OPEN_SUB);
        open.signer = address(wallet);
        open.account = address(wallet).mainOf();
        vm.expectRevert(IAccountExecutor.BadIntentSignature.selector);
        _exec(_signAs(alicePk, open), NO_PERMIT);
    }
}
