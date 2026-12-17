// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {PricingBase} from "./PricingBase.sol";
import {IAccountManager} from "./interfaces/IAccountManager.sol";
import {ILPEquity} from "./interfaces/ILPEquity.sol";
import {MarketQuote} from "./interfaces/IMargin.sol";
import {PriceBundle} from "./interfaces/IPricingBase.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";

/**
 * @notice The LP's equity door. Keepers push signed price bundles; each bundle's marks go
 *         to the registry, which revalues its book, and count toward a round. A round is
 *         complete once every listed market was counted inside the window, and certifies
 *         that every mark behind the book value is at least as fresh as the round's oldest
 *         bundle. The LP withdraws against its equity only on a complete round no older
 *         than maxAge; deposits take the AccountManager's own LP path and are never gated.
 */
contract LPEquity is PricingBase, ILPEquity {
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // account ledger
    IAccountManager public accountManager;
    // max spread of bundle timestamps inside one round, seconds
    uint64 public window;
    // max age of a complete round at withdrawal, seconds
    uint64 public maxAge;
    // the current round
    Round internal _round;
    // the round that last counted each market
    mapping(uint16 marketId => uint64) public roundSeen;

    /* ============================================================ */
    /* ================= Constructor & Initializer ================ */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes LPEquity.
     * @param owner_ The owner.
     * @param accountManager_ The account ledger.
     * @param marketRegistry_ The market registry.
     * @param pricingSigner_ The initial allowed price signer.
     * @param maxBundleAge_ The bundle freshness window, seconds.
     * @param window_ The max spread of bundle timestamps inside one round, seconds.
     * @param maxAge_ The max age of a complete round at withdrawal, seconds.
     */
    function initialize(
        address owner_,
        address accountManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_,
        uint64 window_,
        uint64 maxAge_
    ) external initializer {
        if (accountManager_ == address(0)) revert ZeroAddress();
        __PricingBase_init(owner_, marketRegistry_, pricingSigner_, maxBundleAge_);
        accountManager = IAccountManager(accountManager_);
        window = window_;
        maxAge = maxAge_;
        emit WindowSet(window_);
        emit MaxAgeSet(maxAge_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc ILPEquity
    function setWindow(uint64 window_) external onlySecurityAdmin {
        window = window_;
        emit WindowSet(window_);
    }

    /// @inheritdoc ILPEquity
    function setMaxAge(uint64 maxAge_) external onlySecurityAdmin {
        maxAge = maxAge_;
        emit MaxAgeSet(maxAge_);
    }

    /* ============================================================ */
    /* ================ External Functions ======================== */
    /* ============================================================ */

    /// @inheritdoc ILPEquity
    function pushMarks(PriceBundle calldata bundle) external onlyKeeper {
        uint256 count = bundle.quotes.length;
        if (count == 0) revert EmptyBundle();
        _verifyBundle(bundle);
        uint64 timestamp = bundle.timestamp;

        Round memory round = _round;
        if (round.id == 0 || round.complete || _outsideWindow(round, timestamp)) {
            if (round.id != 0 && !round.complete) emit RoundAbandoned(round.id, round.covered);
            round = Round({id: round.id + 1, oldest: timestamp, newest: timestamp, covered: 0, complete: false});
            emit RoundStarted(round.id, timestamp);
        } else {
            if (timestamp < round.oldest) round.oldest = timestamp;
            if (timestamp > round.newest) round.newest = timestamp;
        }

        for (uint256 i; i < count; ++i) {
            MarketQuote calldata px = bundle.quotes[i];
            // forge-lint: disable-next-line(reentrancy-no-eth,unused-return)
            marketRegistry.applyMark(px.marketId, _markOf(px, timestamp));
            if (roundSeen[px.marketId] != round.id) {
                roundSeen[px.marketId] = round.id;
                ++round.covered;
            }
        }

        if (round.covered == marketRegistry.listedCount()) {
            round.complete = true;
            emit RoundCompleted(round.id, round.oldest, round.covered);
        }
        _round = round;
        emit MarksPushed(++opSeq, round.id, timestamp, count);
    }

    /// @inheritdoc ILPEquity
    function withdraw(uint256 amount) external {
        if (msg.sender != accountManager.lp()) revert NotLP();
        if (halted) revert Halted();
        if (amount == 0) revert ZeroAmount();
        uint64 floor = completeAt();
        if (floor == 0 || block.timestamp - floor > maxAge) revert NoFreshRound(floor);

        int256 equity_ = equity();
        uint256 cap = _withdrawable(equity_);
        if (amount > cap) revert ExceedsWithdrawable(amount, cap);

        accountManager.withdrawFromLP(amount);
        emit LPWithdrawn(amount, equity_);
    }

    /* ============================================================ */
    /* ====================== View Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc ILPEquity
    function withdrawable() external view returns (uint256) {
        if (halted) return 0;
        uint64 floor = completeAt();
        if (floor == 0 || block.timestamp - floor > maxAge) return 0;
        return _withdrawable(equity());
    }

    /// @inheritdoc ILPEquity
    function currentRound() external view returns (Round memory) {
        return _round;
    }

    /// @inheritdoc ILPEquity
    function equity() public view returns (int256) {
        int256 balance = ScaleLib.toSignedWad(accountManager.balanceOf(accountManager.lpAccount()));
        return balance + CashLib.floorDiv(marketRegistry.bookValue(), marketRegistry.BOOK_SCALE().toInt256());
    }

    /// @inheritdoc ILPEquity
    function completeAt() public view returns (uint64) {
        Round storage round = _round;
        return round.complete ? round.oldest : 0;
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice True if a bundle timestamp cannot join the round without stretching the spread
     *         of its timestamps past the window.
     * @param round The open round.
     * @param timestamp The bundle timestamp.
     * @return True if the timestamp falls outside the round's window.
     */
    function _outsideWindow(Round memory round, uint64 timestamp) internal view returns (bool) {
        uint64 oldest = timestamp < round.oldest ? timestamp : round.oldest;
        uint64 newest = timestamp > round.newest ? timestamp : round.newest;
        return newest - oldest > window;
    }

    /**
     * @notice The LP's equity floored to token units, zero when it is not positive. The
     *         ledger balance does not bound it: a withdrawal above the balance takes the LP
     *         account negative against the gains the open book owes it.
     * @param equity_ The LP's equity, 1e18.
     * @return The withdrawable amount, token units.
     */
    function _withdrawable(int256 equity_) internal pure returns (uint256) {
        if (equity_ <= 0) return 0;
        return ScaleLib.toUnitsFloor(equity_.toUint256());
    }
}
