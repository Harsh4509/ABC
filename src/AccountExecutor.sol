// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";

import {NonceLanes} from "./NonceLanes.sol";
import {AccountIntent, AccountOpKind, IAccountExecutor, SignedAccountIntent} from "./interfaces/IAccountExecutor.sol";
import {Authority, IAccountManager} from "./interfaces/IAccountManager.sol";
import {AccountIntentLib} from "./libraries/AccountIntentLib.sol";
import {AccountLib} from "./libraries/AccountLib.sol";
import {LaneState, NonceLib} from "./libraries/NonceLib.sol";
import {SignatureLib} from "./libraries/SignatureLib.sol";

/**
 * @notice The account door: trader-signed operations that need no price, executed by a keeper.
 *         It verifies the signature, advances the nonce's lane and dispatches to the
 *         AccountManager, which enforces every ledger rule itself. A signed withdrawal only
 *         requests; a withdrawal payer, the withdrawal timelock, pays it out once it has cleared
 *         review there.
 */
contract AccountExecutor is NonceLanes, EIP712Upgradeable, IAccountExecutor {
    using AccountLib for address;
    using AccountLib for bytes32;
    using NonceLib for uint256;
    using NonceLib for LaneState;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // account ledger
    IAccountManager public accountManager;
    // addresses that may pay withdrawals out: the withdrawal timelocks
    mapping(address withdrawalPayer => bool) public withdrawalPayers;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    /**
     * @dev The payout gate: an allowed withdrawal payer, on a door that is not halted. Withdrawal
     *      payers are not keepers, so the halt is checked here as well as in onlyKeeper.
     */
    modifier onlyWithdrawalPayer() {
        _checkWithdrawalPayer();
        _;
    }

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IAccountExecutor
    function initialize(address owner_, address accountManager_) external initializer {
        __KeeperBase_init(owner_);
        __EIP712_init(_EIP712Name(), _EIP712Version());
        if (accountManager_ == address(0)) revert ZeroAddress();
        accountManager = IAccountManager(accountManager_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IAccountExecutor
    function setWithdrawalPayer(address withdrawalPayer, bool allowed) external onlyOwner {
        withdrawalPayers[withdrawalPayer] = allowed;
        emit WithdrawalPayerSet(withdrawalPayer, allowed);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc IAccountExecutor
    function executeAccountIntent(SignedAccountIntent calldata signedIntent, bytes calldata permit)
        external
        onlyKeeper
    {
        AccountIntent calldata intent = signedIntent.intent;
        bytes32 digest = _authenticate(signedIntent);
        _lanes[intent.signer][intent.nonce.getLane()].consume(intent.nonce.getSeq());

        bytes32 account = intent.account;
        address master = account.getMaster();
        if (intent.kind == AccountOpKind.OPEN_SUB) {
            if (!account.isMain()) revert InvalidAccount(account);
            account = master.toAccount(accountManager.openSubaccountFor(master, intent.mode));
        } else if (intent.kind == AccountOpKind.CLOSE_SUB) {
            accountManager.closeSubaccount(account);
        } else if (intent.kind == AccountOpKind.DEPOSIT) {
            accountManager.depositWithOptionalPermit(intent.signer, account, intent.amount, permit);
        } else if (intent.kind == AccountOpKind.WITHDRAW) {
            accountManager.requestWithdrawalFor(account, intent.amount, digest);
        } else if (intent.kind == AccountOpKind.SET_DELEGATE) {
            accountManager.setDelegateFor(account, intent.delegate, intent.allowed, intent.delegateUntil);
        } else {
            revert UnsupportedOpKind(intent.kind);
        }

        emit AccountOpExecuted(++opSeq, account, intent.signer, intent.nonce, intent.kind, intent.amount);
    }

    /// @inheritdoc IAccountExecutor
    function executeWithdrawal(bytes32 id) external onlyWithdrawalPayer {
        accountManager.payWithdrawal(id);
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /// @dev Reverts unless the caller is an allowed withdrawal payer and the door is not halted.
    function _checkWithdrawalPayer() internal view {
        if (!withdrawalPayers[msg.sender]) revert NotWithdrawalPayer();
        if (halted) revert Halted();
    }

    /**
     * @notice The EIP-712 domain name, a constant.
     * @return The domain name.
     */
    function _EIP712Name() internal pure override returns (string memory) {
        return "OstiumAccount";
    }

    /**
     * @notice The EIP-712 domain version, a constant.
     * @return The domain version.
     */
    function _EIP712Version() internal pure override returns (string memory) {
        return "1";
    }

    /**
     * @dev A signer's lane cancel takes effect at once: an account op carries no price, so no
     *      keeper is left holding a priced fill. An account op also runs whole, so a lane's
     *      `filled` stays 0 on this door.
     * @return The delay: always 0.
     */
    function _laneCancelDelay() internal pure override returns (uint64) {
        return 0;
    }

    /**
     * @notice Verifies a signed account intent:
     *         1. the EIP-712 signature is the signer's (EOA key or ERC-1271 wallet),
     *         2. the signer is the master of the target, or a delegate of it (DEPOSIT: any signer,
     *            paying from its own wallet),
     *         3. the nonce's lane is not canceled and its seq is the lane's next sequence,
     *         4. the execution window is open (now <= validUntil, if set).
     * @param signedIntent The trader-signed intent.
     * @return digest The EIP-712 digest the signer signed; the id of a withdrawal it requests.
     */
    function _authenticate(SignedAccountIntent calldata signedIntent) internal view returns (bytes32 digest) {
        AccountIntent calldata intent = signedIntent.intent;
        digest = AccountIntentLib.digest(intent, _domainSeparatorV4());
        if (!SignatureLib.isValidSignatureNow(intent.signer, digest, signedIntent.sig)) revert BadIntentSignature();
        if (intent.kind != AccountOpKind.DEPOSIT && !_isAuthorized(intent)) {
            revert Unauthorized(intent.signer, intent.account);
        }
        uint192 lane = intent.nonce.getLane();
        LaneState storage laneState = _lanes[intent.signer][lane];
        if (laneState.isInvalid()) revert LaneInvalid(lane);
        if (intent.nonce.getSeq() != laneState.next) revert NonceOutOfSequence(intent.nonce, laneState.next);
        if (intent.validUntil != 0 && block.timestamp > intent.validUntil) revert Expired(intent.validUntil);
    }

    /**
     * @notice True if the signer may sign the intent: the master of the target, or a delegate of it
     *         for every kind but SET_DELEGATE.
     * @param intent The account intent.
     * @return True if authorized.
     */
    function _isAuthorized(AccountIntent calldata intent) internal view returns (bool) {
        Authority authority = accountManager.authorityOf(intent.account, intent.signer);
        if (intent.kind == AccountOpKind.SET_DELEGATE) return authority == Authority.MASTER;
        return authority != Authority.NONE;
    }
}
