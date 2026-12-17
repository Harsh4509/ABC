// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Test} from "forge-std/Test.sol";

import {MockERC20} from "../mocks/MockERC20.sol";
import {MockPositionCount} from "../mocks/MockPositionCount.sol";
import {AccountManager} from "src/AccountManager.sol";
import {IAccountManager, MarginMode, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

abstract contract AccountManagerTestBase is Test {
    using AccountLib for address;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    AccountManager internal manager;
    AccountManager internal implementation;
    MockERC20 internal token;
    MockPositionCount internal positions;

    address internal owner = makeAddr("owner");
    address internal riskAdmin = makeAddr("riskAdmin");
    address internal tradeExecutor = makeAddr("tradeExecutor");
    address internal accountExecutor = makeAddr("accountExecutor");
    address internal liquidationExecutor = makeAddr("liquidationExecutor");
    address internal lp = makeAddr("lp");
    // commission recipients, each with an open account: Ostium's treasury and a partner
    address internal treasury = makeAddr("treasury");
    address internal partner = makeAddr("partner");
    // masters sign permits, so they need keys
    address internal alice;
    address internal bob;
    mapping(address => uint256) internal pkOf;

    event Deposit(bytes32 indexed main, address indexed payer, uint256 amount);
    event WithdrawalRequested(bytes32 indexed id, bytes32 indexed main, uint256 amount);
    event WithdrawalPaid(bytes32 indexed id, address indexed master, uint256 amount);
    event LPWithdrawal(bytes32 indexed account, address indexed lp, uint256 amount);
    event LedgerTransfer(bytes32 indexed from, bytes32 indexed to, TransferKind indexed kind, uint256 amount);
    event SubaccountOpened(bytes32 indexed account);
    event SubaccountClosed(bytes32 indexed account);
    event DepositsPausedSet(bool paused);
    event CollateralTokenSet(address indexed collateralToken);
    event TradeExecutorSet(address indexed tradeExecutor);
    event AccountExecutorSet(address indexed accountExecutor);
    event LiquidationExecutorSet(address indexed liquidationExecutor);
    event LPSet(address indexed lp);
    event LPEquitySet(address indexed lpEquity);
    event PositionManagerSet(address indexed positionManager);
    event RiskAdminSet(address indexed riskAdmin);
    event DelegateSet(bytes32 indexed scope, address indexed delegate, uint64 expiresAt);

    function setUp() public virtual {
        (address aliceAddr, uint256 aliceKey) = makeAddrAndKey("alice");
        (address bobAddr, uint256 bobKey) = makeAddrAndKey("bob");
        alice = aliceAddr;
        bob = bobAddr;
        pkOf[aliceAddr] = aliceKey;
        pkOf[bobAddr] = bobKey;

        token = new MockERC20(ScaleLib.DECIMALS);
        positions = new MockPositionCount();
        implementation = new AccountManager();
        manager = AccountManager(
            address(
                new ERC1967Proxy(
                    address(implementation), abi.encodeCall(AccountManager.initialize, (owner, address(token)))
                )
            )
        );

        vm.startPrank(owner);
        manager.setRiskAdmin(riskAdmin);
        manager.setTradeExecutor(tradeExecutor);
        manager.setAccountExecutor(accountExecutor);
        manager.setLiquidationExecutor(liquidationExecutor);
        manager.setLP(lp);
        manager.setPositionManager(address(positions));
        vm.stopPrank();
        _openAccount(treasury);
        _openAccount(partner);

        token.mint(alice, _tokens(1_000_000));
        token.mint(bob, _tokens(1_000_000));
        token.mint(lp, _tokens(1_000_000));
        vm.prank(lp);
        token.approve(address(manager), type(uint256).max);
    }

    /// @dev Opens the master's account as its first subaccount intent would: main and first sub.
    function _openAccount(address master) internal {
        vm.prank(accountExecutor);
        manager.openSubaccountFor(master, MarginMode.CROSS);
    }

    /// @dev Whole tokens expressed in the token's own units
    function _tokens(uint256 whole) internal pure returns (uint256) {
        return whole * 10 ** ScaleLib.DECIMALS;
    }

    /// @dev EIP-2612 permit from `master` to the manager for `amount`, signed with the master's key
    function _permit(address master, uint256 amount, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, master, address(manager), amount, token.nonces(master), deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(pkOf[master], digest);
    }

    /// @dev Permit-funded deposit into `master`'s main, executed by the account executor.
    ///      Depositing nothing is a no-op.
    function _deposit(address master, uint256 amount) internal {
        if (amount == 0) return;
        (uint8 v, bytes32 r, bytes32 s) = _permit(master, amount, vm.getBlockTimestamp() + 1 hours);
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(
            master, master.mainOf(), amount, abi.encode(vm.getBlockTimestamp() + 1 hours, v, r, s)
        );
    }

    function _depositLP(uint256 amount) internal {
        vm.prank(lp);
        manager.depositFromLP(amount);
    }

    function _openSub(address master) internal returns (uint96 subId) {
        return _openSub(master, MarginMode.CROSS);
    }

    function _openSub(address master, MarginMode mode) internal returns (uint96 subId) {
        vm.prank(accountExecutor);
        subId = manager.openSubaccountFor(master, mode);
    }

    /// @dev Opens the master's main without funding it.
    function _openMain(address master) internal {
        _openSub(master);
    }

    /// @dev The CROSS subaccount opened together with the master's main
    function _firstSub(address master) internal pure returns (bytes32) {
        return AccountLib.toAccount(master, AccountLib.toSubId(MarginMode.CROSS, 1));
    }

    /// @dev Trade-executor allocation main -> sub, the only way collateral reaches a book
    function _allocate(address master, uint96 subId, uint256 amount) internal {
        vm.prank(tradeExecutor);
        manager.moveFor(master.mainOf(), master.toAccount(subId), amount);
    }

    /// @dev The whole commission to one recipient.
    function _sharesTo(address recipient) internal pure returns (IAccountManager.CommissionShare[] memory shares) {
        shares = new IAccountManager.CommissionShare[](1);
        shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: 1e18});
    }

    function _assertLedgerAndEscrow(uint256 expected) internal view {
        assertEq(manager.totalDeposits(), expected, "wrong total deposits");
        assertEq(token.balanceOf(address(manager)), expected, "escrow/token mismatch");
    }

    function _ownableError(address caller) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, caller);
    }
}
