// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {RoleBase} from "./RoleBase.sol";
import {IAccountManager, SubStatus} from "./interfaces/IAccountManager.sol";
import {IMargin, MarginSnapshot, MarginState, MarketQuote, Session} from "./interfaces/IMargin.sol";
import {IMarketRegistry} from "./interfaces/IMarketRegistry.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {CashLib} from "./libraries/CashLib.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";

/**
 * @notice The risk brain — view-only. Computes equity / IMR / open-leg MMR & BMR / reserve /
 *         closed gains against pricing-engine marks, classifies the four-state machine and
 *         caps liquidation penalties. Holds no funds and writes no state beyond wiring.
 *
 * Rounding is protocol-favor throughout: margin requirements round UP,
 * trader-credited PnL rounds DOWN, trader-owed PnL rounds UP in magnitude.
 *
 * Quote currency: marks, exec prices and entries are in each market's quote currency; the
 * bundle's fx turns a leg's UPnL and notional into USD (pnl = units × (mark − entry) × fx,
 * notional = units × mark × fx). A USD-quoted market signs fx = 1e18 and is unchanged.
 *
 * Session model: every leg is valued at the bundle mark with FULL UPnL — profit and loss both
 * count in equity — whatever its session. A CLOSED leg's mark is the frozen last-close and its
 * MMR is held aside as the `reserve`; every liquidation gate runs on free = equity − reserve vs
 * the OPEN-leg thresholds. A CLOSING or CLOSED leg's positive price gain is also summed into
 * `closedGains`: nobody can realize it until the market reopens, so the risk-add and
 * withdrawal gates count equity − closedGains against the full-book IMR. Pending accrual cash
 * is never part of it: it is determined cash the LP already owes, realizable in any session,
 * so it counts in full, both signs, like the balance. Implemented here ONCE so no part of the
 * system disagrees about health.
 *
 * Thresholds are PER-MARKET fractions of notional (MarketRegistry.riskParamsOf derives MMR and
 * BMR from IMR, so 0 < bmr ≤ mmr ≤ imr always holds), so account-level values are sums of per-market
 * terms — not global multiples of account IMR.
 */
contract Margin is IMargin, RoleBase {
    using SafeCast for int256;
    using SafeCast for uint256;
    using CashLib for uint256;

    /* ============================================================ */
    /* ===================== State Variables ====================== */
    /* ============================================================ */

    // account ledger
    IAccountManager public accountManager;
    // position manager
    IPositionManager public positionManager;
    // market registry
    IMarketRegistry public marketRegistry;

    /* ============================================================ */
    /* ================ Constructor & Initializer ================= */
    /* ============================================================ */

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the Margin contract.
     * @param owner_ The owner.
     * @param accountManager_ The account ledger.
     * @param positionManager_ The position manager.
     * @param marketRegistry_ The market registry.
     */
    function initialize(address owner_, address accountManager_, address positionManager_, address marketRegistry_)
        external
        initializer
    {
        __RoleBase_init(owner_);
        if (accountManager_ == address(0) || positionManager_ == address(0) || marketRegistry_ == address(0)) {
            revert ZeroAddress();
        }
        accountManager = IAccountManager(accountManager_);
        positionManager = IPositionManager(positionManager_);
        marketRegistry = IMarketRegistry(marketRegistry_);
        emit AccountManagerSet(accountManager_);
        emit PositionManagerSet(positionManager_);
        emit MarketRegistrySet(marketRegistry_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IMargin
    function setAccountManager(address accountManager_) external onlyOwner {
        if (accountManager_ == address(0)) revert ZeroAddress();
        accountManager = IAccountManager(accountManager_);
        emit AccountManagerSet(accountManager_);
    }

    /// @inheritdoc IMargin
    function setPositionManager(address positionManager_) external onlyOwner {
        if (positionManager_ == address(0)) revert ZeroAddress();
        positionManager = IPositionManager(positionManager_);
        emit PositionManagerSet(positionManager_);
    }

    /// @inheritdoc IMargin
    function setMarketRegistry(address marketRegistry_) external onlyOwner {
        if (marketRegistry_ == address(0)) revert ZeroAddress();
        marketRegistry = IMarketRegistry(marketRegistry_);
        emit MarketRegistrySet(marketRegistry_);
    }

    /* ============================================================ */
    /* ====================== View Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IMargin
    function classify(bytes32 account, MarketQuote[] calldata quotes) external view returns (MarginState) {
        return state(account, quotes).state;
    }

    /// @inheritdoc IMargin
    function withdrawable(bytes32 account, MarketQuote[] calldata quotes) external view returns (uint256) {
        MarginSnapshot memory s = state(account, quotes);
        if (s.spendable <= 0) return 0;
        // the ledger is token units: floor the wad headroom to units before comparing
        uint256 headroomUnits = ScaleLib.toUnitsFloor(s.spendable.toUint256());
        int256 balance = accountManager.balanceOf(account);
        if (balance <= 0) return 0;
        uint256 available = balance.toUint256();
        return headroomUnits < available ? headroomUnits : available;
    }

    /// @inheritdoc IMargin
    function capPenalty(
        uint256 rawPenalty,
        int256 freeBefore,
        uint256 mmrOpenBefore,
        int256 freeAfterCuts,
        uint256 mmrOpenAfter,
        uint256 bmrOpenAfter
    ) external pure returns (uint256 capped) {
        int256 mmrAfter = mmrOpenAfter.toInt256();
        int256 minFreeAfter;
        if (freeAfterCuts >= mmrAfter) {
            minFreeAfter = mmrAfter;
        } else if (mmrOpenBefore != 0 && freeAfterCuts * mmrOpenBefore.toInt256() > freeBefore * mmrAfter) {
            minFreeAfter = CashLib.floorDiv(freeBefore * mmrAfter, mmrOpenBefore.toInt256()) + 1;
            int256 bmrAfter = bmrOpenAfter.toInt256();
            if (minFreeAfter < bmrAfter) minFreeAfter = bmrAfter;
        } else {
            return 0;
        }
        int256 headroom = freeAfterCuts - minFreeAfter;
        uint256 h = headroom > 0 ? headroom.toUint256() : 0;
        capped = rawPenalty < h ? rawPenalty : h;
    }

    /**
     * @inheritdoc IMargin
     * @dev Iterates the positions, not the bundle, and finds each one's quote by binary search
     *      over the strictly ascending bundle. The running sums live in the returned memory struct
     *      so the loop stays inside the legacy-codegen stack budget.
     */
    function state(bytes32 account, MarketQuote[] calldata quotes) public view returns (MarginSnapshot memory s) {
        (SubStatus status, int256 balance) = accountManager.accountOf(account);
        if (status != SubStatus.OPEN) revert InactiveSubaccount();

        s.equity = ScaleLib.toSignedWad(balance);

        uint32 nextId; // strict-ascending cursor: marketId must be ≥ nextId ⇒ no duplicates
        uint256 n = quotes.length;
        for (uint256 i; i < n; ++i) {
            uint16 marketId = quotes[i].marketId;
            if (marketId < nextId) revert UnsortedBundle();
            nextId = uint32(marketId) + 1;
        }

        IPositionManager.OpenPosition[] memory open = positionManager.openPositionsOf(account);
        n = open.length;
        if (n != 0) {
            uint16[] memory ids = new uint16[](n);
            for (uint256 i; i < n; ++i) {
                ids[i] = open[i].marketId;
            }
            IMarketRegistry.RiskParams[] memory risk = marketRegistry.riskParamsFor(ids);
            for (uint256 i; i < n; ++i) {
                // completeness: every open position is covered by a mark
                _accumulateLeg(open[i], _quoteOf(quotes, ids[i]), risk[i], s);
            }
        }

        s.freeEquity = s.equity - s.reserve.toInt256();
        s.spendable = s.equity - s.closedGains.toInt256() - s.imr.toInt256();
        if (s.equity >= s.imr.toInt256()) s.state = MarginState.HEALTHY;
        // freeEquity ≥ MMR_open ⇔ eq ≥ full-book MMR (reserve is closed-leg MMR), so the
        // RESTRICTED boundary is the same number whether a session is open or closed.
        else if (s.freeEquity >= s.mmrOpen.toInt256()) s.state = MarginState.RESTRICTED;
        else if (s.freeEquity >= s.bmrOpen.toInt256()) s.state = MarginState.LIQUIDATABLE;
        else s.state = MarginState.BACKSTOP;
    }

    /* ============================================================ */
    /* ==================== Internal Functions ==================== */
    /* ============================================================ */

    /**
     * @dev One leg's contribution to state(). The leg's value — UPnL at the mark (the frozen
     *      last-close for a CLOSED leg) converted to USD at the quote's fx, plus pending accrual
     *      cash, unclamped, both signs, every session — goes into equity. fx is always the
     *      bundle's current fx, on a CLOSED leg too: its mark is frozen, its USD value is not.
     *      Notional, and with it every threshold term, is USD at the same fx. The per-market
     *      threshold terms are one notional ceil, then one ceil per fraction: an OPEN or
     *      CLOSING leg's MMR/BMR terms gate liquidations, a CLOSED leg's MMR term accrues to the
     *      reserve instead. A CLOSING or CLOSED leg with a positive UPnL adds that UPnL alone to
     *      closedGains: the pending accrual is realizable in any session, so it is spendable
     *      like the balance whatever its sign.
     *      0 < bmrFrac ≤ mmrFrac ≤ imrFrac (registry invariant) keeps term ordering, and sums
     *      of ordered terms keep BMR_open ≤ MMR_open and mmrOpen + reserve ≤ IMR.
     * @param position The open position, at the current split scale, with its pending accrual cash.
     * @param px The quote of the position's market.
     * @param risk The market's margin ratios.
     * @param s The snapshot whose running sums the leg is added to.
     */
    function _accumulateLeg(
        IPositionManager.OpenPosition memory position,
        MarketQuote calldata px,
        IMarketRegistry.RiskParams memory risk,
        MarginSnapshot memory s
    ) internal pure {
        int256 size = position.size;
        if (size == 0) revert MissingMark();

        if (px.fx == 0) revert ZeroFx(px.marketId);

        // UPnL in the quote currency, then in USD at the bundle's fx; accrual cash is USD already
        int256 upnl =
            CashLib.toUsd(CashLib.cash(size, int256(uint256(px.mark)) - position.entryPrice.toInt256()), px.fx);
        s.equity += upnl + position.pendingCashflow;
        if (px.session != Session.OPEN && upnl > 0) s.closedGains += upnl.toUint256();

        if (risk.imrFraction == 0) revert UnknownMarket(px.marketId);
        uint256 notional = CashLib.notionalUp(SignedMath.abs(size), px.mark, px.fx);
        s.imr += notional.fracUp(risk.imrFraction);
        if (px.session == Session.CLOSED) {
            s.reserve += notional.fracUp(risk.mmrFraction); // held aside — never gated on, never seized
        } else {
            s.mmrOpen += notional.fracUp(risk.mmrFraction);
            s.bmrOpen += notional.fracUp(risk.bmrFraction);
        }
    }

    /**
     * @dev The quote of `marketId` in a bundle strictly ascending by marketId. Reverts
     *      MissingMark when the bundle does not carry the market.
     * @param quotes The bundle quotes, strictly ascending by marketId.
     * @param marketId The market to find.
     * @return px The market's quote.
     */
    function _quoteOf(MarketQuote[] calldata quotes, uint16 marketId) internal pure returns (MarketQuote calldata px) {
        uint256 low;
        uint256 high = quotes.length;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            px = quotes[mid];
            uint16 id = px.marketId;
            if (id == marketId) return px;
            if (id < marketId) low = mid + 1;
            else high = mid;
        }
        revert MissingMark();
    }
}
