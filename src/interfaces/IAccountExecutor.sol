// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, MarginMode} from "./IAccountManager.sol";
import {IKeeperBase} from "./IKeeperBase.sol";
import {INonceLanes} from "./INonceLanes.sol";

/* ============================================================ */
/* ===================== Structs & Enums ====================== */
/* ============================================================ */

/// @notice The price-free account operations a trader can sign.
enum AccountOpKind {
    OPEN_SUB,
    CLOSE_SUB,
    DEPOSIT,
    WITHDRAW,
    SET_DELEGATE
}

/**
 * @notice The one signed account-operation object; fields unused by a kind are zero.
 * @param signer The master of `account`, or a delegate of it; SET_DELEGATE: the master only;
 *        DEPOSIT: anyone, the tokens are pulled from the signer.
 * @param kind The operation.
 * @param mode OPEN_SUB: the margin mode of the new subaccount.
 * @param account The target: the master's main account for OPEN_SUB / DEPOSIT / WITHDRAW, the
 *        subaccount for CLOSE_SUB, the delegation scope for SET_DELEGATE.
 * @param amount DEPOSIT / WITHDRAW: token units. A WITHDRAW only requests the withdrawal, which is
 *        always paid to the master once approved. The request id is the intent's EIP-712 digest.
 * @param delegate SET_DELEGATE: the delegate.
 * @param allowed SET_DELEGATE: true grants, false removes.
 * @param delegateUntil SET_DELEGATE: the last timestamp the grant is active.
 * @param validUntil End of the execution window; 0 = none.
 * @param nonce Replay guard: lane(192) | seq(64), on the signer's lanes of this door, apart from
 *        the trade door's. Within a lane the intent executes only when seq is the lane's next
 *        sequence, so intents whose order matters share a lane; independent intents each take a
 *        fresh lane at seq 0.
 */
struct AccountIntent {
    address signer;
    AccountOpKind kind;
    MarginMode mode;
    bytes32 account;
    uint256 amount;
    address delegate;
    bool allowed;
    uint64 delegateUntil;
    uint64 validUntil;
    uint256 nonce;
}

/**
 * @notice A trader-signed account intent.
 * @param intent The operation.
 * @param sig Trader EIP-712 signature under the account door's domain.
 */
struct SignedAccountIntent {
    AccountIntent intent;
    bytes sig;
}

/**
 * @title IAccountExecutor
 * @notice The account door: trader-signed, keeper-executed operations that need no price, and
 *         the payout of withdrawals. Traders open and close subaccounts, deposit with a permit,
 *         request a withdrawal from main to the master and set delegates.
 *
 *         A WITHDRAW intent only requests. Review happens off this contract: the approvers' Safe
 *         schedules executeWithdrawal(id) on an OpenZeppelin TimelockController, each request as
 *         its own operation, and any canceller on the timelock (a rejecter) can cancel it before
 *         it runs. Only a withdrawal payer, which is meant to be such a timelock, can call
 *         executeWithdrawal, and the halt stops it. A request that is never paid stays escrowed
 *         in the AccountManager. Overturning a false rejection means scheduling the same id again,
 *         through a route the rejecter who flagged it cannot cancel.
 *
 *         Nonces are two-dimensional, as on the trade door. A signer cancels its own lane at once:
 *         an account op carries no price, so no keeper is left holding a priced fill.
 */
interface IAccountExecutor is IKeeperBase, INonceLanes {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted once per executed account operation. Ledger facts (balances, status,
     *         mode) are the AccountManager events emitted before it.
     * @param opSeq This door's operation sequence number.
     * @param account The account touched: the opened or closed subaccount, the main account, or
     *        the delegation scope.
     * @param signer The signer.
     * @param nonce The nonce used to execute the intent.
     * @param kind The operation.
     * @param amount The deposited or withdrawn amount, token units; 0 for lifecycle and delegation ops.
     */
    event AccountOpExecuted(
        uint64 indexed opSeq,
        bytes32 indexed account,
        address indexed signer,
        uint256 nonce,
        AccountOpKind kind,
        uint256 amount
    );

    /**
     * @notice Emitted when a withdrawal payer is added or removed.
     * @param withdrawalPayer The withdrawal payer address.
     * @param allowed True if added.
     */
    event WithdrawalPayerSet(address indexed withdrawalPayer, bool allowed);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the intent signature is not the signer's (neither their key nor ERC-1271).
    error BadIntentSignature();
    /// @notice Thrown when the intent is expired.
    error Expired(uint64 validUntil);
    /// @notice Thrown when the signer lacks the authority over the account the operation needs.
    error Unauthorized(address signer, bytes32 account);
    /// @notice Thrown when a main-account operation targets a subaccount.
    error InvalidAccount(bytes32 account);
    /// @notice Thrown when the op kind has no dispatch branch.
    error UnsupportedOpKind(AccountOpKind kind);
    /// @notice Thrown when the caller is not a withdrawal payer.
    error NotWithdrawalPayer();
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Initializes the account door.
     * @param owner_ The owner.
     * @param accountManager_ The account manager.
     */
    function initialize(address owner_, address accountManager_) external;

    /**
     * @notice Executes one account intent.
     * @param signedIntent The signed account intent.
     * @param permit For DEPOSIT: the signer's EIP-2612 permit for the AccountManager,
     *        or empty to use an existing allowance. Ignored otherwise.
     */
    function executeAccountIntent(SignedAccountIntent calldata signedIntent, bytes calldata permit) external;

    /**
     * @notice Pays a withdrawal out to its master. Withdrawal payers only, and not while the door
     *         is halted. The only way collateral leaves the AccountManager. Reverts unless the
     *         request is PENDING, so an id is paid at most once. Not a keeper operation, so it takes
     *         no operation sequence number; the AccountManager's WithdrawalPaid records the payout.
     * @param id The request id.
     */
    function executeWithdrawal(bytes32 id) external;

    /**
     * @notice Adds or removes a withdrawal payer. Owner only.
     * @param withdrawalPayer The withdrawal payer address, meant to be a withdrawal timelock.
     * @param allowed True to add.
     */
    function setWithdrawalPayer(address withdrawalPayer, bool allowed) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The account ledger.
     * @return The AccountManager contract.
     */
    function accountManager() external view returns (IAccountManager);

    /**
     * @notice True if the address may pay withdrawals out.
     * @param withdrawalPayer The address to query.
     * @return True if allowed.
     */
    function withdrawalPayers(address withdrawalPayer) external view returns (bool);
}
