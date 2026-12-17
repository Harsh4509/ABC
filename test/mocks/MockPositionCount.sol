// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/// @notice PositionManager stand-in for the AccountManager suite: only the live-position count the
///         ledger consults on subaccount close.
contract MockPositionCount {
    mapping(bytes32 => uint256) internal _count;

    function setCount(bytes32 account, uint256 n) external {
        _count[account] = n;
    }

    function countOf(bytes32 account) external view returns (uint256) {
        return _count[account];
    }
}
