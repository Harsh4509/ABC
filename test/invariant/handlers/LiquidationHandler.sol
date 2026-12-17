// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";

import {AccountManager} from "src/AccountManager.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {IAccountManager, MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {Commission} from "src/interfaces/IExecutorBase.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {BundleLib} from "../../helpers/BundleLib.sol";
import {RiskShapeLib} from "../../helpers/RiskShapeLib.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockMarketRegistry} from "../../mocks/MockMarketRegistry.sol";
import {MockPositionManager} from "../../mocks/MockPositionManager.sol";

/// @notice Invariant handler: drives one trader through funding, position changes, price
///         moves, accrual drift and honest-keeper liquidations. Violations of success-path
///         postconditions are recorded in ghost flags (asserts would be swallowed by
///         fail_on_revert = false) and checked by the invariant contract.
contract LiquidationHandler is CommonBase, StdUtils {
    using SafeCast for int256;
    using SafeCast for uint256;

    uint16 internal constant BTC = 1;
    uint16 internal constant ETH = 2;

    AccountManager public am;
    MockPositionManager public pm;
    Margin public margin;
    LiquidationExecutor public executor;
    address public keeper;
    uint256 internal signerPk;

    address public trader = address(0xA11);
    uint96 public subCounter;
    bytes32[] public allSubs;
    mapping(uint16 => uint192) public marks; // current fuzzed marks, quote currency
    mapping(uint16 => uint192) public fxs; // current fuzzed USD value of one quote unit
    mapping(uint16 => Session) public sessions;

    bool public violated;
    string public violationReason;

    constructor(
        AccountManager am_,
        MockPositionManager pm_,
        Margin margin_,
        LiquidationExecutor executor_,
        address keeper_,
        uint256 signerPk_
    ) {
        am = am_;
        pm = pm_;
        margin = margin_;
        executor = executor_;
        keeper = keeper_;
        signerPk = signerPk_;
        marks[BTC] = 50_000e18;
        marks[ETH] = 3000e18;
        // BTC is quoted in USD; ETH stands in for a market quoted in a currency that walks
        fxs[BTC] = 1e18;
        fxs[ETH] = uint192(1e36 / uint256(150e18));
        allSubs.push(_openSub());
    }

    // ── views for the invariant contract ──
    function currentSub() public view returns (bytes32) {
        return _acct(subCounter);
    }

    function subCount() external view returns (uint256) {
        return allSubs.length;
    }

    function buildQuotes() public view returns (MarketQuote[] memory quotes) {
        bytes32 s = currentSub();
        uint256 n;
        MarketQuote[] memory tmp = new MarketQuote[](2);
        if (pm.sizeOf(s, BTC) != 0) {
            tmp[n++] = MarketQuote({
                marketId: BTC, mark: marks[BTC], exec: marks[BTC], fx: fxs[BTC], fillDelta: 0, session: sessions[BTC]
            });
        }
        if (pm.sizeOf(s, ETH) != 0) {
            tmp[n++] = MarketQuote({
                marketId: ETH, mark: marks[ETH], exec: marks[ETH], fx: fxs[ETH], fillDelta: 0, session: sessions[ETH]
            });
        }
        quotes = new MarketQuote[](n);
        for (uint256 i; i < n; ++i) {
            quotes[i] = tmp[i];
        }
    }

    // ── actions ──
    /// Allowance-funded deposit into the trader's main (zeroed permit swallowed by the
    /// try/catch), allocated to the current sub through the trade-door role.
    function fund(uint256 amount) external {
        uint256 units = bound(amount, 1, 1e12); // a deposit must be nonzero
        MockERC20 token = MockERC20(am.collateralToken());
        token.mint(trader, units);
        vm.prank(trader);
        token.approve(address(am), units);
        vm.prank(am.accountExecutor());
        am.depositWithOptionalPermit(trader, _acct(0), units, "");
        vm.prank(am.tradeExecutor());
        am.moveFor(_acct(0), currentSub(), units);
    }

    function fundLPBuffer(uint256 amount) external {
        uint256 units = bound(amount, 0, 1e12);
        MockERC20 token = MockERC20(am.collateralToken());
        address lp = am.lp();
        token.mint(lp, units);
        vm.startPrank(lp);
        token.approve(address(am), units);
        am.depositFromLP(units);
        vm.stopPrank();
    }

    function openPosition(bool useEth, bool isLong, uint256 magSeed, uint256 entrySeed) external {
        bytes32 s = currentSub();
        uint16 m = useEth ? ETH : BTC;
        if (pm.sizeOf(s, m) != 0) return; // one net position per market
        uint256 mag = bound(magSeed, 1e15, 1e22);
        uint128 entry = bound(entrySeed, uint256(marks[m]) / 2, uint256(marks[m]) * 2).toUint128();
        pm.setPosition(s, m, isLong ? mag.toInt256().toInt128() : -mag.toInt256().toInt128(), entry);
    }

    function movePrice(bool useEth, uint256 markSeed) external {
        uint16 m = useEth ? ETH : BTC;
        marks[m] = bound(markSeed, uint256(marks[m]) / 2 + 1, uint256(marks[m]) * 2).toUint192();
    }

    /// The quote currency of ETH moves against USD, on an open or a closed session alike.
    function moveFx(uint256 fxSeed) external {
        uint256 next = bound(fxSeed, uint256(fxs[ETH]) / 2 + 1, uint256(fxs[ETH]) * 2);
        fxs[ETH] = (next < 1e14 ? 1e14 : next > 1e21 ? 1e21 : next).toUint192();
    }

    function toggleSession(bool useEth) external {
        uint16 m = useEth ? ETH : BTC;
        sessions[m] = Session((uint8(sessions[m]) + 1) % 3); // OPEN -> CLOSING -> CLOSED -> OPEN
    }

    /// The risk admin retunes a market's MMR and BMR factors mid-sequence at its current IMR, equal
    /// ratios included, so open books get re-gated under collapsed bands.
    function setRiskFactors(bool useEth, uint256 riskSeed) external {
        uint16 m = useEth ? ETH : BTC;
        MockMarketRegistry mr = MockMarketRegistry(address(executor.marketRegistry()));
        (, uint64 mmrFactor, uint64 bmrFactor) = RiskShapeLib.factorsFrom(riskSeed);
        uint64 imr = uint64(mr.imrFraction(m));
        (uint64 mmr, uint64 bmr) = RiskShapeLib.fractions(imr, mmrFactor, bmrFactor);
        mr.setMarket(m, imr, mmr, bmr, mr.liqPenaltyOf(m));
    }

    function accrue(bool useEth, int256 cashSeed) external {
        bytes32 s = currentSub();
        uint16 m = useEth ? ETH : BTC;
        if (pm.sizeOf(s, m) == 0) return;
        pm.setPending(s, m, bound(cashSeed, -1e22, 1e22));
    }

    /// Honest-keeper normal liquidation: closes a fuzzed fraction of the biggest-loss leg,
    /// escalating to a full flatten. Reverts are tolerated (bad zone / undersized plan).
    function tryLiquidate(uint256 fracSeed) external {
        bytes32 s = currentSub();
        MarketQuote[] memory quotes = buildQuotes();
        if (quotes.length == 0) return;
        if (margin.classify(s, quotes) != MarginState.LIQUIDATABLE) return;

        // pick the first reducible (open-session) leg; skip if none
        uint256 idx = type(uint256).max;
        for (uint256 i; i < quotes.length; ++i) {
            if (quotes[i].session != Session.CLOSED) {
                idx = i;
                break;
            }
        }
        if (idx == type(uint256).max) return;
        uint16 m = quotes[idx].marketId;
        int256 size = pm.sizeOf(s, m);
        uint256 units = bound(fracSeed, _abs(size) / 2 + 1, _abs(size)); // half .. full flatten

        // the plan is the fill signed into the leg's entry, against the position
        quotes[idx].fillDelta = size > 0 ? -int256(units) : int256(units);
        PriceBundle memory b = _sign(quotes);

        MarginSnapshot memory snap = margin.state(s, quotes);
        int256 eq0 = snap.equity;
        uint256 mmr0 = snap.mmrOpen;
        uint256 rsv0 = snap.reserve;
        vm.prank(keeper);
        try executor.liquidate(s, b, Commission(0, new IAccountManager.CommissionShare[](0))) {
            MarginSnapshot memory snap2 = margin.state(s, buildQuotes());
            int256 eq1 = snap2.equity;
            uint256 mmr1 = snap2.mmrOpen;
            uint256 rsv1 = snap2.reserve;
            int256 free1 = eq1 - rsv1.toInt256();
            int256 free0 = eq0 - rsv0.toInt256();
            bool restored = free1 >= mmr1.toInt256();
            bool improved = free1 * mmr0.toInt256() > free0 * mmr1.toInt256();
            if (!restored && !improved) _flag("liquidate success neither restored nor improved");
        } catch {}
    }

    /// Honest-keeper backstop: closes the OPEN legs; a fully-flattened book must be left empty
    /// (then a fresh sub spins up). The subaccount stays OPEN.
    function tryBackstop() external {
        bytes32 s = currentSub();
        MarketQuote[] memory quotes = buildQuotes();
        if (margin.classify(s, quotes) != MarginState.BACKSTOP) return;

        uint256 openLegs;
        for (uint256 i; i < quotes.length; ++i) {
            if (quotes[i].session != Session.CLOSED) ++openLegs;
        }
        if (openLegs == 0) return; // 100%-closed book waits for reopen (NothingToBackstop)
        bool fullWipe = openLegs == quotes.length;

        PriceBundle memory b = _sign(quotes);
        vm.prank(keeper);
        try executor.backstopLiquidate(s, b) {
            if (am.subStatusOf(s) != SubStatus.OPEN) _flag("backstop closed the sub");
            if (fullWipe) {
                if (am.balanceOf(s) != 0) _flag("backstop left a balance");
                if (pm.countOf(s) != 0) _flag("backstop left positions");
                // spin up the next subaccount for further actions
                allSubs.push(_openSub());
            } else {
                if (pm.countOf(s) != quotes.length - openLegs) _flag("backstop touched a closed leg");
            }
        } catch {
            _flag("backstop reverted while in BACKSTOP state");
        }
    }

    // ── internals ──
    function _sign(MarketQuote[] memory quotes) internal view returns (PriceBundle memory b) {
        uint64 ts = vm.getBlockTimestamp().toUint64();
        bytes32 digest = BundleLib.digest(quotes, ts, address(executor.marketRegistry()), block.chainid);
        (uint8 v, bytes32 r, bytes32 sVal) = vm.sign(signerPk, digest);
        b = PriceBundle({quotes: quotes, timestamp: ts, sig: abi.encodePacked(r, sVal, v)});
    }

    function _acct(uint96 subId) internal view returns (bytes32) {
        return bytes32((uint256(uint160(trader)) << 96) | uint256(subId));
    }

    /// Opens the trader's next cross sub through the account-door role and makes it current.
    function _openSub() internal returns (bytes32 s) {
        vm.prank(am.accountExecutor());
        subCounter = am.openSubaccountFor(trader, MarginMode.CROSS);
        s = _acct(subCounter);
    }

    function _flag(string memory reason) internal {
        violated = true;
        violationReason = reason;
    }

    function _abs(int256 a) internal pure returns (uint256) {
        return (a < 0 ? -a : a).toUint256();
    }
}
