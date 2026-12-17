// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/* ============================================================ */
/* ===================== Structs & Enums ====================== */
/* ============================================================ */

/// @notice Subaccount registry lifecycle: NONE -> OPEN -> CLOSED, CLOSED terminal.
enum SubStatus {
    NONE,
    OPEN,
    CLOSED
}

/**
 * @notice Margin mode of a subaccount, encoded in its id at open (AccountLib). ISOLATED subs hold
 *         at most one market.
 */
enum MarginMode {
    CROSS,
    ISOLATED
}

/**
 * @notice Withdrawal request lifecycle: PENDING from the request, PAID once paid out, which is
 *         terminal. Review happens before payment, outside this contract.
 */
enum WithdrawalStatus {
    NONE,
    PENDING,
    PAID
}

/**
 * @notice Why an internal ledger transfer moved a balance.
 *         PNL: settled accruals and realized PnL, between an account and the LP account.
 *         PENALTY: a liquidation penalty, account to LP account.
 *         COMMISSION: one recipient's part of a commission, account to the recipient's main.
 *         SEIZURE: the balance above the reserve taken by a backstop liquidation, account to
 *         LP account.
 *         BAD_DEBT: the negative balance of a flat subaccount absorbed by the LP, LP account
 *         to account.
 *         MARGIN: collateral moved between a main account and one of its subaccounts.
 *         LP_ROTATION: the LP account's balance following the LP address to its new key.
 */
enum TransferKind {
    PNL,
    PENALTY,
    COMMISSION,
    SEIZURE,
    BAD_DEBT,
    MARGIN,
    LP_ROTATION
}

/// @notice A signer's authority over an account, ascending.
enum Authority {
    NONE,
    SUB,
    MAIN,
    MASTER
}

/**
 * @title IAccountManager
 * @notice The money contract: one collateral escrow, one internal ledger, realized balances only.
 *         Every amount is in collateral TOKEN UNITS (USDC: 6 decimals); consumers convert to 1e18 wad
 *         via ScaleLib, so a balance is always a whole number of redeemable units.
 *         Balances are signed and every internal transfer is zero-sum, so the sum of all balances
 *         equals the escrowed units. Settlement never clamps: a profit is paid even when it takes
 *         the LP account negative, and a loss beyond the balance takes the subaccount negative,
 *         owed to the LP. Margin counts equity from the signed balance. A negative balance is
 *         only left on the LP account or on a subaccount that still holds positions: the
 *         liquidation executor writes it off onto the LP once the subaccount is flat. Main
 *         accounts other than the LP's never go negative. A trade commission is debited in
 *         full like a loss and credited to the main accounts of its recipients: any master with
 *         an open account other than the LP.
 *         AccountManager enforces zero solvency checks: the executors are fully trusted to have
 *         verified margin/health before calling any gated function.
 *         Account key: bytes32 = (uint160(master) << 96) | subId; subId = kind(8) << 88 | counter(88),
 *         kind = MarginMode; main = subId 0.
 *         There is no wallet-facing surface: every user operation is a signed intent executed by
 *         one of three executors (trade, account, liquidation), each wired to the functions it needs.
 *         Withdrawals are two-phase. A request moves the amount out of the main balance into
 *         escrow, and payWithdrawal later sends it to the master. Approval and rejection happen
 *         before the payout reaches this contract (see IAccountExecutor), so a request that is
 *         never approved stays PENDING and escrowed. totalDeposits = sum of all signed balances +
 *         pendingWithdrawals. Collateral leaves only through payWithdrawal, called by the account
 *         executor, and withdrawFromLP, called by LPEquity, which never spends the escrow
 *         behind pending requests.
 */
interface IAccountManager {
    /* ============================================================ */
    /* ===================== Structs & Enums ====================== */
    /* ============================================================ */

    /**
     * @notice One recipient's part of a trade commission.
     * @param recipient The master credited, on its main account: any master with an open
     *        account other than the LP.
     * @param share The part of the commission it receives, WAD fraction (1e18 = 100%), nonzero.
     */
    struct CommissionShare {
        address recipient;
        uint64 share;
    }

    /**
     * @notice An account's ledger record.
     * @param balance The balance, token units; negative is owed to the LP.
     * @param status The lifecycle status.
     */
    struct AccountRecord {
        int128 balance;
        SubStatus status;
    }

    /**
     * @notice A withdrawal request.
     * @param master The payee, the master of the debited main account.
     * @param status The lifecycle status.
     * @param amount The escrowed amount, token units.
     */
    struct WithdrawalRequest {
        address master;
        WithdrawalStatus status;
        uint256 amount;
    }

    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when collateral enters the escrow.
     * @param main The main account the deposit is booked on.
     * @param payer The wallet the tokens were pulled from.
     * @param amount The amount deposited, token units.
     */
    event Deposit(bytes32 indexed main, address indexed payer, uint256 amount);

    /**
     * @notice Emitted when a withdrawal is requested: the amount leaves the main balance and is
     *         escrowed under the request.
     * @param id The request id.
     * @param main The debited main account.
     * @param amount The escrowed amount, token units.
     */
    event WithdrawalRequested(bytes32 indexed id, bytes32 indexed main, uint256 amount);

    /**
     * @notice Emitted when a withdrawal is paid to its master.
     * @param id The request id.
     * @param master The payee.
     * @param amount The amount paid, token units.
     */
    event WithdrawalPaid(bytes32 indexed id, address indexed master, uint256 amount);

    /**
     * @notice Emitted when collateral is paid out of the LP account to the LP address.
     * @param account The LP account.
     * @param lp The payee.
     * @param amount The amount paid, token units.
     */
    event LPWithdrawal(bytes32 indexed account, address indexed lp, uint256 amount);

    /**
     * @notice Emitted on every internal ledger transfer. A door operation emits its transfers
     *         before its receipt, so a log reader attributes each transfer to the next receipt
     *         of the door that called: a commission or a penalty to its trade or liquidation.
     * @param from The debited account.
     * @param to The credited account.
     * @param kind Why the balance moved.
     * @param amount The amount moved, token units, nonzero.
     */
    event LedgerTransfer(bytes32 indexed from, bytes32 indexed to, TransferKind indexed kind, uint256 amount);

    /**
     * @notice Emitted when an account leaves NONE. The kind is part of the account id.
     * @param account The opened account.
     */
    event SubaccountOpened(bytes32 indexed account);

    /**
     * @notice Emitted when a subaccount is closed; CLOSED is terminal.
     * @param account The closed subaccount.
     */
    event SubaccountClosed(bytes32 indexed account);

    /**
     * @notice Emitted when a delegate is granted or removed.
     * @param scope A master's main account (the whole master) or one of its subaccounts.
     * @param delegate The delegate.
     * @param expiresAt The last timestamp the delegation is active: type(uint64).max = no expiry,
     *        0 = removed.
     */
    event DelegateSet(bytes32 indexed scope, address indexed delegate, uint64 expiresAt);

    /**
     * @notice Emitted when deposits are paused or resumed.
     * @param paused True if paused.
     */
    event DepositsPausedSet(bool paused);

    /**
     * @notice Emitted when the collateral token is set.
     * @param collateralToken The collateral token address.
     */
    event CollateralTokenSet(address indexed collateralToken);

    /**
     * @notice Emitted when the trade executor is changed.
     * @param tradeExecutor The new trade executor address.
     */
    event TradeExecutorSet(address indexed tradeExecutor);

    /**
     * @notice Emitted when the account executor is changed.
     * @param accountExecutor The new account executor address.
     */
    event AccountExecutorSet(address indexed accountExecutor);

    /**
     * @notice Emitted when the liquidation executor is changed.
     * @param liquidationExecutor The new liquidation executor address.
     */
    event LiquidationExecutorSet(address indexed liquidationExecutor);

    /**
     * @notice Emitted when the LP is changed.
     * @param lp The new LP address.
     */
    event LPSet(address indexed lp);

    /**
     * @notice Emitted when the LPEquity address is changed.
     * @param lpEquity The new LPEquity address.
     */
    event LPEquitySet(address indexed lpEquity);

    /**
     * @notice Emitted when the position manager is changed.
     * @param positionManager The new position manager address.
     */
    event PositionManagerSet(address indexed positionManager);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the caller is not the trade executor.
    error NotTradeExecutor();
    /// @notice Thrown when the caller is not the account executor.
    error NotAccountExecutor();
    /// @notice Thrown when the caller is not the liquidation executor.
    error NotLiquidationExecutor();
    /// @notice Thrown when the caller is neither the trade nor the liquidation executor.
    error NotTradeOrLiquidationExecutor();
    /// @notice Thrown when the caller is not the LP.
    error NotLP();
    /// @notice Thrown when the caller is not the LPEquity contract.
    error NotLPEquity();
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();
    /// @notice Thrown when a commission share names the LP or a master with no account.
    error InvalidCommissionRecipient(address recipient);
    /**
     * @notice Thrown when a commission's shares are empty, more than MAX_COMMISSION_RECIPIENTS,
     *         hold a zero share, or do not sum to 100%.
     */
    error InvalidCommissionShares();
    /// @notice Thrown when a deposit is attempted while deposits are paused.
    error DepositsPaused();
    /// @notice Thrown when the account is not OPEN.
    error AccountNotActive(address master, uint96 subId);
    /// @notice Thrown when closing a main account.
    error CannotCloseMainAccount();
    /// @notice Thrown when a special account is cleared while it still holds a balance.
    error AccountNotEmpty(address master, uint96 subId, int256 balance);
    /// @notice Thrown when closing a subaccount that still has live positions.
    error AccountHasPositions(address master, uint96 subId, uint256 positions);
    /// @notice Thrown when a withdraw, move or seizure exceeds the account balance.
    error InsufficientBalance(bytes32 account, uint256 requested, int256 available);
    /**
     * @notice Thrown when a payout exceeds the escrow available to it: totalDeposits for a
     *         request, totalDeposits net of pendingWithdrawals for the LP.
     */
    error InsufficientLiquidity(uint256 requested, uint256 available);
    /// @notice Thrown when the LP account withdraws.
    error CannotWithdrawFromLP();
    /// @notice Thrown when settlement needs the LP and no LP is set.
    error LPNotSet();
    /// @notice Thrown when the collateral token's decimals do not match ScaleLib.DECIMALS.
    error UnsupportedDecimals(uint8 decimals);
    /// @notice Thrown when a withdraw is for zero.
    error ZeroAmount();
    /// @notice Thrown when a wallet withdrawal targets a subaccount; books exit via a trade intent.
    error NotMainAccount(bytes32 account);
    /// @notice Thrown when a move would cross masters.
    error CrossMasterMove(bytes32 from, bytes32 to);
    /// @notice Thrown when a delegation names the master itself.
    error SelfDelegation();
    /// @notice Thrown when a delegate is granted on the LP's account.
    error CannotDelegateSpecialAccount();
    /// @notice Thrown when a grant's expiry is in the past.
    error InvalidDelegationExpiry(uint64 until);
    /// @notice Thrown when a deposit targets the LP's account.
    error CannotDepositToSpecialAccount();
    /// @notice Thrown when a subaccount is opened for the LP. Trading needs a subaccount, so the LP,
    ///         the counterparty to every trade, never trades.
    error CannotOpenSubaccountForLP();
    /// @notice Thrown when the LP is set to an address that has ever opened a subaccount.
    error LPHasSubaccounts(address lp);
    /// @notice Thrown when a close targets a subaccount with a negative balance.
    error AccountInDebt(bytes32 account, uint256 debt);
    /// @notice Thrown when a withdrawal request is not in the status the operation needs.
    error InvalidWithdrawalStatus(bytes32 id, WithdrawalStatus status);
    /// @notice Thrown when a withdrawal request with this id already exists.
    error WithdrawalExists(bytes32 id);

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    // ── account executor ──

    /**
     * @notice Opens a fresh subaccount for a master; the margin mode is encoded in the returned id.
     *         Never for the LP, which holds only its main account and so cannot trade.
     * @param master The master address.
     * @param mode The margin mode, immutable for the subaccount's life.
     * @return subId The allocated subaccount id: kind(8) << 88 | counter(88).
     */
    function openSubaccountFor(address master, MarginMode mode) external returns (uint96 subId);

    /**
     * @notice Deposits collateral to a main account, pulling against the payer's allowance for
     *         this contract. An optional EIP-2612 permit sets that allowance first.
     * @param payer The wallet whose tokens are pulled: the deposit intent's signer.
     * @param main The main account credited.
     * @param amount The amount to deposit, token units.
     * @param permit The payer's EIP-2612 permit for this contract, or empty to use an
     *        existing allowance.
     */
    function depositWithOptionalPermit(address payer, bytes32 main, uint256 amount, bytes calldata permit) external;

    /**
     * @notice Requests a withdrawal from a main account: the amount leaves the balance at once and
     *         is escrowed under a new request, payable only to the master, so a phished signature
     *         can only move funds to the signer's own wallet. Main backs no positions, so no margin
     *         check is needed; books exit via a trade-intent release first.
     * @param account The main account to debit.
     * @param amount The amount to withdraw, token units.
     * @param id The request id: the EIP-712 digest of the signed intent that requested it. Must be
     *        unused.
     */
    function requestWithdrawalFor(bytes32 account, uint256 amount, bytes32 id) external;

    /**
     * @notice Pays a PENDING withdrawal to its master and marks it PAID. The account executor
     *         calls it only for a request that cleared review.
     * @param id The request id.
     */
    function payWithdrawal(bytes32 id) external;

    /**
     * @notice Grants or removes a delegate on a scope: a master's main account covers the
     *         whole master, a subaccount only itself. The account executor has verified the
     *         master's signature. A grant is active up to and including `until`; re-granting
     *         overwrites the expiry, so it can be extended or shortened.
     * @param scope The master's main account or one of its OPEN subaccounts.
     * @param delegate The delegate.
     * @param allowed True to grant, false to remove.
     * @param until Grant: the last timestamp the grant is active, 0 = no expiry; must not be past.
     */
    function setDelegateFor(bytes32 scope, address delegate, bool allowed, uint64 until) external;

    /**
     * @notice Terminal close of a subaccount with no live positions and a non-negative balance;
     *         any residual balance is swept to the master's main account first.
     * @param account The subaccount to close.
     */
    function closeSubaccount(bytes32 account) external;

    // ── trade executor ──

    /**
     * @notice Ledger transfer between two OPEN accounts of the same master; reverts unless the
     *         balance of `from` covers it.
     * @param from The account to debit.
     * @param to The account to credit.
     * @param amount The amount to move, token units.
     */
    function moveFor(bytes32 from, bytes32 to, uint256 amount) external;

    // ── trade or liquidation executor ──

    /**
     * @notice LP account -> account.
     * @param account The account to credit.
     * @param amount The profit, token units.
     */
    function applyProfit(bytes32 account, uint256 amount) external;

    /**
     * @notice account -> LP account.
     * @param account The account to debit.
     * @param amount The loss, token units.
     */
    function applyLoss(bytes32 account, uint256 amount) external;

    /**
     * @notice account -> the recipients' main accounts, split by their shares.
     * @dev Trade or liquidation executor only. Each recipient is paid its share of the amount
     *      rounded down and the account is debited the sum of the parts, so the rounding dust
     *      (under one unit per recipient) stays with the account. The debit may take the balance
     *      negative exactly as a loss does: each executor checks the account's margin after the
     *      charge, so the commission is covered by equity. A recipient is any master with an
     *      open account other than the LP: a main account opens on the master's first
     *      deposit, subaccount or delegation and never closes. The keeper chooses the
     *      recipients; a wrong one costs only the commission.
     * @param account The account to debit.
     * @param amount The commission, token units.
     * @param shares The recipients and their shares: 1 to MAX_COMMISSION_RECIPIENTS recipients,
     *        every share nonzero, summing to 100%.
     * @return paid The amount debited and paid out, token units: the sum of the floored parts.
     */
    function chargeCommission(bytes32 account, uint256 amount, CommissionShare[] calldata shares)
        external
        returns (uint256 paid);

    // ── liquidation executor ──

    /**
     * @notice Charges a liquidation penalty: account -> LP account.
     * @param account The subaccount to debit.
     * @param amount The penalty, token units.
     */
    function chargePenalty(bytes32 account, uint256 amount) external;

    /**
     * @notice Seizes collateral from a liquidated subaccount to the LP account (the backstop
     *         sweep); reverts on insufficient balance.
     * @param account The subaccount to debit.
     * @param amount The amount to seize, token units.
     */
    function seizeToLP(bytes32 account, uint256 amount) external;

    /**
     * @notice Writes off a subaccount's negative balance onto the LP account once it holds no
     *         positions; a no-op while any position, open or closed session, remains to repay it.
     * @param account The subaccount.
     */
    function writeOffDebtIfFlat(bytes32 account) external;

    // ── LP ──

    /**
     * @notice LP pushes collateral into the escrow, crediting the LP account. Never pausable.
     * @param amount The amount to deposit, token units.
     */
    function depositFromLP(uint256 amount) external;

    /**
     * @notice Pays collateral out of the LP account to the LP address. The LP account
     *         may go negative; the escrow net of pending withdrawal requests must cover the
     *         amount. The equity gate lives in LPEquity, the only caller.
     * @param amount The amount to withdraw, token units.
     */
    function withdrawFromLP(uint256 amount) external;

    // ── owner / risk admin ──

    /**
     * @notice Sets the trade executor. Owner only.
     * @param tradeExecutor The new trade executor address.
     */
    function setTradeExecutor(address tradeExecutor) external;

    /**
     * @notice Sets the account executor. Owner only.
     * @param accountExecutor The new account executor address.
     */
    function setAccountExecutor(address accountExecutor) external;

    /**
     * @notice Sets the liquidation executor. Owner only.
     * @param liquidationExecutor The new liquidation executor address.
     */
    function setLiquidationExecutor(address liquidationExecutor) external;

    /**
     * @notice Sets the LP, migrating the old LP account's balance to the new one. Owner only.
     *         The new LP must never have opened a subaccount, so the LP holds no subaccount it
     *         could trade from.
     * @param lp The new LP address.
     */
    function setLP(address lp) external;

    /**
     * @notice Sets the LPEquity contract, the only caller of withdrawFromLP. Owner only.
     * @param lpEquity The new LPEquity address.
     */
    function setLPEquity(address lpEquity) external;

    /**
     * @notice Sets the position manager consulted on subaccount close. Owner only.
     * @param positionManager The new position manager address.
     */
    function setPositionManager(address positionManager) external;

    /**
     * @notice Pauses or resumes deposits. LP top-ups are never blocked. Risk admin only.
     * @param paused True to pause.
     */
    function setDepositsPaused(bool paused) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The trade executor address.
     * @return The trade executor address.
     */
    function tradeExecutor() external view returns (address);

    /**
     * @notice The account executor address.
     * @return The account executor address.
     */
    function accountExecutor() external view returns (address);

    /**
     * @notice The liquidation executor address.
     * @return The liquidation executor address.
     */
    function liquidationExecutor() external view returns (address);

    /**
     * @notice The LP address.
     * @return The LP address.
     */
    function lp() external view returns (address);

    /**
     * @notice The LPEquity contract, the only caller of withdrawFromLP.
     * @return The LPEquity address.
     */
    function lpEquity() external view returns (address);

    /**
     * @notice The position manager address.
     * @return The position manager address.
     */
    function positionManager() external view returns (address);

    /**
     * @notice True while deposits are paused.
     * @return True if deposits are paused.
     */
    function depositsPaused() external view returns (bool);

    /**
     * @notice The collateral token address.
     * @return The collateral token address.
     */
    function collateralToken() external view returns (address);

    /**
     * @notice The LP's ledger account — counterparty to all trades.
     * @return The LP's account id.
     */
    function lpAccount() external view returns (bytes32);

    /**
     * @notice The most recipients one commission may be split between.
     * @return The cap on recipients.
     */
    function MAX_COMMISSION_RECIPIENTS() external view returns (uint256);

    /**
     * @notice Ledger balance of an account, token units, signed: negative is owed to the
     *         LP. Unencumbered, NOT free collateral.
     * @param account The account key.
     * @return The balance.
     */
    function balanceOf(bytes32 account) external view returns (int256);

    /**
     * @notice The main account balance of a master, token units; negative.
     * @param master The master address.
     * @return The balance.
     */
    function mainBalanceOf(address master) external view returns (int256);

    /**
     * @notice Registry status: NONE (never opened), OPEN, CLOSED (terminal).
     * @param account The account key.
     * @return The status.
     */
    function subStatusOf(bytes32 account) external view returns (SubStatus);

    /**
     * @notice subStatusOf and balanceOf in one call.
     * @param account The account key.
     * @return status The registry status.
     * @return balance The ledger balance, token units, signed.
     */
    function accountOf(bytes32 account) external view returns (SubStatus status, int256 balance);

    /**
     * @notice Margin mode decoded from the account id's kind byte; CROSS for main accounts.
     * @param account The account key.
     * @return The margin mode.
     */
    function modeOf(bytes32 account) external pure returns (MarginMode);

    /**
     * @notice The next subaccount counter a master will be allocated (the low 88 bits of the next
     *         subId); 0 until the master has an account.
     * @param master The master address.
     * @return The next counter.
     */
    function nextSubId(address master) external view returns (uint96);

    /**
     * @notice Deposits minus paid withdrawals, net: the escrowed token units, equal to the sum of
     *         all signed ledger balances plus pendingWithdrawals.
     * @return The escrowed amount, token units.
     */
    function totalDeposits() external view returns (uint256);

    /**
     * @notice The escrowed amount of every PENDING withdrawal request, token units.
     * @return The pending amount, token units.
     */
    function pendingWithdrawals() external view returns (uint256);

    /**
     * @notice A withdrawal request.
     * @param id The request id.
     * @return The request; status NONE if it does not exist.
     */
    function withdrawalOf(bytes32 id) external view returns (WithdrawalRequest memory);

    /**
     * @notice A signer's highest authority over an account: MASTER if it is the master, MAIN if
     *         granted on the master's main account, SUB if granted on this subaccount only.
     * @param account The account key.
     * @param signer The signer.
     * @return The authority.
     */
    function authorityOf(bytes32 account, address signer) external view returns (Authority);

    /**
     * @notice The expiry of a delegate's grant on a scope, whether or not it is still active.
     * @param scope A master's main account or one of its subaccounts.
     * @param delegate The delegate.
     * @return The last timestamp the grant is active: 0 = no grant, type(uint64).max = no expiry.
     */
    function delegationExpiry(bytes32 scope, address delegate) external view returns (uint64);
}
