// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Test.sol";

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";

/// @notice ExecutorBase settlement edge: a fill whose cash nets to exactly zero books nothing,
///         neither a zero profit nor a zero loss.
contract ExecutorBaseEdgesTest is FullStackTestBase {
    function test_settleNet_whenAFillNetsToZero_shouldBookNoProfitAndNoLoss() public {
        _fund(alice, 20_000e6);
        _fundSub(20_000e6);
        int256 before = am.balanceOf(SUB);

        vm.recordLogs();
        _exec(_signAs(TRADER_PK, _intent(1e18)), _bundle({mark: MARK, exec: MARK}), 1e18); // opens at mark
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_positionSize(), 1e18);
        assertFalse(_pnlTransferred(logs), "a zero profit or loss was booked");
        assertEq(am.balanceOf(SUB), before);
    }

    function _pnlTransferred(Vm.Log[] memory logs) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].topics.length == 4 && logs[i].topics[0] == IAccountManager.LedgerTransfer.selector
                    && logs[i].topics[3] == bytes32(uint256(TransferKind.PNL))
            ) return true;
        }
        return false;
    }
}
