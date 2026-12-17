// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountIntent, AccountOpKind} from "src/interfaces/IAccountExecutor.sol";
import {Authority} from "src/interfaces/IAccountManager.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {INonceLanes, NonceCancel} from "src/interfaces/INonceLanes.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

import {AccountExecutorTestBase} from "../../base/AccountExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice AccountExecutor nonce lanes: in-order execution, invalidation and keeper cancels.
contract AccountExecutorNonceLanesTest is AccountExecutorTestBase {
    using AccountLib for address;
    using AccountLib for bytes32;
    using NonceLib for uint256;

    function test_Lane_RevertWhen_SeqAheadOfLane() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.nonce = NonceLib.pack(7, 1);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, 0));
        _exec(o);
        assertEq(accountExecutor.nextSeq(alice, 7), 0);
    }

    function testFuzz_Lane_OnlyTheNextSeqExecutes(uint64 seq) public {
        seq = uint64(bound(seq, 1, type(uint64).max));
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.nonce = NonceLib.pack(7, seq);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, o.nonce, 0));
        _exec(o);
    }

    function test_Lane_ExecutesInOrderAndAdvancesOnlyThatLane() public {
        _deposit(100e6);
        AccountIntent memory first = _intent(AccountOpKind.WITHDRAW);
        first.amount = 10e6;
        first.nonce = NonceLib.pack(7, 0);
        AccountIntent memory second = _intent(AccountOpKind.WITHDRAW);
        second.amount = 20e6;
        second.nonce = NonceLib.pack(7, 1);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, second.nonce, 0));
        _exec(second);

        _exec(first);
        _exec(second);
        assertEq(accountExecutor.nextSeq(alice, 7), 2);
        assertEq(accountExecutor.nextSeq(alice, 8), 0, "other lanes untouched");
        assertEq(am.pendingWithdrawals(), 30e6);
    }

    /// @dev The reason account intents are sequenced: with unordered nonces a keeper could run a
    ///      signed revoke before the grant it revokes and leave the delegate live.
    function test_Lane_DelegateRevokeCannotRunBeforeItsGrant() public {
        AccountIntent memory grant = _intent(AccountOpKind.SET_DELEGATE);
        grant.delegate = dave;
        grant.allowed = true;
        grant.nonce = NonceLib.pack(7, 0);
        AccountIntent memory revoke = _intent(AccountOpKind.SET_DELEGATE);
        revoke.delegate = dave;
        revoke.nonce = NonceLib.pack(7, 1);

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, revoke.nonce, 0));
        _exec(revoke);

        _exec(grant);
        _exec(revoke);
        assertEq(uint8(am.authorityOf(alice.mainOf(), dave)), uint8(Authority.NONE));

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, grant.nonce, 2));
        _exec(grant);
    }

    function test_InvalidateLane_CancelsASignedWithdrawalAtOnce() public {
        _deposit(100e6);
        AccountIntent memory o = _intent(AccountOpKind.WITHDRAW);
        o.amount = 40e6;
        uint192 lane = o.nonce.getLane();

        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit INonceLanes.LaneInvalidated(alice, lane, uint64(vm.getBlockTimestamp()));
        vm.prank(alice);
        accountExecutor.invalidateLane(lane);

        LaneState memory l = accountExecutor.laneOf(alice, lane);
        assertEq(l.next, 0);
        assertEq(l.invalidFrom, vm.getBlockTimestamp());

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(o);
        assertEq(am.balanceOf(alice.mainOf()), 100e6);
        assertEq(am.pendingWithdrawals(), 0);
    }

    function test_InvalidateLane_KillsEverySeqForGood() public {
        uint192 lane = 7;
        vm.prank(alice);
        accountExecutor.invalidateLane(lane);

        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.nonce = NonceLib.pack(lane, 0);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(o);
        o.nonce = NonceLib.pack(lane, 1);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(o);
    }

    function test_InvalidateLane_RevertWhen_AlreadyInvalidated() public {
        vm.prank(alice);
        accountExecutor.invalidateLane(7);
        uint64 invalidFrom = accountExecutor.laneOf(alice, 7).invalidFrom;

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneAlreadyInvalidated.selector, 7));
        accountExecutor.invalidateLane(7);
        assertEq(accountExecutor.laneOf(alice, 7).invalidFrom, invalidFrom);
    }

    function test_InvalidateLane_WorksWhileTheDoorIsHalted() public {
        vm.prank(securityAdmin);
        accountExecutor.halt();
        vm.prank(alice);
        accountExecutor.invalidateLane(7);
        assertEq(accountExecutor.laneOf(alice, 7).invalidFrom, vm.getBlockTimestamp());
    }

    function test_InvalidateLane_CancelsOnlyTheCallersLane() public {
        _setDelegate(alice.mainOf(), dave, true);
        uint192 lane = 7;
        vm.prank(dave);
        accountExecutor.invalidateLane(lane);

        AccountIntent memory byDave = _intentBy(dave, AccountOpKind.OPEN_SUB);
        byDave.nonce = NonceLib.pack(lane, 0);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, lane));
        _exec(_signAs(davePk, byDave), NO_PERMIT);

        AccountIntent memory byAlice = _intent(AccountOpKind.OPEN_SUB);
        byAlice.nonce = NonceLib.pack(lane, 0);
        _exec(byAlice);
        assertEq(accountExecutor.nextSeq(alice, lane), 1);
    }

    function test_InvalidateLane_AnErc1271SignerCancelsItsOwnLane() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(bob);
        _setDelegate(alice.mainOf(), address(wallet), true);
        AccountIntent memory o = _intentBy(address(wallet), AccountOpKind.OPEN_SUB);

        vm.prank(address(wallet));
        accountExecutor.invalidateLane(o.nonce.getLane());

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, o.nonce.getLane()));
        _exec(_signAs(bobPk, o), NO_PERMIT);
    }

    function test_KeeperCancel_RevertWhen_NotKeeper() public {
        NonceCancel[] memory cancels = new NonceCancel[](1);
        cancels[0] = NonceCancel(alice, NonceLib.pack(7, 0));
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        accountExecutor.keeperCancelNonces(cancels);
    }

    function test_KeeperCancel_RevertWhen_Halted() public {
        vm.prank(securityAdmin);
        accountExecutor.halt();
        NonceCancel[] memory cancels = new NonceCancel[](1);
        cancels[0] = NonceCancel(alice, NonceLib.pack(7, 0));
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        accountExecutor.keeperCancelNonces(cancels);
    }

    function test_KeeperCancel_CancelsThroughTheSeqAndKeepsTheLaneLive() public {
        AccountIntent memory canceled = _intent(AccountOpKind.OPEN_SUB);
        canceled.nonce = NonceLib.pack(7, 1);

        vm.expectEmit(true, true, true, true, address(accountExecutor));
        emit INonceLanes.NoncesCanceled(alice, 7, 1);
        _keeperCancel(alice, canceled.nonce);
        assertEq(accountExecutor.nextSeq(alice, 7), 2, "seqs 0 and 1 are spent");

        vm.expectRevert(abi.encodeWithSelector(INonceLanes.NonceOutOfSequence.selector, canceled.nonce, 2));
        _exec(canceled);

        AccountIntent memory later = _intent(AccountOpKind.OPEN_SUB);
        later.nonce = NonceLib.pack(7, 2);
        _exec(later);
        assertEq(accountExecutor.nextSeq(alice, 7), 3);
    }

    function test_KeeperCancel_SkipsSpentNoncesAndCanceledLanesWithoutEmitting() public {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        _exec(o);
        vm.prank(alice);
        accountExecutor.invalidateLane(8);

        NonceCancel[] memory cancels = new NonceCancel[](3);
        cancels[0] = NonceCancel(alice, o.nonce); // executed
        cancels[1] = NonceCancel(alice, NonceLib.pack(8, 0)); // canceled lane
        cancels[2] = NonceCancel(alice, o.nonce); // a repeat
        vm.recordLogs();
        vm.prank(keeper);
        accountExecutor.keeperCancelNonces(cancels);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(accountExecutor.nextSeq(alice, o.nonce.getLane()), 1);
        assertEq(accountExecutor.nextSeq(alice, 8), 0);
    }

    function test_KeeperCancel_CancelsEachSignersLaneIndependently() public {
        NonceCancel[] memory cancels = new NonceCancel[](2);
        cancels[0] = NonceCancel(alice, NonceLib.pack(7, 0));
        cancels[1] = NonceCancel(bob, NonceLib.pack(7, 4));
        vm.prank(keeper);
        accountExecutor.keeperCancelNonces(cancels);
        assertEq(accountExecutor.nextSeq(alice, 7), 1);
        assertEq(accountExecutor.nextSeq(bob, 7), 5);
        assertEq(accountExecutor.nextSeq(dave, 7), 0);
    }

    function test_KeeperCancel_TheLastSeqClosesTheLane() public {
        _keeperCancel(alice, NonceLib.pack(7, type(uint64).max));
        assertEq(accountExecutor.laneOf(alice, 7).invalidFrom, vm.getBlockTimestamp());

        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.nonce = NonceLib.pack(7, type(uint64).max);
        vm.expectRevert(abi.encodeWithSelector(INonceLanes.LaneInvalid.selector, 7));
        _exec(o);
    }

    function _keeperCancel(address signer, uint256 n) internal {
        NonceCancel[] memory cancels = new NonceCancel[](1);
        cancels[0] = NonceCancel(signer, n);
        vm.prank(keeper);
        accountExecutor.keeperCancelNonces(cancels);
    }
}
