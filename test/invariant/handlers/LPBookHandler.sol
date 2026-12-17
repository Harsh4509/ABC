// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {LPEquity} from "src/LPEquity.sol";
import {MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    SignedFundingIntent,
    SignedRealizeIntent,
    SignedTradeIntent,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";
import {marketIds} from "../../helpers/AdminCalls.sol";
import {deployProxy} from "../../helpers/Proxies.sol";
import {RegistryViews} from "../../helpers/RegistryViews.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";

using RegistryViews for MarketRegistry;

/// @notice Invariant handler on the real stack with LPEquity wired in: one trader over three
///         cross subaccounts and two markets, the LP funded. MKT is quoted in USD
///         and MKT2 in a currency whose USD rate walks, so the book is revalued by rate moves too. Trades, price moves, keeper mark
///         pushes (fresh and stale), the four accrual entries, adjustments, splits, pauses, liquidations,
///         backstops, force closes, realizes and LP withdrawals interleave. Postconditions the fuzzer
///         would swallow are recorded in ghost flags and read by the invariant contract.
contract LPBookHandler is FullStackTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    uint64 internal constant WINDOW = 30;
    uint64 internal constant MAX_AGE = 300;
    uint96 internal constant MIN_SIZE = 1e15;

    LPEquity public lpEquity;
    bytes32[] public subs;
    uint16[] public markets;
    mapping(uint16 => uint256) public basePrices; // the handler's price per market at the listing scale
    mapping(uint16 => uint256) public fxOf; // the handler's USD value of one quote unit per market
    mapping(uint16 => uint64) public lastMarkAt; // ghost: the stored markAt last observed

    bool public violated;
    string public violationReason;

    // ghost counters of the success paths taken
    uint256 public tradesDone;
    uint256 public liquidationsDone;
    uint256 public backstopsDone;
    uint256 public forceClosesDone;
    uint256 public withdrawalsDone;
    uint256 public realizesDone;
    uint256 public roundsCompleted;

    constructor() {
        setUp();
        lpEquity = LPEquity(
            deployProxy(
                address(new LPEquity()),
                makeAddr("lpEquityProxyAdmin"),
                abi.encodeCall(
                    LPEquity.initialize,
                    (address(this), address(am), address(marketRegistry), signer, MAX_BUNDLE_AGE, WINDOW, MAX_AGE)
                )
            )
        );
        lpEquity.setKeeper(keeper, true);
        marketRegistry.setLPEquity(address(lpEquity));
        am.setLPEquity(address(lpEquity));

        subs.push(SUB);
        subs.push(SUB2);
        subs.push(_openSub(alice));
        markets.push(MKT);
        markets.push(MKT2);
        // A min size on every market is the mitigation for reverse-split dust (pinned in
        // test/audit/DustAfterReverseSplit.t.sol): without it a few-wei record floors to a zero
        // size and Margin.state reverts for its whole account. pushSplit keeps the split factor
        // within 1e15..1e21, so a record shrinks at most 1e6-fold after it trades and never
        // reaches zero from MIN_SIZE.
        marketRegistry.setSizeRules(MKT, 0, MIN_SIZE);
        marketRegistry.setSizeRules(MKT2, 0, MIN_SIZE);
        basePrices[MKT] = MARK;
        basePrices[MKT2] = 365e18;
        // MKT is quoted in USD; MKT2 is quoted in a currency whose rate walks, yen-like at start
        fxOf[MKT] = 1e18;
        fxOf[MKT2] = 1e36 / uint256(150e18);
    }

    /* ============================================================ */
    /* ================= Views for the invariants ================= */
    /* ============================================================ */

    function accountManager() external view returns (address) {
        return address(am);
    }

    function registry() external view returns (address) {
        return address(marketRegistry);
    }

    function positions() external view returns (address) {
        return address(positionManager);
    }

    function marginContract() external view returns (address) {
        return address(margin);
    }

    function collateral() external view returns (address) {
        return address(token);
    }

    function trader() external view returns (address) {
        return alice;
    }

    function subCount() external view returns (uint256) {
        return subs.length;
    }

    function marketCount() external view returns (uint256) {
        return markets.length;
    }

    /// @dev The handler's mark of a market at the current split scale.
    function markOf(uint16 market) public view returns (uint192) {
        return (basePrices[market] * 1e18 / marketRegistry.splitFactorOf(market)).toUint192();
    }

    /// @dev The handler's mark of a market in USD: what the operator passes with a rate entry.
    function usdMarkOf(uint16 market) public view returns (uint256) {
        return uint256(markOf(market)) * fxOf[market] / 1e18;
    }

    /// @dev One open-session price per market at the registry's stored marks and fx.
    function storedQuotes() public view returns (MarketQuote[] memory quotes) {
        quotes = new MarketQuote[](markets.length);
        for (uint256 i; i < markets.length; ++i) {
            uint192 mark = _storedMark(markets[i]);
            uint192 fx = marketRegistry.stateOf(markets[i]).fx;
            quotes[i] = MarketQuote({
                marketId: markets[i], mark: mark, exec: mark, fx: fx, fillDelta: 0, session: Session.OPEN
            });
        }
    }

    /* ============================================================ */
    /* ========================= Actions ========================== */
    /* ============================================================ */

    /// @notice Tops up the trader's main so collateral can follow intents into the subs.
    function fund(uint256 amount) external {
        _fund(alice, bound(amount, 1, 50_000e6));
    }

    /// @notice Adds to the LP's balance.
    function fundLP(uint256 amount) external {
        _fundLP(bound(amount, 1, 100_000e6));
    }

    /// @notice A market order on one sub and market at the current marks, carrying both
    ///         markets in the bundle, with collateral moving either way between the sub and
    ///         the main. Margin, cap and status refusals are expected.
    function trade(uint256 subSeed, bool useSecond, int256 sizeSeed, int256 collateralSeed, bool closeAll) external {
        bytes32 sub = subs[subSeed % subs.length];
        uint16 market = useSecond ? MKT2 : MKT;
        int256 size = closeAll ? CLOSE_ALL : bound(sizeSeed, -50e18, 50e18);
        if (size == 0) size = 1e18;
        int256 collateralDelta = closeAll ? int256(0) : bound(collateralSeed, -10_000e6, 10_000e6);

        if (collateralDelta != 0) _tryFund(sub, collateralDelta, _currentBundle());

        TradeIntent memory o = _intent(size);
        o.account = sub;
        o.marketId = market;
        o.sAtCreation = marketRegistry.splitFactorOf(market);
        uint256 fill = closeAll ? SignedMath.abs(_sizeOf(sub, market)) : SignedMath.abs(size);
        if (fill == 0) return;
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        PriceBundle memory b = _withFill(_currentBundle(), o, fill);
        vm.prank(keeper);
        try tradeExecutor.executeTradeIntent(si, b, _indexOf(market), _noCommission()) {
            ++tradesDone;
        } catch {}
        _observeMarkAt(market);
    }

    /// @notice Pulls every withdrawable unit of collateral out of one sub, leaving it at the
    ///         initial-margin edge.
    function withdrawMax(uint256 subSeed) external {
        bytes32 sub = subs[subSeed % subs.length];
        MarketQuote[] memory quotes = _currentQuotes();
        uint256 units = margin.withdrawable(sub, quotes);
        if (units == 0) return;
        _tryFund(sub, -int256(units), _signQuotes(quotes));
    }

    /// @notice A bounded random walk on the handler's price of one market, kept between one
    ///         cent and one million so the mark stays nonzero at every split scale.
    function movePrice(bool useSecond, uint256 seed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        uint256 current = basePrices[market];
        uint256 next = bound(seed, current * 92 / 100 + 1, current * 108 / 100 + 1);
        basePrices[market] = next < 1e16 ? 1e16 : next > 1e24 ? 1e24 : next;
    }

    /// @notice A bounded random walk on the USD value of MKT2's quote currency, between a
    ///         thousandth of a dollar and a hundred dollars per unit.
    function moveFx(uint256 seed) external {
        uint256 current = fxOf[MKT2];
        uint256 next = bound(seed, current * 92 / 100 + 1, current * 108 / 100 + 1);
        fxOf[MKT2] = next < 1e15 ? 1e15 : next > 1e20 ? 1e20 : next;
    }

    /// @notice The keeper pushes a bundle through LPEquity: one or both markets, at the current
    ///         timestamp or up to the bundle age in the past.
    function pushMarks(uint8 which, uint256 ageSeed) external {
        uint256 count = which % 3 == 2 ? 2 : 1;
        MarketQuote[] memory quotes = new MarketQuote[](count);
        if (count == 2) {
            quotes[0] = _quote(MKT);
            quotes[1] = _quote(MKT2);
        } else {
            quotes[0] = _quote(which % 2 == 0 ? MKT : MKT2);
        }
        uint64 ts = uint64(vm.getBlockTimestamp()) - uint64(bound(ageSeed, 0, MAX_BUNDLE_AGE));
        PriceBundle memory b = _signQuotesAt(quotes, ts);
        bool completeBefore = lpEquity.currentRound().complete;
        vm.prank(keeper);
        try lpEquity.pushMarks(b) {
            if (lpEquity.currentRound().complete && !completeBefore) ++roundsCompleted;
        } catch {
            _flag("pushMarks reverted on a well-formed bundle");
        }
        for (uint256 i; i < count; ++i) {
            _observeMarkAt(quotes[i].marketId);
        }
    }

    /// @notice One funding entry inside the caps, at the handler's mark in USD.
    function pushFunding(bool useSecond, int256 rateSeed, uint256 markupSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        IMarketRegistry.FundingUpdate[] memory updates = new IMarketRegistry.FundingUpdate[](1);
        updates[0] = IMarketRegistry.FundingUpdate(
            market, bound(rateSeed, -0.01e18, 0.01e18), bound(markupSeed, 0, 0.001e18), usdMarkOf(market)
        );
        marketRegistry.pushFunding(updates);
    }

    /// @notice One roll entry inside the market's cap either way.
    function pushRoll(bool useSecond, int256 amountSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        int256 cap = _perUnitCap(market, marketRegistry.accrualCapsOf(market).maxRollPerUnit);
        _pushRoll(market, bound(amountSeed, -cap, cap));
    }

    /// @notice One borrow entry inside the cap, at the handler's mark in USD.
    function pushBorrow(bool useSecond, int256 rateSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        _pushBorrow(market, bound(rateSeed, -0.01e18, 0), usdMarkOf(market));
    }

    /// @notice One dividend entry inside the market's cap and obeying the rule: longs at least
    ///         zero, the pair at most zero.
    function pushDividend(bool useSecond, uint256 longSeed, uint256 extraSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        uint256 cap = uint256(_perUnitCap(market, marketRegistry.accrualCapsOf(market).maxDivPerUnit));
        int256 long_ = int256(bound(longSeed, 0, cap));
        int256 short_ = -int256(bound(extraSeed, uint256(long_), cap));
        _pushDividend(market, long_, short_);
    }

    /// @notice One adjustment of either index by up to the market's dividend cap per base
    ///         unit either way, under a random target.
    function adjustAccrual(bool useSecond, int256 longSeed, int256 shortSeed, uint8 targetSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        int256 cap = _perUnitCap(market, marketRegistry.accrualCapsOf(market).maxDivPerUnit);
        int256 deltaLong = bound(longSeed, -cap, cap);
        int256 deltaShort = bound(shortSeed, -cap, cap);
        if (deltaLong == 0 && deltaShort == 0) return;
        IMarketRegistry.AccrualAdjustment[] memory adjustments = new IMarketRegistry.AccrualAdjustment[](1);
        adjustments[0] = IMarketRegistry.AccrualAdjustment(
            market, deltaLong, deltaShort, IMarketRegistry.AdjustmentTarget(targetSeed % 5), ""
        );
        marketRegistry.adjustAccruals(adjustments);
    }

    /// @notice A split at 0.5, 1.5, 2 or 3, kept within three orders of magnitude of the
    ///         listing scale.
    function pushSplit(bool useSecond, uint8 ratioSeed) external {
        uint16 market = useSecond ? MKT2 : MKT;
        uint256[4] memory ratios = [uint256(0.5e18), 1.5e18, 2e18, 3e18];
        uint256 ratio = ratios[ratioSeed % 4];
        uint256 next = uint256(marketRegistry.splitFactorOf(market)) * ratio / 1e18;
        if (next < 1e15 || next > 1e21) return;
        marketRegistry.pushSplit(market, ratio);
    }

    /// @notice Catches one record up on its split with a size-neutral touch at its entry.
    function catchUp(uint256 subSeed, bool useSecond) external {
        bytes32 sub = subs[subSeed % subs.length];
        uint16 market = useSecond ? MKT2 : MKT;
        (int256 size, uint256 entry) = positionManager.splitAdjustedPosition(sub, market);
        if (size == 0) return;
        int256 nudge = size > 0 ? -int256(1e15) : int256(1e15);
        _touchAt(sub, market, nudge, entry);
        _touchAt(sub, market, -nudge, entry);
    }

    /// @notice Realizes one record's pending cashflow with a size-neutral settle; refusals
    ///         (no position, nothing pending, paused market) are expected.
    function realize(uint256 subSeed, bool useSecond) external {
        bytes32 sub = subs[subSeed % subs.length];
        uint16 market = useSecond ? MKT2 : MKT;
        SignedRealizeIntent memory si = _signRealizeAs(TRADER_PK, _realizeIntentAs(sub, market));
        vm.prank(keeper);
        try tradeExecutor.executeRealizeIntent(si) {
            ++realizesDone;
        } catch {}
    }

    /// @notice Advances time by up to a bit more than the round's max age.
    function warp(uint256 seed) external {
        vm.warp(vm.getBlockTimestamp() + bound(seed, 1, MAX_AGE + 60));
    }

    /// @notice Pauses a market, or sets it back to active.
    function toggleStatus(bool useSecond) external {
        uint16 market = useSecond ? MKT2 : MKT;
        if (marketRegistry.statusOf(market) == IMarketRegistry.MarketStatus.PAUSED) {
            marketRegistry.setStatus(market, IMarketRegistry.MarketStatus.ACTIVE);
        } else {
            marketRegistry.pauseMarkets(marketIds(market));
        }
    }

    /// @notice Honest-keeper liquidation of a fuzzed fraction of one leg when the sub is
    ///         LIQUIDATABLE. The executor's own restored-or-improved proof gates success.
    function tryLiquidate(uint256 subSeed, uint256 fracSeed) external {
        bytes32 sub = subs[subSeed % subs.length];
        MarketQuote[] memory quotes = _currentQuotes();
        if (positionManager.countOf(sub) == 0) return;
        if (margin.classify(sub, quotes) != MarginState.LIQUIDATABLE) return;

        uint16[] memory held = positionManager.openMarketsOf(sub);
        uint16 market = held[fracSeed % held.length];
        (int256 size,) = positionManager.splitAdjustedPosition(sub, market);
        uint256 avail = size < 0 ? uint256(-size) : uint256(size);
        uint256 units = bound(fracSeed, avail / 2 + 1, avail);

        // the plan is the fill signed into the leg's entry, against the position
        quotes[market == MKT ? 0 : 1].fillDelta = size > 0 ? -int256(units) : int256(units);
        PriceBundle memory b = _signQuotes(quotes);
        vm.prank(keeper);
        try liquidationExecutor.liquidate(sub, b, _noCommission()) {
            ++liquidationsDone;
        } catch {}
        _observeMarkAt(market);
    }

    /// @notice Honest-keeper backstop when the sub is in BACKSTOP: every leg is open, so the
    ///         book must be left empty with a zero balance.
    function tryBackstop(uint256 subSeed) external {
        bytes32 sub = subs[subSeed % subs.length];
        MarketQuote[] memory quotes = _currentQuotes();
        if (positionManager.countOf(sub) == 0) return;
        if (margin.classify(sub, quotes) != MarginState.BACKSTOP) return;

        PriceBundle memory b = _signQuotes(quotes);
        vm.prank(keeper);
        try liquidationExecutor.backstopLiquidate(sub, b) {
            ++backstopsDone;
            if (am.balanceOf(sub) != 0) _flag("backstop left a balance");
            if (positionManager.countOf(sub) != 0) _flag("backstop left positions");
        } catch {
            _flag("backstop reverted while in BACKSTOP state");
        }
        _observeMarkAt(MKT);
        _observeMarkAt(MKT2);
    }

    /// @notice Force-closes one sub's leg on a paused market.
    function tryForceClose(uint256 subSeed, bool useSecond) external {
        bytes32 sub = subs[subSeed % subs.length];
        uint16 market = useSecond ? MKT2 : MKT;
        if (marketRegistry.statusOf(market) != IMarketRegistry.MarketStatus.PAUSED) return;
        (int256 size,) = positionManager.splitAdjustedPosition(sub, market);
        if (size == 0) return;

        PriceBundle memory b = _currentBundle();
        vm.prank(keeper);
        try liquidationExecutor.forceClose(sub, market, b, _indexOf(market)) {
            ++forceClosesDone;
            if (_sizeOf(sub, market) != 0) _flag("force close left the leg");
        } catch {
            _flag("force close reverted on a paused market");
        }
        _observeMarkAt(market);
    }

    /// @notice The LP asks for a bounded amount. It must go through exactly when a complete
    ///         round is fresh, the amount is within the floored equity and the escrow holds it;
    ///         the withdrawable view is zero without a fresh round.
    function lpWithdraw(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 1, 200_000e6);
        bool expected = amount <= lpEquity.withdrawable() && amount <= am.totalDeposits();

        uint256 before = token.balanceOf(lp);
        vm.prank(lp);
        try lpEquity.withdraw(amount) {
            ++withdrawalsDone;
            if (!expected) _flag("LP withdrawal went through without a fresh round or above the cap");
            if (token.balanceOf(lp) != before + amount) _flag("LP withdrawal paid the wrong amount");
        } catch {
            if (expected) _flag("LP withdrawal refused although the round was fresh and the amount within the cap");
        }
    }

    /* ============================================================ */
    /* ======================== Internals ========================= */
    /* ============================================================ */

    /// @dev Both markets at the handler's marks, open session.
    function _currentQuotes() internal view returns (MarketQuote[] memory quotes) {
        quotes = new MarketQuote[](2);
        quotes[0] = _quote(MKT);
        quotes[1] = _quote(MKT2);
    }

    function _currentBundle() internal view returns (PriceBundle memory) {
        return _signQuotes(_currentQuotes());
    }

    function _quote(uint16 market) internal view returns (MarketQuote memory) {
        uint192 mark = markOf(market);
        return MarketQuote({
            marketId: market, mark: mark, exec: mark, fx: uint192(fxOf[market]), fillDelta: 0, session: Session.OPEN
        });
    }

    /// @dev A market order on `sub` filled at `px` for both exec and mark, the other market at
    ///      its handler mark.
    function _touchAt(bytes32 sub, uint16 market, int256 size, uint256 px) internal {
        TradeIntent memory o = _intent(size);
        o.account = sub;
        o.marketId = market;
        o.sAtCreation = marketRegistry.splitFactorOf(market);
        MarketQuote[] memory quotes = _currentQuotes();
        uint32 idx = _indexOf(market);
        quotes[idx].mark = px.toUint192();
        quotes[idx].exec = px.toUint192();
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        PriceBundle memory b = _withFill(_signQuotes(quotes), o, SignedMath.abs(size));
        vm.prank(keeper);
        try tradeExecutor.executeTradeIntent(si, b, idx, _noCommission()) {} catch {}
        _observeMarkAt(market);
    }

    /// @dev The market's entry in the handler's two-market bundles.
    function _indexOf(uint16 market) internal view returns (uint32) {
        return market == MKT ? 0 : 1;
    }

    /// @dev Moves collateral between `sub` and its main through a funding intent; refusals are expected.
    function _tryFund(bytes32 sub, int256 amount, PriceBundle memory b) internal {
        SignedFundingIntent memory si = _signFundingAs(TRADER_PK, _fundingIntentAs(sub, amount));
        vm.prank(keeper);
        try tradeExecutor.executeFundingIntent(si, b) {} catch {}
    }

    function _sizeOf(bytes32 sub, uint16 market) internal view returns (int256) {
        (int256 size,) = positionManager.splitAdjustedPosition(sub, market);
        return size;
    }

    /// @dev The market's stored mark at the current split scale.
    function _storedMark(uint16 market) internal view returns (uint192) {
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(market);
        return uint192(uint256(s.markValue) / s.splitFactor);
    }

    /// @dev A market's roll or dividend bound: the cap fraction of its stored mark in USD, per
    ///      current unit.
    function _perUnitCap(uint16 market, uint256 fraction) internal view returns (int256) {
        uint256 usdMark = uint256(_storedMark(market)) * marketRegistry.stateOf(market).fx / 1e18;
        return int256(usdMark * fraction / 1e18);
    }

    /// @dev Records the stored markAt and flags if it ever moved backwards.
    function _observeMarkAt(uint16 market) internal {
        uint64 markedAt = marketRegistry.stateOf(market).markAt;
        if (markedAt < lastMarkAt[market]) _flag("stored markAt moved backwards");
        lastMarkAt[market] = markedAt;
    }

    function _flag(string memory reason) internal {
        violated = true;
        violationReason = reason;
    }
}
