// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Test} from "forge-std/Test.sol";

import {AccountExecutor} from "src/AccountExecutor.sol";
import {AccountManager} from "src/AccountManager.sol";
import {AccountIntent, AccountOpKind, IAccountExecutor, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {MarginMode} from "src/interfaces/IAccountManager.sol";
import {AccountIntentLib} from "src/libraries/AccountIntentLib.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {BundleLib} from "../helpers/BundleLib.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockPositionCount} from "../mocks/MockPositionCount.sol";

/// @notice Shared base for the account door against the REAL AccountManager: every price-free
///         user operation travels as a trader-signed intent executed by the keeper; the ledger
///         enforces its rules. Withdrawal payouts go through REAL OpenZeppelin TimelockControllers.
abstract contract AccountExecutorTestBase is Test {
    using AccountLib for address;
    using AccountLib for bytes32;
    using NonceLib for uint256;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    MockERC20 internal token;
    MockPositionCount internal positions;
    AccountManager internal am;
    AccountExecutor internal accountExecutor;

    // the approvers' Safe proposes, each rejecter cancels on its own, anyone executes
    TimelockController internal timelock;

    // overturns false rejections: the resolvers' Safe proposes and no rejecter can cancel
    TimelockController internal resolveTimelock;

    address internal owner = makeAddr("owner");
    address internal securityAdmin = makeAddr("securityAdmin");
    address internal tradeExecutor = makeAddr("tradeExecutor");
    address internal liquidationExecutor = makeAddr("liquidationExecutor");
    address internal lp = makeAddr("lp");
    address internal keeper = makeAddr("keeper");
    address internal approverSafe = makeAddr("approverSafe");
    address internal rejecter = makeAddr("rejecter");
    address internal partnerRejecter = makeAddr("partnerRejecter");
    address internal resolverSafe = makeAddr("resolverSafe");
    address internal timelockAdmin = makeAddr("timelockAdmin");

    uint256 internal constant WITHDRAWAL_DELAY = 10 minutes;
    uint256 internal constant RESOLVE_DELAY = 1 days;
    address internal alice;
    uint256 internal alicePk;
    address internal bob;
    uint256 internal bobPk;
    address internal dave; // alice's delegate
    uint256 internal davePk;

    // the last lane a fixture intent took
    uint192 internal lastLane;

    bytes internal NO_PERMIT;

    event AccountOpExecuted(
        uint64 indexed opSeq,
        bytes32 indexed account,
        address indexed signer,
        uint256 nonce,
        AccountOpKind kind,
        uint256 amount
    );

    function setUp() public virtual {
        (alice, alicePk) = makeAddrAndKey("alice");
        (bob, bobPk) = makeAddrAndKey("bob");
        (dave, davePk) = makeAddrAndKey("dave");
        token = new MockERC20(ScaleLib.DECIMALS);
        positions = new MockPositionCount();

        address proxyAdmin = makeAddr("proxyAdmin");
        am = AccountManager(
            deployProxy(
                address(new AccountManager()),
                proxyAdmin,
                abi.encodeCall(AccountManager.initialize, (owner, address(token)))
            )
        );
        accountExecutor = AccountExecutor(
            deployProxy(
                address(new AccountExecutor()),
                proxyAdmin,
                abi.encodeCall(AccountExecutor.initialize, (owner, address(am)))
            )
        );

        vm.startPrank(owner);
        am.setAccountExecutor(address(accountExecutor));
        am.setTradeExecutor(tradeExecutor);
        am.setLiquidationExecutor(liquidationExecutor);
        am.setLP(lp);
        am.setPositionManager(address(positions));
        accountExecutor.setKeeper(keeper, true);
        accountExecutor.setSecurityAdmin(securityAdmin);
        vm.stopPrank();
        vm.prank(securityAdmin);
        accountExecutor.setHalter(securityAdmin, true);

        address[] memory anyone = new address[](1);
        timelock = new TimelockController(WITHDRAWAL_DELAY, _list(approverSafe), anyone, timelockAdmin);
        resolveTimelock = new TimelockController(RESOLVE_DELAY, _list(resolverSafe), anyone, timelockAdmin);
        vm.startPrank(timelockAdmin);
        timelock.grantRole(timelock.CANCELLER_ROLE(), rejecter);
        timelock.grantRole(timelock.CANCELLER_ROLE(), partnerRejecter);
        vm.stopPrank();
        vm.startPrank(owner);
        accountExecutor.setWithdrawalPayer(address(timelock), true);
        accountExecutor.setWithdrawalPayer(address(resolveTimelock), true);
        vm.stopPrank();

        token.mint(alice, 1_000_000e6);
    }

    function _intent(AccountOpKind kind) internal returns (AccountIntent memory o) {
        o.signer = alice;
        o.kind = kind;
        o.account = alice.mainOf();
        o.nonce = NonceLib.pack(++lastLane, 0); // independent intents: each on a fresh lane
    }

    /// @dev memory twin of AccountIntentLib.hashIntent (calldata-only)
    function _hash(AccountIntent memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AccountIntentLib.ACCOUNT_INTENT_TYPEHASH,
                o.signer,
                uint8(o.kind),
                uint8(o.mode),
                o.account,
                o.amount,
                o.delegate,
                o.allowed,
                o.delegateUntil,
                o.validUntil,
                o.nonce
            )
        );
    }

    /// @dev The EIP-712 digest a trader signs for `o`; also the id of a withdrawal it requests
    function _digest(AccountIntent memory o) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "\x19\x01",
                BundleLib.domainSeparator("OstiumAccount", address(accountExecutor), block.chainid),
                _hash(o)
            )
        );
    }

    function _signAs(uint256 pk, AccountIntent memory o) internal view returns (SignedAccountIntent memory si) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _digest(o));
        si = SignedAccountIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function _permit(uint256 amount, uint256 deadline) internal view returns (bytes memory) {
        return _permitAs(alicePk, amount, deadline);
    }

    function _permitAs(uint256 pk, uint256 amount, uint256 deadline) internal view returns (bytes memory) {
        address holder = vm.addr(pk);
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, holder, address(am), amount, token.nonces(holder), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(deadline, v, r, s);
    }

    function _exec(SignedAccountIntent memory si, bytes memory permit) internal {
        vm.prank(keeper);
        accountExecutor.executeAccountIntent(si, permit);
    }

    function _exec(AccountIntent memory o) internal {
        _exec(_signAs(alicePk, o), NO_PERMIT);
    }

    function _deposit(uint256 amount) internal {
        AccountIntent memory o = _intent(AccountOpKind.DEPOSIT);
        o.amount = amount;
        _exec(_signAs(alicePk, o), _permit(amount, vm.getBlockTimestamp() + 1 hours));
    }

    function _list(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _payout(bytes32 id) internal pure returns (bytes memory) {
        return abi.encodeCall(IAccountExecutor.executeWithdrawal, (id));
    }

    /// @dev The proposer schedules the payout of `id` on `tl` as its own operation, salted with the
    ///      id; returns the timelock operation id.
    function _schedule(TimelockController tl, address proposer, bytes32 id) internal returns (bytes32 op) {
        uint256 delay = tl.getMinDelay();
        vm.prank(proposer);
        tl.schedule(address(accountExecutor), 0, _payout(id), bytes32(0), id, delay);
        op = tl.hashOperation(address(accountExecutor), 0, _payout(id), bytes32(0), id);
    }

    /// @dev Anyone runs the scheduled payout of `id` on `tl`.
    function _run(TimelockController tl, bytes32 id) internal {
        vm.prank(bob);
        tl.execute(address(accountExecutor), 0, _payout(id), bytes32(0), id);
    }

    /// @dev The whole happy path for `id`: scheduled by the approvers, run after the delay.
    function _approveAndPay(bytes32 id) internal {
        _schedule(timelock, approverSafe, id);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);
        _run(timelock, id);
    }

    /// @dev True if `signer`'s lane has moved past the nonce: executed or canceled.
    function _spent(address signer, uint256 n) internal view returns (bool) {
        return accountExecutor.nextSeq(signer, n.getLane()) > n.getSeq();
    }

    function _intentBy(address signer, AccountOpKind kind) internal returns (AccountIntent memory o) {
        o = _intent(kind);
        o.signer = signer;
    }

    /// @dev Alice grants or removes `who` on `scope` through a signed SET_DELEGATE.
    function _setDelegate(bytes32 scope, address who, bool allowed) internal {
        AccountIntent memory o = _intent(AccountOpKind.SET_DELEGATE);
        o.account = scope;
        o.delegate = who;
        o.allowed = allowed;
        _exec(o);
    }

    function _openSub(MarginMode mode) internal returns (bytes32 sub) {
        AccountIntent memory o = _intent(AccountOpKind.OPEN_SUB);
        o.mode = mode;
        uint96 next = am.nextSubId(alice) == 0 ? 2 : am.nextSubId(alice);
        _exec(o);
        sub = alice.toAccount(AccountLib.toSubId(mode, uint88(next)));
    }
}
