// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarginMode} from "../interfaces/IAccountManager.sol";

/**
 * @title AccountLib
 * @notice Reversible packing of (master, subId) into one bytes32 account id, with the account
 *         kind encoded in the subId: account = master(160) | subId(96), subId = kind(8) | counter(88).
 *         Main is subId 0: its kind byte reads as CROSS but is never consulted. Main is identified by
 *         isMain, holds free funds only and never trades. Allocated counters start at 1, never reused;
 *         counter 1 is the CROSS subaccount opened together with the main.
 */
library AccountLib {
    uint96 internal constant MAIN_SUBID = 0;
    uint256 internal constant KIND_SHIFT = 88;
    uint256 internal constant COUNTER_MASK = (1 << KIND_SHIFT) - 1;

    /// @notice Thrown when a subId is built from counter 0, which is reserved.
    error ZeroCounter();

    /**
     * @notice Packs a master and a subId into an account id.
     * @param master The master address.
     * @param subId The subaccount id; 0 for the main account.
     * @return The account id: master(160) | subId(96).
     */
    function toAccount(address master, uint96 subId) internal pure returns (bytes32) {
        return bytes32((uint256(uint160(master)) << 96) | uint256(subId));
    }

    /**
     * @notice Builds a subId from a margin mode and a counter. Reverts ZeroCounter on counter 0.
     * @param mode The margin mode, stored in the kind byte.
     * @param counter The allocation counter, from 1.
     * @return The subId: kind(8) | counter(88).
     */
    function toSubId(MarginMode mode, uint88 counter) internal pure returns (uint96) {
        if (counter == 0) revert ZeroCounter();
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint96((uint256(uint8(mode)) << KIND_SHIFT) | uint256(counter));
    }

    /**
     * @notice The master address of an account id.
     * @param account The account id.
     * @return The master: the high 160 bits.
     */
    function getMaster(bytes32 account) internal pure returns (address) {
        return address(uint160(uint256(account) >> 96));
    }

    /**
     * @notice The subId of an account id.
     * @param account The account id.
     * @return The subId: the low 96 bits.
     */
    function getSubId(bytes32 account) internal pure returns (uint96) {
        return uint96(uint256(account));
    }

    /**
     * @dev The kind byte of the subId; reverts on a reserved value, which only a forged id carries
     * @param account The account id.
     * @return The margin mode.
     */
    function getMode(bytes32 account) internal pure returns (MarginMode) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return MarginMode(uint8(uint256(account) >> KIND_SHIFT));
    }

    /**
     * @notice The allocation counter of an account id.
     * @param account The account id.
     * @return The counter: the low 88 bits.
     */
    function getCounter(bytes32 account) internal pure returns (uint88) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint88(uint256(account) & COUNTER_MASK);
    }

    /**
     * @notice Whether an account id is a main account.
     * @param account The account id.
     * @return True if the subId is 0.
     */
    function isMain(bytes32 account) internal pure returns (bool) {
        return getSubId(account) == MAIN_SUBID;
    }

    /**
     * @notice The main account id of a master.
     * @param master The master address.
     * @return The account id with subId 0.
     */
    function mainOf(address master) internal pure returns (bytes32) {
        return toAccount(master, MAIN_SUBID);
    }

    /**
     * @dev The main account of the account's master
     * @param account The account id.
     * @return The main account id of the same master.
     */
    function getMain(bytes32 account) internal pure returns (bytes32) {
        return mainOf(getMaster(account));
    }
}
