// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {RoleBase} from "./RoleBase.sol";
import {
    Authority,
    IAccountManager,
    MarginMode,
    SubStatus,
    TransferKind,
    WithdrawalStatus
} from "./interfaces/IAccountManager.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {AccountLib} from "./libraries/AccountLib.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";

/**
 * @title AccountManager
 * @notice The money contract: one collateral escrow and one internal ledger of token-unit balances.
 * @dev Upgradeable behind a TransparentUpgradeableProxy; upgrade authorization is handled by the
 *      proxy's ProxyAdmin, not by this implementation.
 */
contract AccountManager is IAccountManager, RoleBase {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;
    using AccountLib for address;
    using AccountLib for bytes32;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    uint256 public constant MAX_COMMISSION_RECIPIENTS = 4;
    // stored expiry of a grant without one
    uint64 private constant NO_EXPIRY = type(uint64).max;

    // collateral token; fixed per deployment, decimals == ScaleLib.DECIMALS
    address public collateralToken;
    // pauses deposits; LP top-ups are never blocked
    bool public depositsPaused;
    // trade executor: collateral moves and trade settlement
    address public tradeExecutor;
    // account executor: open, deposit, withdraw, close
    address public accountExecutor;
    // liquidation executor: liquidation settlement, seizure
    address public liquidationExecutor;
    // LP; its main account is the counterparty to all trades
    address public lp;
    // position manager, consulted on subaccount close
    address public positionManager;
    // deposits − paid withdrawals == escrowed token units == Σ ledger balances (signed) + pendingWithdrawals
    uint256 public totalDeposits;
    // balance and lifecycle status of each account
    mapping(bytes32 account => AccountRecord record) internal accounts;
    // next subaccount counter to allocate for each master (the low 88 bits of a subId)
    mapping(address master => uint96) public nextSubId;
    // LP equity: the only door that pays out of the LP account
    address public lpEquity;
    // delegation expiry (0 = not delegated, NO_EXPIRY = never expires)
    mapping(bytes32 scope => mapping(address delegate => uint64 expiresAt)) internal delegations;
    // escrowed amount of every PENDING request
    uint256 public pendingWithdrawals;
    // withdrawal requests, keyed by the requesting intent's EIP-712 digest
    mapping(bytes32 id => WithdrawalRequest request) internal withdrawals;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    /// @dev Restricts the function to the trade executor.
    modifier onlyTradeExecutor() {
        _checkTradeExecutor();
        _;
    }

    /// @dev Restricts the function to the account executor.
    modifier onlyAccountExecutor() {
        _checkAccountExecutor();
        _;
    }

    /// @dev Restricts the function to the liquidation executor.
    modifier onlyLiquidationExecutor() {
        _checkLiquidationExecutor();
        _;
    }

    /// @dev Restricts the function to LPEquity.
    modifier onlyLPEquity() {
        _checkLPEquity();
        _;
    }

    /// @dev Restricts the function to the trade executor and the liquidation executor.
    modifier onlyTradeOrLiquidationExecutor() {
        _checkTradeOrLiquidationExecutor();
        _;
    }

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the AccountManager.
     * @param owner_ The owner.
     * @param collateralToken_ The collateral token.
     */
    function initialize(address owner_, address collateralToken_) external initializer {
        __RoleBase_init(owner_);
        _setCollateralToken(collateralToken_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IAccountManager
    function setTradeExecutor(address tradeExecutor_) external onlyOwner {
        if (tradeExecutor_ == address(0)) revert ZeroAddress();
        tradeExecutor = tradeExecutor_;
        emit TradeExecutorSet(tradeExecutor_);
    }

    /// @inheritdoc IAccountManager
    function setAccountExecutor(address accountExecutor_) external onlyOwner {
        if (accountExecutor_ == address(0)) revert ZeroAddress();
        accountExecutor = accountExecutor_;
        emit AccountExecutorSet(accountExecutor_);
    }

    /// @inheritdoc IAccountManager
    function setLiquidationExecutor(address liquidationExecutor_) external onlyOwner {
        if (liquidationExecutor_ == address(0)) revert ZeroAddress();
        liquidationExecutor = liquidationExecutor_;
        emit LiquidationExecutorSet(liquidationExecutor_);
    }

    /// @inheritdoc IAccountManager
    // forge-lint: disable-next-line(missing-zero-check)
    function setLP(address lp_) external onlyOwner {
        // a master that ever opened a subaccount has nextSubId above 1; the LP's own main sets 1
        if (nextSubId[lp_] > 1) revert LPHasSubaccounts(lp_);
        _rotateSpecialAccount(lp, lp_);
        lp = lp_;
        emit LPSet(lp_);
    }

    /// @inheritdoc IAccountManager
    function setLPEquity(address lpEquity_) external onlyOwner {
        if (lpEquity_ == address(0)) revert ZeroAddress();
        lpEquity = lpEquity_;
        emit LPEquitySet(lpEquity_);
    }

    /// @inheritdoc IAccountManager
    function setPositionManager(address positionManager_) external onlyOwner {
        if (positionManager_ == address(0)) revert ZeroAddress();
        positionManager = positionManager_;
        emit PositionManagerSet(positionManager_);
    }

    /// @inheritdoc IAccountManager
    function setDepositsPaused(bool paused) external onlyRiskAdmin {
        depositsPaused = paused;
        emit DepositsPausedSet(paused);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    // ── account executor ──

    /// @inheritdoc IAccountManager
    function openSubaccountFor(address master, MarginMode mode) external onlyAccountExecutor returns (uint96 subId) {
        if (master == lp) revert CannotOpenSubaccountForLP();
        _openMainIfNeeded(master, true);
        subId = _openSub(master, mode);
    }

    /// @inheritdoc IAccountManager
    function depositWithOptionalPermit(address payer, bytes32 main, uint256 amount, bytes calldata permit)
        external
        onlyAccountExecutor
    {
        if (depositsPaused) revert DepositsPaused();
        if (amount == 0) revert ZeroAmount();
        if (!main.isMain()) revert NotMainAccount(main);
        address master = main.getMaster();
        if (master == lp) revert CannotDepositToSpecialAccount();
        if (accounts[main].status == SubStatus.NONE) {
            if (payer != master) revert AccountNotActive(master, AccountLib.MAIN_SUBID);
            _openMainIfNeeded(master, true);
        }
        if (permit.length != 0) {
            (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(permit, (uint256, uint8, bytes32, bytes32));
            // forge-lint: disable-next-line(reentrancy-no-eth)
            try IERC20Permit(collateralToken).permit(payer, address(this), amount, deadline, v, r, s) {} catch {}
        }
        _pull(payer, amount);
        accounts[main].balance += amount.toInt256().toInt128();
        emit Deposit(main, payer, amount);
    }

    /// @inheritdoc IAccountManager
    function requestWithdrawalFor(bytes32 account, uint256 amount, bytes32 id) external onlyAccountExecutor {
        if (!account.isMain()) revert NotMainAccount(account);
        address master = account.getMaster();
        if (master == lp) revert CannotWithdrawFromLP();
        _requireActive(account);
        if (amount == 0) revert ZeroAmount();
        _requireBalance(account, amount);
        WithdrawalRequest storage request = withdrawals[id];
        if (request.status != WithdrawalStatus.NONE) revert WithdrawalExists(id);
        accounts[account].balance -= amount.toInt256().toInt128();
        pendingWithdrawals += amount;
        request.master = master;
        request.status = WithdrawalStatus.PENDING;
        request.amount = amount;
        emit WithdrawalRequested(id, account, amount);
    }

    /// @inheritdoc IAccountManager
    function payWithdrawal(bytes32 id) external onlyAccountExecutor {
        WithdrawalRequest storage request = withdrawals[id];
        WithdrawalStatus status = request.status;
        if (status != WithdrawalStatus.PENDING) revert InvalidWithdrawalStatus(id, status);
        request.status = WithdrawalStatus.PAID;
        (address master, uint256 amount) = (request.master, request.amount);
        uint256 deposits = totalDeposits;
        if (deposits < amount) revert InsufficientLiquidity(amount, deposits);
        pendingWithdrawals -= amount;
        totalDeposits = deposits - amount;
        emit WithdrawalPaid(id, master, amount);
        IERC20(collateralToken).safeTransfer(master, amount);
    }

    /// @inheritdoc IAccountManager
    function setDelegateFor(bytes32 scope, address delegate, bool allowed, uint64 until) external onlyAccountExecutor {
        address master = scope.getMaster();
        if (delegate == address(0)) revert ZeroAddress();
        if (delegate == master) revert SelfDelegation();
        uint64 expiresAt;
        if (allowed) {
            if (master == lp) revert CannotDelegateSpecialAccount();
            if (scope.isMain()) _openMainIfNeeded(master, true);
            else _requireActive(scope);
            if (until != 0 && until < block.timestamp) revert InvalidDelegationExpiry(until);
            expiresAt = until == 0 ? NO_EXPIRY : until;
        }
        delegations[scope][delegate] = expiresAt;
        emit DelegateSet(scope, delegate, expiresAt);
    }

    /// @inheritdoc IAccountManager
    function closeSubaccount(bytes32 account) external onlyAccountExecutor {
        if (account.isMain()) revert CannotCloseMainAccount();
        (address master, uint96 subId) = (account.getMaster(), account.getSubId());
        if (!_isActive(account)) revert AccountNotActive(master, subId);
        uint256 positions = IPositionManager(positionManager).countOf(account);
        if (positions != 0) revert AccountHasPositions(master, subId, positions);
        int256 bal = accounts[account].balance;
        if (bal < 0) revert AccountInDebt(account, (-bal).toUint256());
        if (bal > 0) _ledgerTransfer(account, account.getMain(), bal.toUint256(), TransferKind.MARGIN);
        accounts[account].status = SubStatus.CLOSED;
        emit SubaccountClosed(account);
    }

    // ── trade executor ──

    /// @inheritdoc IAccountManager
    function moveFor(bytes32 from, bytes32 to, uint256 amount) external onlyTradeExecutor {
        if (from.getMaster() != to.getMaster()) revert CrossMasterMove(from, to);
        _requireActive(from);
        _requireActive(to);
        _requireBalance(from, amount);
        _ledgerTransfer(from, to, amount, TransferKind.MARGIN);
    }

    /// @inheritdoc IAccountManager
    function applyProfit(bytes32 account, uint256 amount) external onlyTradeOrLiquidationExecutor {
        _requireActive(account);
        _ledgerTransfer(lpAccount(), account, amount, TransferKind.PNL);
    }

    /// @inheritdoc IAccountManager
    function applyLoss(bytes32 account, uint256 amount) external onlyTradeOrLiquidationExecutor {
        _requireActive(account);
        _ledgerTransfer(account, lpAccount(), amount, TransferKind.PNL);
    }

    /// @inheritdoc IAccountManager
    function chargeCommission(bytes32 account, uint256 amount, CommissionShare[] calldata shares)
        external
        onlyTradeOrLiquidationExecutor
        returns (uint256 paid)
    {
        _requireActive(account);
        uint256 count = shares.length;
        if (count == 0 || count > MAX_COMMISSION_RECIPIENTS) revert InvalidCommissionShares();

        address lp_ = lp;
        uint256 shareSum;
        for (uint256 i; i < count; ++i) {
            CommissionShare calldata entry = shares[i];
            if (entry.recipient == lp_ || accounts[entry.recipient.mainOf()].status != SubStatus.OPEN) {
                revert InvalidCommissionRecipient(entry.recipient);
            }
            if (entry.share == 0) revert InvalidCommissionShares();
            shareSum += entry.share;
            uint256 part = CashLib.fracDown(amount, entry.share);
            paid += part;
            _ledgerTransfer(account, entry.recipient.mainOf(), part, TransferKind.COMMISSION);
        }
        if (shareSum != CashLib.WAD) revert InvalidCommissionShares();
    }

    // ── liquidation executor ──

    /// @inheritdoc IAccountManager
    function chargePenalty(bytes32 account, uint256 amount) external onlyLiquidationExecutor {
        _requireActive(account);
        _ledgerTransfer(account, lpAccount(), amount, TransferKind.PENALTY);
    }

    /// @inheritdoc IAccountManager
    function seizeToLP(bytes32 account, uint256 amount) external onlyLiquidationExecutor {
        _requireActive(account);
        bytes32 lpAccount_ = lpAccount();
        _requireBalance(account, amount);
        _ledgerTransfer(account, lpAccount_, amount, TransferKind.SEIZURE);
    }

    /// @inheritdoc IAccountManager
    function writeOffDebtIfFlat(bytes32 account) external onlyLiquidationExecutor {
        int256 bal = accounts[account].balance;
        if (bal >= 0) return;
        if (IPositionManager(positionManager).countOf(account) != 0) return;
        _ledgerTransfer(lpAccount(), account, (-bal).toUint256(), TransferKind.BAD_DEBT);
    }

    // ── LP ──

    /// @inheritdoc IAccountManager
    function depositFromLP(uint256 amount) external {
        if (msg.sender != lp) revert NotLP();
        bytes32 lpAccount_ = lp.mainOf();
        _pull(msg.sender, amount);
        accounts[lpAccount_].balance += amount.toInt256().toInt128();
        emit Deposit(lpAccount_, msg.sender, amount);
    }

    /// @inheritdoc IAccountManager
    function withdrawFromLP(uint256 amount) external onlyLPEquity {
        if (amount == 0) revert ZeroAmount();
        address lp_ = lp;
        bytes32 lpAccount_ = lpAccount();
        uint256 deposits = totalDeposits;
        uint256 free = deposits - pendingWithdrawals;
        if (free < amount) revert InsufficientLiquidity(amount, free);
        accounts[lpAccount_].balance -= amount.toInt256().toInt128();
        totalDeposits = deposits - amount;
        emit LPWithdrawal(lpAccount_, lp_, amount);
        IERC20(collateralToken).safeTransfer(lp_, amount);
    }

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /// @inheritdoc IAccountManager
    function balanceOf(bytes32 account) external view returns (int256) {
        return accounts[account].balance;
    }

    /// @inheritdoc IAccountManager
    function mainBalanceOf(address master) external view returns (int256) {
        return accounts[master.mainOf()].balance;
    }

    /// @inheritdoc IAccountManager
    function subStatusOf(bytes32 account) external view returns (SubStatus) {
        return accounts[account].status;
    }

    /// @inheritdoc IAccountManager
    function accountOf(bytes32 account) external view returns (SubStatus status, int256 balance) {
        AccountRecord storage record = accounts[account];
        return (record.status, record.balance);
    }

    /// @inheritdoc IAccountManager
    function modeOf(bytes32 account) external pure returns (MarginMode) {
        return account.getMode();
    }

    /// @inheritdoc IAccountManager
    function authorityOf(bytes32 account, address signer) external view returns (Authority) {
        address master = account.getMaster();
        if (signer == master) return Authority.MASTER;
        if (_isDelegationActive(delegations[master.mainOf()][signer])) return Authority.MAIN;
        if (_isDelegationActive(delegations[account][signer])) return Authority.SUB;
        return Authority.NONE;
    }

    /// @inheritdoc IAccountManager
    function delegationExpiry(bytes32 scope, address delegate) external view returns (uint64) {
        return delegations[scope][delegate];
    }

    /// @inheritdoc IAccountManager
    function withdrawalOf(bytes32 id) external view returns (WithdrawalRequest memory) {
        return withdrawals[id];
    }

    /// @inheritdoc IAccountManager
    function lpAccount() public view returns (bytes32) {
        address lp_ = lp;
        if (lp_ == address(0)) revert LPNotSet();
        return lp_.mainOf();
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /// @dev Reverts unless the caller is the trade executor.
    function _checkTradeExecutor() internal view {
        if (msg.sender != tradeExecutor) revert NotTradeExecutor();
    }

    /// @dev Reverts unless the caller is the account executor.
    function _checkAccountExecutor() internal view {
        if (msg.sender != accountExecutor) revert NotAccountExecutor();
    }

    /// @dev Reverts unless the caller is the liquidation executor.
    function _checkLiquidationExecutor() internal view {
        if (msg.sender != liquidationExecutor) revert NotLiquidationExecutor();
    }

    /// @dev Reverts unless the caller is LPEquity.
    function _checkLPEquity() internal view {
        if (msg.sender != lpEquity) revert NotLPEquity();
    }

    /// @dev Reverts unless the caller is the trade executor or the liquidation executor.
    function _checkTradeOrLiquidationExecutor() internal view {
        if (msg.sender != tradeExecutor && msg.sender != liquidationExecutor) revert NotTradeOrLiquidationExecutor();
    }

    /**
     * @notice True if the account is OPEN.
     * @param account The account key.
     * @return True if the status is OPEN.
     */
    function _isActive(bytes32 account) internal view returns (bool) {
        return accounts[account].status == SubStatus.OPEN;
    }

    /**
     * @notice True if a delegation exists and has not expired: active up to and including expiresAt.
     * @param expiresAt The delegation's stored expiry.
     * @return True if the delegation is active.
     */
    function _isDelegationActive(uint64 expiresAt) internal view returns (bool) {
        return expiresAt != 0 && block.timestamp <= expiresAt;
    }

    /**
     * @notice Moves `amount` from `from` to `to`.
     * @param from The account to debit.
     * @param to The account to credit.
     * @param amount The amount to move, token units; zero moves nothing.
     * @param kind Why the balance moves.
     */
    function _ledgerTransfer(bytes32 from, bytes32 to, uint256 amount, TransferKind kind) private {
        if (amount == 0) return;
        int128 signed = amount.toInt256().toInt128();
        accounts[from].balance -= signed;
        accounts[to].balance += signed;
        emit LedgerTransfer(from, to, kind, amount);
    }

    /**
     * @notice Reverts unless the account's balance covers `amount`.
     * @param account The account to debit.
     * @param amount The amount to debit, token units.
     */
    function _requireBalance(bytes32 account, uint256 amount) private view {
        int256 bal = accounts[account].balance;
        if (bal < amount.toInt256()) revert InsufficientBalance(account, amount, bal);
    }

    /**
     * @notice Migrates the LP account's balance when the LP address rotates: the LP
     *         address derives the account key, so the old key's balance, negative included, moves
     *         to the new key and settlement never runs against a stranded balance.
     * @param oldAddr The current address.
     * @param newAddr The new address; address(0) clears it and requires an empty balance.
     */
    function _rotateSpecialAccount(address oldAddr, address newAddr) private {
        if (oldAddr == newAddr) return;
        if (newAddr != address(0)) _openMainIfNeeded(newAddr, false);
        if (oldAddr == address(0)) return;
        bytes32 oldAccount = oldAddr.mainOf();
        int256 bal = accounts[oldAccount].balance;
        if (bal != 0) {
            if (newAddr == address(0)) revert AccountNotEmpty(oldAddr, 0, bal);
            bytes32 newAccount = newAddr.mainOf();
            if (bal > 0) _ledgerTransfer(oldAccount, newAccount, bal.toUint256(), TransferKind.LP_ROTATION);
            else _ledgerTransfer(newAccount, oldAccount, (-bal).toUint256(), TransferKind.LP_ROTATION);
        }
    }

    /**
     * @notice Reverts unless the account is OPEN.
     * @param account The account key.
     */
    function _requireActive(bytes32 account) private view {
        if (!_isActive(account)) {
            revert AccountNotActive(account.getMaster(), account.getSubId());
        }
    }

    /**
     * @notice Lazily opens the main account (subId 0) of a master, optionally together with its
     *         first subaccount: CROSS, counter 1.
     * @param master The master address.
     * @param withFirstSub True to open the first subaccount with the main; false for the LP,
     *        which only holds a balance on the main.
     * @return main The main account key.
     */
    function _openMainIfNeeded(address master, bool withFirstSub) private returns (bytes32 main) {
        main = master.mainOf();
        if (accounts[main].status == SubStatus.NONE) {
            accounts[main].status = SubStatus.OPEN;
            nextSubId[master] = 1;
            emit SubaccountOpened(main);
            if (withFirstSub) _openSub(master, MarginMode.CROSS);
        }
    }

    /**
     * @notice Opens the master's next subaccount in the given margin mode.
     * @param master The master address; its main is open.
     * @param mode The margin mode, immutable for the subaccount's life.
     * @return subId The allocated subaccount id.
     */
    function _openSub(address master, MarginMode mode) private returns (uint96 subId) {
        uint96 counter = nextSubId[master];
        nextSubId[master] = counter + 1;
        subId = AccountLib.toSubId(mode, uint256(counter).toUint88());
        bytes32 account = master.toAccount(subId);
        accounts[account].status = SubStatus.OPEN;
        emit SubaccountOpened(account);
    }

    /**
     * @notice Validates and sets the collateral token.
     * @dev The ledger is denominated in token units, so the token's decimals must match the
     *      compile-time scale every consumer converts with. The token is fixed per deployment;
     *      changing it is an upgrade (new ScaleLib constant if decimals differ, reinitializer).
     * @param collateralToken_ The collateral token address.
     */
    function _setCollateralToken(address collateralToken_) private {
        if (collateralToken_ == address(0)) revert ZeroAddress();
        uint8 decimals = IERC20Metadata(collateralToken_).decimals();
        if (decimals != ScaleLib.DECIMALS) revert UnsupportedDecimals(decimals);
        collateralToken = collateralToken_;
        emit CollateralTokenSet(collateralToken_);
    }

    /**
     * @notice Pulls collateral from `from` into the escrow.
     * @param from The token holder; must have approved this contract.
     * @param amount The amount to pull, token units.
     */
    function _pull(address from, uint256 amount) private {
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        IERC20(collateralToken).safeTransferFrom(from, address(this), amount);
        totalDeposits += amount;
    }
}
