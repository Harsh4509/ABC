// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {MarginMode} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

contract AccountLibHarness {
    function toAccount(address master, uint96 subId) external pure returns (bytes32) {
        return AccountLib.toAccount(master, subId);
    }

    function getMaster(bytes32 account) external pure returns (address) {
        return AccountLib.getMaster(account);
    }

    function getSubId(bytes32 account) external pure returns (uint96) {
        return AccountLib.getSubId(account);
    }

    function isMain(bytes32 account) external pure returns (bool) {
        return AccountLib.isMain(account);
    }

    function mainOf(address master) external pure returns (bytes32) {
        return AccountLib.mainOf(master);
    }

    function getMain(bytes32 account) external pure returns (bytes32) {
        return AccountLib.getMain(account);
    }

    function toSubId(MarginMode mode, uint88 counter) external pure returns (uint96) {
        return AccountLib.toSubId(mode, counter);
    }

    function getMode(bytes32 account) external pure returns (MarginMode) {
        return AccountLib.getMode(account);
    }

    function getCounter(bytes32 account) external pure returns (uint88) {
        return AccountLib.getCounter(account);
    }
}

contract AccountLibTest is Test {
    AccountLibHarness internal harness;

    function setUp() public {
        harness = new AccountLibHarness();
    }

    function testFuzz_ToAccountMatchesDocumentedBitLayout(address master, uint96 subId) public view {
        bytes32 expected = bytes32((uint256(uint160(master)) << 96) | uint256(subId));
        assertEq(harness.toAccount(master, subId), expected);
    }

    function testFuzz_PackAndUnpackRoundTrip(address master, uint96 subId) public view {
        bytes32 account = harness.toAccount(master, subId);
        assertEq(harness.getMaster(account), master);
        assertEq(harness.getSubId(account), subId);
    }

    function testFuzz_MainOfUsesZeroSubId(address master) public view {
        bytes32 main = harness.mainOf(master);
        assertEq(main, harness.toAccount(master, 0));
        assertEq(harness.getMaster(main), master);
        assertEq(harness.getSubId(main), 0);
        assertTrue(harness.isMain(main));
    }

    function testFuzz_IsMainIsEquivalentToZeroSubId(address master, uint96 subId) public view {
        assertEq(harness.isMain(harness.toAccount(master, subId)), subId == 0);
    }

    function test_BoundaryValuesDoNotOverlap() public view {
        address master = address(type(uint160).max);
        uint96 subId = type(uint96).max;
        bytes32 account = harness.toAccount(master, subId);
        assertEq(account, bytes32(type(uint256).max));
        assertEq(harness.getMaster(account), master);
        assertEq(harness.getSubId(account), subId);
    }

    // ── kind byte: subId = kind(8) << 88 | counter(88) ──

    function testFuzz_SubIdEncodesKindAndCounterReversibly(address master, uint88 counter, bool isolated) public view {
        counter = uint88(bound(counter, 1, type(uint88).max));
        MarginMode mode = isolated ? MarginMode.ISOLATED : MarginMode.CROSS;
        uint96 subId = harness.toSubId(mode, counter);
        bytes32 account = harness.toAccount(master, subId);
        assertEq(uint8(harness.getMode(account)), uint8(mode));
        assertEq(harness.getCounter(account), counter);
        assertEq(harness.getSubId(account), subId);
        assertEq(harness.getMaster(account), master);
        assertEq(uint256(subId) >> 88, isolated ? 1 : 0, "kind byte");
        assertEq(uint256(subId) & ((1 << 88) - 1), counter, "counter bits");
    }

    function testFuzz_GetMainResolvesTheMastersMain(address master, uint88 counter, bool isolated) public view {
        counter = uint88(bound(counter, 1, type(uint88).max));
        MarginMode mode = isolated ? MarginMode.ISOLATED : MarginMode.CROSS;
        bytes32 sub = harness.toAccount(master, harness.toSubId(mode, counter));
        assertEq(harness.getMain(sub), harness.mainOf(master));
        assertEq(harness.getMain(harness.mainOf(master)), harness.mainOf(master));
    }

    function test_MainDecodesAsCrossWithCounterZero() public view {
        bytes32 main = harness.mainOf(address(0xABCD));
        assertTrue(harness.isMain(main));
        assertEq(uint8(harness.getMode(main)), uint8(MarginMode.CROSS));
        assertEq(harness.getCounter(main), 0);
    }

    function test_RevertWhen_SubIdCounterZero() public {
        vm.expectRevert(AccountLib.ZeroCounter.selector);
        harness.toSubId(MarginMode.CROSS, 0);
        vm.expectRevert(AccountLib.ZeroCounter.selector);
        harness.toSubId(MarginMode.ISOLATED, 0);
    }

    function test_ReservedKindByteReverts() public {
        bytes32 forged = bytes32((uint256(uint160(address(0xABCD))) << 96) | (uint256(7) << 88) | 1);
        vm.expectRevert(); // enum conversion panic: only a forged id carries a reserved kind
        harness.getMode(forged);
    }
}
