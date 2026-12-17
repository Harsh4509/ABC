// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ITradeExecutor, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "./FullStackTestBase.sol";

/// @notice Shared base for the trade door tests: FullStackTestBase plus the delegation fixtures and
///         the door's Unauthorized error.
abstract contract TradeExecutorTestBase is FullStackTestBase {
    /// @dev Alice grants or removes the delegate on `scope`, through the account-door role.
    function _grant(bytes32 scope, bool allowed) internal {
        vm.prank(accountExecutor);
        am.setDelegateFor(scope, vm.addr(DELEGATE_PK), allowed, 0);
    }

    function _delegateIntent(bytes32 account, int256 sizeDelta, int256 collateral)
        internal
        returns (TradeIntent memory o)
    {
        o = _intentAs({account: account, sizeDelta: sizeDelta, collateral: collateral});
        o.signer = vm.addr(DELEGATE_PK);
    }

    /// @dev The Unauthorized revert the door raises when `who` has no authority over `account`.
    function _unauthorized(address who, bytes32 account) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ITradeExecutor.Unauthorized.selector, who, account);
    }
}
