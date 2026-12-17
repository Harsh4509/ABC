// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind, IAccountExecutor, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {SubStatus} from "src/interfaces/IAccountManager.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {INonceLanes} from "src/interfaces/INonceLanes.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {BundleLib} from "../../helpers/BundleLib.sol";

/// @notice AccountExecutor intent authentication: keeper, halt, signature, nonce, expiry and door.
contract AccountExecutorAuthTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;
    using NonceLib for uint256;

    function test_RevertWhen_NotKeeper() public {
        SignedAccountIntent memory si = _signAs(alicePk, _intent(AccountOpKind.OPEN_SUB));
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        vm.prank(alice);
        accountExecutor.executeAccountIntent(si, NO_PERMIT);
    }

    function test_RevertWhen_Halted() public {
        SignedAccountIntent memory si = _signAs(alicePk, _intent(AccountOpKind.OPEN_SUB));
        vm.prank(securityAdmin);
        accountExecutor.halt();
        vm.expectRevert(IKeeperBase.Halted.selector);
        _exec(si, NO_PERMIT);

        vm.prank(securityAdmin);
        accountExecutor.unhalt();
        _exec(si, NO_PERMIT);
        assertEq(uint8(am.subStatusOf(alice.toAccount(1))), uint8(SubStatus.OPEN));
    }

    function test_RevertWhen_SignatureIsNotTheSigners() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        vm.expectRevert(IAccountExecutor.BadIntentSignature.selector);
        _exec(_signAs(bobPk, o), NO_PERMIT);

        SignedAccountIntent memory si = _signAs(alicePk, o);
        si.sig = hex"deadbeef";
        vm.expectRevert(IAccountExecutor.BadIntentSignature.selector);
        _exec(si, NO_PERMIT);
    }

    function test_RevertWhen_NonceReplayed() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        _exec(o);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, 1));
        _exec(o);
    }

    function test_RevertWhen_Expired() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.validUntil = uint64(vm.getBlockTimestamp() + 10);
        vm.warp(vm.getBlockTimestamp() + 11);
        vm.expectRevert(abi.encodeWithSelector(IAccountExecutor.Expired.selector, o.validUntil));
        _exec(o);

        vm.warp(vm.getBlockTimestamp() - 1); // exactly at validUntil is still valid
        _exec(o);
    }

    function test_ValidUntil_InTheFutureExecutes() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.validUntil = uint64(vm.getBlockTimestamp() + 1 days);
        _exec(o);
        assertEq(accountExecutor.nextSeq(alice, o.nonce.getLane()), 1);
    }

    function test_RevertWhen_SignedForAnotherDoor() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        SignedAccountIntent memory si = _signAs(alicePk, o);
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", BundleLib.domainSeparator("OstiumTrade", address(accountExecutor), block.chainid), _hash(o)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, digest);
        si.sig = abi.encodePacked(r, s, v);
        vm.expectRevert(IAccountExecutor.BadIntentSignature.selector);
        _exec(si, NO_PERMIT);
    }
}
