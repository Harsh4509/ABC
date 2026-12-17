// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {IAccountManager} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarginState} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {Commission, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";
import {Reduction} from "../helpers/BundleLib.sol";

/// @notice The fuzzer's entry points. Each forwards to the suite, which holds the fixture and
///         its signing helpers.
contract CommissionHandler {
    CommissionInvariantsTest internal immutable suite;

    constructor(CommissionInvariantsTest suite_) {
        suite = suite_;
    }

    function trade(uint256 accountSeed, int256 sizeSeed, uint256 execSeed, uint256 rateSeed, uint256 splitSeed)
        external
    {
        suite.handleTrade(accountSeed, sizeSeed, execSeed, rateSeed, splitSeed);
    }

    function liquidate(uint256 accountSeed, uint256 unitsSeed, uint256 execSeed, uint256 rateSeed, uint256 splitSeed)
        external
    {
        suite.handleLiquidate(accountSeed, unitsSeed, execSeed, rateSeed, splitSeed);
    }

    function movePrice(uint256 markSeed) external {
        suite.handleMovePrice(markSeed);
    }

    function setCap(uint256 capSeed) external {
        suite.handleSetCap(capSeed);
    }

    function topUp(uint256 accountSeed, uint256 amountSeed) external {
        suite.handleTopUp(accountSeed, amountSeed);
    }
}

/// @notice Commissions under random sequences of trades and partial liquidations on two
///         subaccounts: random sizes, exec prices around mark, signed maximums, market caps,
///         rates and splits over one to four recipients, Ostium's treasury always one of them,
///         with prices moving and collateral topped up between them. One operation in eight tries
///         a rate above its limit and one in eight pays an address with no account or the LP;
///         both must be refused. Each liquidation is also run without its commission from the
///         same state: the commission must not change whether it goes through or what the LP
///         receives.
/// @dev Postconditions on a single fill are checked in the handler and recorded as a violation,
///      since a failed assert inside a handler call is swallowed under fail_on_revert = false.
contract CommissionInvariantsTest is FullStackTestBase {
    using AccountLib for address;

    uint64 internal constant WAD = 1e18;
    uint64 internal constant MAX_CAP = 0.01e18; // MAX_COMMISSION, below the fixture's 2% MMR

    CommissionHandler internal handler;
    address[4] internal recipients;
    address internal stranger = makeAddr("stranger");
    uint192 internal mark = MARK;

    /// @dev Every commission paid, summed over every fill.
    uint256 public ghostCharged;
    uint256 public ghostChargedFills;
    uint256 public ghostChargedLiquidations;
    string public violation;

    function setUp() public override {
        super.setUp();
        // Ostium's treasury first, then a partner, a builder and a referrer, each with an account
        recipients = [makeAddr("treasury"), makeAddr("partner"), makeAddr("builder"), makeAddr("referrer")];
        for (uint256 i; i < recipients.length; ++i) {
            _openSub(recipients[i]);
        }
        _fundSubAs(SUB, 20_000e6);
        _fundSubAs(SUB2, 20_000e6);

        handler = new CommissionHandler(this);
        targetContract(address(handler));
    }

    /* ============================================================ */
    /* ======================= Invariants ========================= */
    /* ============================================================ */

    /// Commissions move value between ledger accounts and never create or destroy it.
    function invariant_commission_shouldConserveTheLedger() public view {
        int256 total = am.balanceOf(MAIN) + am.balanceOf(SUB) + am.balanceOf(SUB2) + am.balanceOf(am.lpAccount())
            + am.balanceOf(stranger.mainOf());
        for (uint256 i; i < recipients.length; ++i) {
            total += am.balanceOf(recipients[i].mainOf());
        }
        assertEq(total + int256(am.pendingWithdrawals()), int256(am.totalDeposits()), "ledger total moved");
        assertEq(token.balanceOf(address(am)), am.totalDeposits(), "escrow and ledger disagree");
    }

    /// Recipients hold exactly what fills charged, and an address with no account is never paid. The
    /// LP is checked per fill: a fill naming it must revert.
    function invariant_commission_recipientsShouldHoldExactlyWhatWasCharged() public view {
        uint256 held;
        for (uint256 i; i < recipients.length; ++i) {
            int256 balance = am.balanceOf(recipients[i].mainOf());
            assertGe(balance, 0, "a recipient went negative");
            held += uint256(balance);
        }
        assertEq(held, ghostCharged, "recipients hold other than what was charged");
        assertEq(am.balanceOf(stranger.mainOf()), 0, "an address with no account was paid");
    }

    /// A commission never leaves a flat subaccount owing: debt sits only where positions can
    /// still pay it.
    function invariant_commission_shouldNeverLeaveAFlatSubaccountInDebt() public view {
        bytes32[2] memory subs = [SUB, SUB2];
        for (uint256 i; i < subs.length; ++i) {
            if (am.balanceOf(subs[i]) < 0) assertGt(positionManager.countOf(subs[i]), 0, "flat subaccount in debt");
        }
    }

    /// Every fill charged within its limits, to recipients with accounts, at the rounded product.
    function invariant_commission_shouldHaveNoRecordedViolation() public view {
        assertEq(bytes(violation).length, 0, violation);
    }

    /* ============================================================ */
    /* ======================== Handlers ========================== */
    /* ============================================================ */

    modifier onlyHandler() {
        require(msg.sender == address(handler), "not the handler");
        _;
    }

    /// @dev One fill as the handler built it.
    struct Fill {
        uint256 size;
        uint192 exec;
        bool overLimit;
        bool invalidRecipient;
        Commission commission;
        uint256[] slots;
        int256[4] before;
    }

    function handleTrade(uint256 accountSeed, int256 sizeSeed, uint256 execSeed, uint256 rateSeed, uint256 splitSeed)
        external
        onlyHandler
    {
        int256 delta = bound(sizeSeed, -20e18, 20e18);
        if (delta == 0) return;
        Fill memory fill;
        fill.size = SignedMath.abs(delta);
        fill.exec = uint192(bound(execSeed, mark - mark / 100, mark + mark / 100));

        uint64 cap = marketRegistry.maxCommissionOf(MKT);
        // hashed, so rates spread over the range instead of clustering at the fuzzer's edge values
        uint256 rateMix = uint256(keccak256(abi.encode(rateSeed, "rate")));
        uint64 signedMax = uint64(bound(uint256(keccak256(abi.encode(rateSeed, "max"))), 0, 2 * uint256(MAX_CAP)));
        uint64 limit = signedMax < cap ? signedMax : cap;
        // one in eight above the limit, one in eight exactly at it, the rest anywhere up to it
        fill.overLimit = rateSeed % 8 == 0;
        uint64 rate;
        if (fill.overLimit) rate = uint64(bound(rateMix, uint256(limit) + 1, uint256(limit) + MAX_CAP));
        else if (rateSeed % 8 == 1) rate = limit;
        else rate = uint64(bound(rateMix, 0, limit));
        fill.invalidRecipient = splitSeed % 8 == 0;
        (fill.commission, fill.slots) = _randomCommission(rate, splitSeed, fill.invalidRecipient);

        TradeIntent memory o = _intent(delta);
        o.account = accountSeed % 2 == 0 ? SUB : SUB2;
        o.maxCommissionRate = signedMax;

        for (uint256 i; i < recipients.length; ++i) {
            fill.before[i] = am.balanceOf(recipients[i].mainOf());
        }
        bytes4 err =
            _tryExecCharging(_signAs(TRADER_PK, o), _bundle({mark: mark, exec: fill.exec}), fill.size, fill.commission);
        if (err == bytes4(0)) _checkFill(fill);
    }

    /// @dev One partial liquidation as the handler built it.
    struct Liq {
        bytes32 account;
        uint256 units;
        uint192 exec;
        bool overCap;
        bool invalidRecipient;
        Commission commission;
        uint256[] slots;
        int256[4] before;
    }

    function handleLiquidate(
        uint256 accountSeed,
        uint256 unitsSeed,
        uint256 execSeed,
        uint256 rateSeed,
        uint256 splitSeed
    ) external onlyHandler {
        Liq memory liq;
        liq.account = accountSeed % 2 == 0 ? SUB : SUB2;
        (int256 size, uint256 entry) = positionManager.splitAdjustedPosition(liq.account, MKT);
        if (size == 0) return;
        // most accounts never come near their MMR at random prices: move the mark to where this
        // one sits between its backstop and maintenance lines
        if (!_markToLiquidate(liq.account, size, entry, unitsSeed >> 128)) return;
        liq.units = bound(unitsSeed, 1, SignedMath.abs(size));
        // a liquidation fills on the adverse side of mark, up to 1% away
        uint256 away = bound(execSeed, 0, mark / 100);
        liq.exec = uint192(size > 0 ? mark - away : mark + away);

        uint64 cap = marketRegistry.maxCommissionOf(MKT);
        uint256 rateMix = uint256(keccak256(abi.encode(rateSeed, "liq")));
        liq.overCap = rateSeed % 8 == 0;
        uint64 rate = liq.overCap
            ? uint64(bound(rateMix, uint256(cap) + 1, uint256(cap) + MAX_CAP))
            : uint64(bound(rateMix, 0, cap));
        liq.invalidRecipient = splitSeed % 8 == 0;
        (liq.commission, liq.slots) = _randomCommission(rate, splitSeed, liq.invalidRecipient);
        for (uint256 i; i < recipients.length; ++i) {
            liq.before[i] = am.balanceOf(recipients[i].mainOf());
        }

        _liquidateBothWays(liq);
    }

    /// @dev Runs the liquidation without and then with its commission from the same state,
    ///      keeps the charged run, and checks the two agree.
    function _liquidateBothWays(Liq memory liq) internal {
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: MKT, fillDelta: -int256(liq.units)});
        PriceBundle memory b = _bundle({mark: mark, exec: liq.exec});

        uint256 snap = vm.snapshotState();
        Commission memory none;
        (bool okBare, int256 lpBare) = _tryLiquidate(liq.account, plan, b, none);
        vm.revertToState(snap);
        (bool okCharged, int256 lpCharged) = _tryLiquidate(liq.account, plan, b, liq.commission);

        if (!okCharged) {
            if (okBare && !liq.overCap && !liq.invalidRecipient) _flag("a commission made a liquidation fail");
            return;
        }
        if (!okBare) _flag("a commission let a failing liquidation through");
        if (lpCharged != lpBare) _flag("a commission changed what the LP receives");
        _checkLiquidation(liq);
    }

    function handleMovePrice(uint256 markSeed) external onlyHandler {
        mark = uint192(bound(markSeed, 1500e18, 2500e18));
    }

    function handleSetCap(uint256 capSeed) external onlyHandler {
        // hashed like the rates; one in four sets the cap to the highest the registry allows
        uint64 cap = capSeed % 4 == 0 ? MAX_CAP : uint64(bound(uint256(keccak256(abi.encode(capSeed))), 0, MAX_CAP));
        marketRegistry.setMaxCommission(MKT, cap);
    }

    function handleTopUp(uint256 accountSeed, uint256 amountSeed) external onlyHandler {
        bytes32 account = accountSeed % 2 == 0 ? SUB : SUB2;
        uint256 amount = bound(amountSeed, 1e6, 10_000e6);
        _fund(alice, amount);
        _tryFundAt(account, int256(amount), mark);
    }

    /* ============================================================ */
    /* ======================== Helpers =========================== */
    /* ============================================================ */

    /// @dev A commission of `rate` split over one to four distinct recipients, Ostium's
    ///      treasury always among them at a random position, with random nonzero shares summing
    ///      to 100%. `slots[i]` is the index in `recipients` of entry i. With `invalidRecipient`, the
    ///      last entry pays the stranger or the LP instead.
    function _randomCommission(uint64 rate, uint256 seed, bool invalidRecipient)
        internal
        view
        returns (Commission memory commission, uint256[] memory slots)
    {
        uint256 count = bound(seed >> 3, 1, 4);
        uint256 treasuryAt = (seed >> 8) % count;
        uint256 firstOther = (seed >> 16) % 3;
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](count);
        slots = new uint256[](count);

        uint256 others;
        for (uint256 i; i < count; ++i) {
            slots[i] = i == treasuryAt ? 0 : 1 + (firstOther + others++) % 3;
            commission.shares[i].recipient = recipients[slots[i]];
        }
        // each later entry leaves at least 1 wei per entry before it; the first takes the rest
        uint256 left = WAD;
        for (uint256 i = count - 1; i > 0; --i) {
            commission.shares[i].share = uint64(bound(uint256(keccak256(abi.encode(seed, i))), 1, left - i));
            left -= commission.shares[i].share;
        }
        commission.shares[0].share = uint64(left);
        if (invalidRecipient) commission.shares[count - 1].recipient = (seed >> 24) % 2 == 0 ? stranger : lp;
    }

    /// @dev Postconditions of a fill that went through.
    function _checkFill(Fill memory fill) internal {
        uint64 rate = fill.commission.rate;
        if (fill.overLimit) _flag("a rate above the signed maximum or the cap was charged");
        if (fill.invalidRecipient && rate != 0) _flag("a recipient with no account or the LP was accepted");

        int256 paid;
        for (uint256 i; i < recipients.length; ++i) {
            int256 gained = am.balanceOf(recipients[i].mainOf()) - fill.before[i];
            if (gained < 0) _flag("a recipient lost balance on a fill");
            paid += gained;
        }
        uint256 exact = fill.size * fill.exec * rate / 1e48;
        if (uint256(paid) > exact) _flag("charged above notional at exec times rate");
        (bool split, uint256 amount) = _splitAmount(uint256(paid), fill.commission, fill.slots, fill.before);
        if (!split) _flag("the parts are not each recipient's floored share of one amount");
        else if (amount + 1 < exact) _flag("rounded away a whole token unit");

        ghostCharged += uint256(paid);
        if (paid > 0) ++ghostChargedFills;
    }

    /// @dev Sets the mark so the account's equity is a random fraction of its MMR above its BMR,
    ///      solving equity = t × MMR for the mark on its one position, and keeps it only if the
    ///      account is then LIQUIDATABLE.
    function _markToLiquidate(bytes32 account, int256 size, uint256 entry, uint256 seed) internal returns (bool) {
        uint256 m = _solveMark(account, size, entry, seed);
        if (m < 500e18 || m > 5000e18) return false;
        MarginSnapshot memory snap = margin.state(account, _mktQuotes({mark: uint192(m), exec: 0}));
        if (snap.state != MarginState.LIQUIDATABLE) return false;
        mark = uint192(m);
        return true;
    }

    /// @dev The mark at which equity = t × MMR, or 0 if there is none.
    function _solveMark(bytes32 account, int256 size, uint256 entry, uint256 seed) internal view returns (uint256) {
        (, uint64 mmrFrac, uint64 bmrFrac) = marketRegistry.riskParamsOf(MKT);
        uint256 t = bound(seed, uint256(bmrFrac) * 1e18 / mmrFrac + 0.02e18, 0.98e18);
        uint256 tf = t * mmrFrac / 1e18; // equity as a fraction of notional at the target
        int256 cash = am.balanceOf(account) * 1e12;
        uint256 units = SignedMath.abs(size);
        // long: cash + s(m − e) = tf·s·m; short: cash − s(m − e) = tf·s·m, with s = |size|
        int256 cost = int256(units * entry / 1e18);
        int256 numerator = size > 0 ? cost - cash : cost + cash;
        uint256 denominator = size > 0 ? units * (1e18 - tf) / 1e18 : units * (1e18 + tf) / 1e18;
        if (numerator <= 0 || denominator == 0) return 0;
        return uint256(numerator) * 1e18 / denominator;
    }

    /// @dev Postconditions of a liquidation that went through with its commission.
    function _checkLiquidation(Liq memory liq) internal {
        uint64 rate = liq.commission.rate;
        if (liq.overCap) _flag("a liquidation rate above the cap was charged");
        if (liq.invalidRecipient && rate != 0) _flag("a liquidation paid a recipient with no account or the LP");

        int256 paid;
        for (uint256 i; i < recipients.length; ++i) {
            int256 gained = am.balanceOf(recipients[i].mainOf()) - liq.before[i];
            if (gained < 0) _flag("a recipient lost balance on a liquidation");
            paid += gained;
        }
        if (uint256(paid) > liq.units * liq.exec * rate / 1e48) {
            _flag("a liquidation charged above the uncapped product");
        }
        (bool split,) = _splitAmount(uint256(paid), liq.commission, liq.slots, liq.before);
        if (!split) _flag("a liquidation's parts are not each recipient's floored share of one amount");

        ghostCharged += uint256(paid);
        if (paid > 0) ++ghostChargedLiquidations;
    }

    /// @dev Finds the amount the ledger split: every recipient got exactly its floored share of
    ///      it, and the dust left with the trader, `amount - paid`, is under one unit per
    ///      recipient. Several amounts can floor to the same parts; the largest is returned, so
    ///      the true amount is never above it. Returns false if no such amount exists.
    function _splitAmount(uint256 paid, Commission memory commission, uint256[] memory slots, int256[4] memory before)
        internal
        view
        returns (bool found, uint256 amount)
    {
        uint256 count = slots.length;
        for (uint256 candidate = paid + count; candidate > paid;) {
            --candidate;
            bool matches = true;
            for (uint256 i; i < count && matches; ++i) {
                uint256 floored = candidate * commission.shares[i].share / WAD;
                matches = am.balanceOf(recipients[slots[i]].mainOf()) - before[slots[i]] == int256(floored);
            }
            if (matches) return (true, candidate);
        }
    }

    function _tryLiquidate(bytes32 account, Reduction[] memory plan, PriceBundle memory b, Commission memory commission)
        internal
        returns (bool ok, int256 lpBalance)
    {
        vm.prank(keeper);
        try liquidationExecutor.liquidate(account, _withPlan(b, plan), commission) {
            ok = true;
        } catch {}
        lpBalance = am.balanceOf(am.lpAccount());
    }

    function _flag(string memory reason) internal {
        if (bytes(violation).length == 0) violation = reason;
    }
}
