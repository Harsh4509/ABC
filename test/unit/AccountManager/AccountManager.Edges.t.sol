// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vm} from "forge-std/Test.sol";

import {AccountManager} from "src/AccountManager.sol";
import {IAccountManager, SubStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";

/// @notice AccountManager edges the main suites leave open: gates that compare a caller with one
///         stored address are checked from both sides of it, a zero move leaves no trace, the
///         LP can be unset without leaving a zero-address account behind, and only a 6-decimals
///         collateral token is accepted.
contract AccountManagerEdgesTest is FullStackTestBase {
    using AccountLib for address;

    address internal constant LOW = address(0x1000);
    address internal constant HIGH = address(type(uint160).max);

    /* ------------------------- deposit opening ------------------------- */

    /// @dev A first deposit opens a main only when the master pays; a payer on either side of the
    ///      master's address is refused.
    function test_deposit_whenMainUnopenedAndPayerIsNotTheMaster_shouldRevertOnBothSides() public {
        address master = address(0x8000000000000000000000000000000000000000);
        address[2] memory payers = [LOW, HIGH];
        for (uint256 i; i < 2; ++i) {
            token.mint(payers[i], 1e6);
            vm.prank(payers[i]);
            token.approve(address(am), 1e6);
            vm.prank(accountExecutor);
            vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, master, uint96(0)));
            am.depositWithOptionalPermit(payers[i], master.mainOf(), 1e6, "");
        }
        assertEq(uint8(am.subStatusOf(master.mainOf())), uint8(SubStatus.NONE));
    }

    /* ---------------------------- delegation ---------------------------- */

    /// @dev Only the LP's own master is refused a delegation; masters on either side of the LP's
    ///      address delegate normally.
    function test_setDelegate_whenMasterIsNotTheLP_shouldGrantOnBothSidesOfTheLPAddress() public {
        address[2] memory lps = [LOW, HIGH];
        for (uint256 i; i < 2; ++i) {
            am.setLP(lps[i]);
            address who = address(uint160(0xDE1E) + uint160(i));
            vm.prank(accountExecutor);
            am.setDelegateFor(MAIN, who, true, 0);
            assertEq(am.delegationExpiry(MAIN, who), type(uint64).max);
            vm.prank(accountExecutor);
            vm.expectRevert(IAccountManager.CannotDelegateSpecialAccount.selector);
            am.setDelegateFor(lps[i].mainOf(), who, true, 0);
        }
    }

    /* ------------------------------ moves ------------------------------- */

    /// @dev A zero profit is booked as no transfer at all: no LedgerTransfer event, no balance change.
    function test_applyProfit_whenZero_shouldEmitNoTransfer() public {
        int256 before = am.balanceOf(SUB);
        vm.recordLogs();
        vm.prank(address(tradeExecutor));
        am.applyProfit(SUB, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(_emitted(logs, IAccountManager.LedgerTransfer.selector), "a zero transfer was emitted");
        assertEq(am.balanceOf(SUB), before);
    }

    /* -------------------------- special account ------------------------- */

    /// @dev Unsetting an empty LP leaves no account open for the zero address.
    function test_setLP_whenUnsettingAnEmptyLP_shouldNotOpenAZeroAddressMain() public {
        address emptyLp = makeAddr("emptyLp");
        AccountManager clean = _freshManager();
        clean.setLP(emptyLp);
        clean.setLP(address(0));
        assertEq(clean.lp(), address(0));
        assertEq(uint8(clean.subStatusOf(address(0).mainOf())), uint8(SubStatus.NONE));
        assertEq(clean.nextSubId(address(0)), 0);
    }

    /* --------------------------- initializer ---------------------------- */

    /// @dev Only a token with exactly ScaleLib.DECIMALS decimals is accepted; fewer and more are refused.
    function test_initialize_whenDecimalsAreNotSix_shouldRevertOnBothSides() public {
        uint8[4] memory bad = [uint8(0), 2, 8, 18];
        for (uint256 i; i < bad.length; ++i) {
            MockERC20 t = new MockERC20(bad[i]);
            address impl = address(new AccountManager());
            vm.expectRevert(abi.encodeWithSelector(IAccountManager.UnsupportedDecimals.selector, bad[i]));
            new ERC1967Proxy(impl, abi.encodeCall(AccountManager.initialize, (address(this), address(t))));
        }
    }

    function _freshManager() internal returns (AccountManager m) {
        m = AccountManager(
            address(
                new ERC1967Proxy(
                    address(new AccountManager()),
                    abi.encodeCall(AccountManager.initialize, (address(this), address(token)))
                )
            )
        );
    }
}
