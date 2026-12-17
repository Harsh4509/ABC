// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {Test, Vm} from "forge-std/Test.sol";

import {IntentSigning} from "script/lib/IntentSigning.sol";
import {AccountManager} from "src/AccountManager.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {IAccountManager, MarginMode} from "src/interfaces/IAccountManager.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {NonceCancel} from "src/interfaces/INonceLanes.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    Commission,
    FundingIntent,
    OrderType,
    RealizeIntent,
    SignedFundingIntent,
    SignedRealizeIntent,
    SignedTradeIntent,
    TimeInForce,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {IntentLib} from "src/libraries/IntentLib.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {
    borrowUpdate,
    defaultMarketConfig,
    dividendUpdate,
    fundingUpdate,
    grantAllRoles,
    rollUpdate
} from "../helpers/AdminCalls.sol";
import {BundleLib, Reduction} from "../helpers/BundleLib.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice Shared base for tests on the fully real stack: AccountManager, MarketRegistry,
///         PositionManager, Margin and both executors behind proxies, wired together, with two
///         listed markets, a funded trader (two cross subaccounts) and a funded LP.
abstract contract FullStackTestBase is Test {
    using AccountLib for address;

    uint256 internal constant SIGNER_PK = 0xA11CE;
    uint256 internal constant TRADER_PK = 0xB0B0;
    uint256 internal constant OTHER_PK = 0xCAFE;
    uint256 internal constant DELEGATE_PK = 0xD31E;

    uint192 internal constant MARK = 2000e18;
    uint64 internal constant MAX_BUNDLE_AGE = 60;
    uint64 internal constant CANCEL_DELAY = 10;

    AccountManager internal am;
    MockERC20 internal token;
    MarketRegistry internal marketRegistry;
    PositionManager internal positionManager;
    Margin internal margin;
    TradeExecutor internal tradeExecutor;
    LiquidationExecutor internal liquidationExecutor;

    address internal signer;
    address internal keeper;
    address internal accountExecutor;
    address internal lp;
    address internal alice;
    bytes32 internal MAIN;
    bytes32 internal SUB;
    bytes32 internal SUB2;
    uint16 internal MKT;
    uint16 internal MKT2;

    // last nonce lane handed out by the intent builder
    uint192 internal _lastLane;

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        signer = vm.addr(SIGNER_PK);
        alice = vm.addr(TRADER_PK);
        keeper = makeAddr("keeper");
        accountExecutor = makeAddr("accountExecutor");
        lp = makeAddr("lp");
        address proxyAdmin = makeAddr("proxyAdmin");

        token = new MockERC20(ScaleLib.DECIMALS);
        am = AccountManager(
            deployProxy(
                address(new AccountManager()),
                proxyAdmin,
                abi.encodeCall(AccountManager.initialize, (address(this), address(token)))
            )
        );
        marketRegistry = MarketRegistry(
            deployProxy(
                address(new MarketRegistry()), proxyAdmin, abi.encodeCall(MarketRegistry.initialize, (address(this)))
            )
        );
        positionManager = PositionManager(
            deployProxy(
                address(new PositionManager()),
                proxyAdmin,
                abi.encodeCall(PositionManager.initialize, (address(this), address(marketRegistry), 8))
            )
        );
        margin = Margin(
            deployProxy(
                address(new Margin()),
                proxyAdmin,
                abi.encodeCall(
                    Margin.initialize, (address(this), address(am), address(positionManager), address(marketRegistry))
                )
            )
        );
        tradeExecutor = TradeExecutor(
            deployProxy(
                address(new TradeExecutor()),
                proxyAdmin,
                abi.encodeCall(
                    TradeExecutor.initialize,
                    (
                        address(this),
                        address(margin),
                        address(am),
                        address(positionManager),
                        address(marketRegistry),
                        signer,
                        MAX_BUNDLE_AGE,
                        CANCEL_DELAY
                    )
                )
            )
        );
        liquidationExecutor = LiquidationExecutor(
            deployProxy(
                address(new LiquidationExecutor()),
                proxyAdmin,
                abi.encodeCall(
                    LiquidationExecutor.initialize,
                    (
                        address(this),
                        address(margin),
                        address(am),
                        address(positionManager),
                        address(marketRegistry),
                        signer,
                        MAX_BUNDLE_AGE
                    )
                )
            )
        );

        grantAllRoles(address(am), address(this));
        grantAllRoles(address(marketRegistry), address(this));
        grantAllRoles(address(positionManager), address(this));
        grantAllRoles(address(margin), address(this));
        grantAllRoles(address(tradeExecutor), address(this));
        grantAllRoles(address(liquidationExecutor), address(this));
        marketRegistry.setPositionManager(address(positionManager));
        positionManager.setTradeExecutor(address(tradeExecutor));
        positionManager.setLiquidationExecutor(address(liquidationExecutor));
        am.setTradeExecutor(address(tradeExecutor));
        am.setAccountExecutor(accountExecutor);
        am.setLiquidationExecutor(address(liquidationExecutor));
        am.setLP(lp);
        am.setPositionManager(address(positionManager));
        tradeExecutor.setKeeper(keeper, true);
        liquidationExecutor.setKeeper(keeper, true);
        // the deploy makes every named role a halter; the test contract holds them all
        tradeExecutor.setHalter(address(this), true);
        liquidationExecutor.setHalter(address(this), true);

        MKT = _listMarket();
        MKT2 = _listMarket();

        MAIN = _acct(alice, 0);
        SUB = _openSub(alice);
        SUB2 = _openSub(alice);
        _fund(alice, 100_000e6);
        _fundLP(1_000_000e6);
    }

    /* ============================================================ */
    /* ====================== Test Fixtures ======================= */
    /* ============================================================ */

    /// @dev Lists a market with every accrual cap at its ceiling and applies MARK to it from a
    ///      bundle of the current block, so the roll and dividend bounds have a stored mark to
    ///      read before the first trade.
    function _listMarket() internal returns (uint16 id) {
        id = _listFreshMarket();
        vm.prank(address(positionManager));
        marketRegistry.updateBook(
            id,
            IMarketRegistry.BookDelta(0, 0, 0, 0, 0, 0),
            IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
    }

    /// @dev Lists a market with no mark applied.
    function _listFreshMarket() internal returns (uint16) {
        return marketRegistry.listMarket(defaultMarketConfig("TEST/USD"));
    }

    /// @dev Pushes one funding entry with no markup; a positive rate credits longs.
    function _pushFunding(uint16 marketId, int256 rate, uint256 usdPrice) internal {
        marketRegistry.pushFunding(fundingUpdate(marketId, rate, 0, usdPrice));
    }

    /// @dev Pushes one roll entry; a positive amount credits longs and debits shorts.
    function _pushRoll(uint16 marketId, int256 rollPerUnit) internal {
        marketRegistry.pushRoll(rollUpdate(marketId, rollPerUnit));
    }

    /// @dev Pushes one borrow entry; the rate is at most zero and debits shorts.
    function _pushBorrow(uint16 marketId, int256 shortRate, uint256 usdPrice) internal {
        marketRegistry.pushBorrow(borrowUpdate(marketId, shortRate, usdPrice));
    }

    /// @dev Pushes one dividend entry; the long amount is at least zero and the pair sums to at most zero.
    function _pushDividend(uint16 marketId, int256 divPerUnitLong, int256 divPerUnitShort) internal {
        marketRegistry.pushDividend(dividendUpdate(marketId, divPerUnitLong, divPerUnitShort));
    }

    function _acct(address master, uint96 subId) internal pure returns (bytes32) {
        return bytes32((uint256(uint160(master)) << 96) | uint256(subId));
    }

    /// @dev Opens a subaccount for `master` through the account-door role.
    function _openSub(address master, MarginMode mode) internal returns (bytes32) {
        vm.prank(accountExecutor);
        return _acct(master, am.openSubaccountFor(master, mode));
    }

    function _openSub(address master) internal returns (bytes32) {
        return _openSub(master, MarginMode.CROSS);
    }

    /// @dev Allowance-funded deposit into `master`'s main; the zeroed permit is swallowed by the try/catch.
    function _fund(address master, uint256 units) internal {
        if (units == 0) return;
        token.mint(master, units);
        vm.prank(master);
        token.approve(address(am), units);
        vm.prank(accountExecutor);
        am.depositWithOptionalPermit(master, master.mainOf(), units, "");
    }

    function _fundLP(uint256 units) internal {
        token.mint(lp, units);
        vm.startPrank(lp);
        token.approve(address(am), units);
        am.depositFromLP(units);
        vm.stopPrank();
    }

    // ── order-type recipes: one per order type, each in the type's single valid shape ──

    /// @dev Fill-or-kill: a MARKET order that does not allow partial fills, or FUNDING when
    ///      there is no size. One execution, the whole size, may carry collateral. The default
    ///      intent.
    function _intent(int256 sizeDelta) internal returns (TradeIntent memory o) {
        o.signer = alice;
        o.account = SUB;
        o.marketId = MKT;
        o.orderType = OrderType.MARKET;
        o.sAtCreation = 1e18;
        o.sizeDelta = sizeDelta;
        o.nonce = NonceLib.pack(++_lastLane, 0); // own lane, seq 0: independent of every other intent
    }

    /// @dev A funding of SUB: positive brings collateral in from main, negative returns it.
    function _fundingIntent(int256 amount) internal returns (FundingIntent memory o) {
        o = _fundingIntentAs(SUB, amount);
    }

    function _fundingIntentAs(bytes32 account, int256 amount) internal returns (FundingIntent memory o) {
        o.signer = alice;
        o.account = account;
        o.amount = amount;
        o.nonce = NonceLib.pack(++_lastLane, 0);
    }

    /// @dev A realize of SUB's MKT position, pinned to its live epoch, on its own lane.
    function _realizeIntent() internal returns (RealizeIntent memory o) {
        o = _realizeIntentAs(SUB, MKT);
    }

    function _realizeIntentAs(bytes32 account, uint16 marketId) internal returns (RealizeIntent memory o) {
        o.signer = alice;
        o.account = account;
        o.marketId = marketId;
        o.version = positionManager.liveVersion(account, marketId);
        o.nonce = NonceLib.pack(++_lastLane, 0);
    }

    /// @dev Re-points the intent's nonce at (lane, seq), to chain intents in one lane.
    function _inLane(TradeIntent memory o, uint192 lane, uint64 seq) internal pure returns (TradeIntent memory) {
        o.nonce = NonceLib.pack(lane, seq);
        return o;
    }

    /// @dev Fill-or-kill on any subaccount, funded with `collateral` first when it is nonzero.
    function _intentAs(bytes32 account, int256 sizeDelta, int256 collateral) internal returns (TradeIntent memory o) {
        if (collateral != 0) _fundSubAs(account, collateral);
        o = _intent(sizeDelta);
        o.account = account;
    }

    /// @dev Fill-or-kill on SUB, funded with `collateral` first.
    function _fundedIntent(int256 sizeDelta, int256 collateral) internal returns (TradeIntent memory o) {
        o = _intentAs({account: SUB, sizeDelta: sizeDelta, collateral: collateral});
    }

    /// @dev MARKET: fills now at the bundle's exec, partially allowed; IOC.
    function _marketIntent(int256 sizeDelta) internal returns (TradeIntent memory o) {
        o = _intent(sizeDelta);
        o.allowPartial = true;
    }

    /// @dev LIMIT: rests at `limit`; partially allowed, GTC.
    function _limitIntent(int256 sizeDelta, uint192 limit) internal returns (TradeIntent memory o) {
        o = _marketIntent(sizeDelta);
        o.orderType = OrderType.LIMIT;
        o.priceBound = limit;
        o.timeInForce = TimeInForce.GTC;
    }

    /// @dev STOP_MARKET: arms at `trigger` on the adverse side, then takes at or better than
    ///      `bound` (0 = any price); partially allowed, IOC.
    function _stopIntent(int256 sizeDelta, uint192 trigger, uint192 bound) internal returns (TradeIntent memory o) {
        o = _marketIntent(sizeDelta);
        o.orderType = OrderType.STOP_MARKET;
        o.triggerPrice = trigger;
        o.priceBound = bound;
    }

    /// @dev STOP_LIMIT: arms at `trigger` on the adverse side, then rests at `limit`; GTC.
    function _stopLimitIntent(int256 sizeDelta, uint192 trigger, uint192 limit)
        internal
        returns (TradeIntent memory o)
    {
        o = _limitIntent({sizeDelta: sizeDelta, limit: limit});
        o.orderType = OrderType.STOP_LIMIT;
        o.triggerPrice = trigger;
    }

    /// @dev TP_LIMIT: arms at `trigger` on the favorable side, then rests at `limit`; reduceOnly, GTC.
    function _takeProfitIntent(int256 sizeDelta, uint192 trigger, uint192 limit)
        internal
        returns (TradeIntent memory o)
    {
        o = _limitIntent({sizeDelta: sizeDelta, limit: limit});
        o.orderType = OrderType.TP_LIMIT;
        o.triggerPrice = trigger;
        o.reduceOnly = true;
    }

    /// @dev TP_MARKET: arms at `trigger` on the favorable side, then takes at or better than
    ///      `bound` (0 = any price); reduceOnly, IOC.
    function _takeProfitMarketIntent(int256 sizeDelta, uint192 trigger, uint192 bound)
        internal
        returns (TradeIntent memory o)
    {
        o = _stopIntent({sizeDelta: sizeDelta, trigger: trigger, bound: bound});
        o.orderType = OrderType.TP_MARKET;
        o.reduceOnly = true;
    }

    /// @dev SL_MARKET: arms at `trigger` on the adverse side, then takes at any price; reduceOnly, IOC.
    function _stopLossIntent(int256 sizeDelta, uint192 trigger) internal returns (TradeIntent memory o) {
        o = _stopIntent({sizeDelta: sizeDelta, trigger: trigger, bound: 0});
        o.orderType = OrderType.SL_MARKET;
        o.reduceOnly = true;
    }

    /// @dev SL_LIMIT: arms at `trigger` on the adverse side, then rests at `limit`; reduceOnly, GTC.
    function _stopLossLimitIntent(int256 sizeDelta, uint192 trigger, uint192 limit)
        internal
        returns (TradeIntent memory o)
    {
        o = _stopLimitIntent({sizeDelta: sizeDelta, trigger: trigger, limit: limit});
        o.orderType = OrderType.SL_LIMIT;
        o.reduceOnly = true;
    }

    // ── signing ──

    function _hashIntent(TradeIntent memory o) internal pure returns (bytes32) {
        return IntentSigning.hashTradeIntent(o);
    }

    /// @dev The EIP-712 digest the trader signs; what `inProgress` reports for a held lane.
    function _digestOf(TradeIntent memory o) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "\x19\x01",
                BundleLib.domainSeparator("OstiumTrade", address(tradeExecutor), vm.getChainId()),
                _hashIntent(o)
            )
        );
    }

    function _signAs(uint256 pk, TradeIntent memory o) internal view returns (SignedTradeIntent memory si) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _digestOf(o));
        si = SignedTradeIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function _hashFunding(FundingIntent memory o) internal pure returns (bytes32) {
        // memory twin of IntentLib.hashFunding (calldata-only)
        return keccak256(
            abi.encode(IntentLib.FUNDING_TYPEHASH, o.signer, o.account, o.amount, o.notBefore, o.validUntil, o.nonce)
        );
    }

    function _fundingDigestOf(FundingIntent memory o) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "\x19\x01",
                BundleLib.domainSeparator("OstiumTrade", address(tradeExecutor), vm.getChainId()),
                _hashFunding(o)
            )
        );
    }

    function _signFundingAs(uint256 pk, FundingIntent memory o) internal view returns (SignedFundingIntent memory si) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _fundingDigestOf(o));
        si = SignedFundingIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function _hashRealize(RealizeIntent memory o) internal pure returns (bytes32) {
        // memory twin of IntentLib.hashRealize (calldata-only)
        return keccak256(abi.encode(IntentLib.REALIZE_TYPEHASH, o.signer, o.account, o.marketId, o.version, o.nonce));
    }

    function _realizeDigestOf(RealizeIntent memory o) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "\x19\x01",
                BundleLib.domainSeparator("OstiumTrade", address(tradeExecutor), block.chainid),
                _hashRealize(o)
            )
        );
    }

    function _signRealizeAs(uint256 pk, RealizeIntent memory o) internal view returns (SignedRealizeIntent memory si) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _realizeDigestOf(o));
        si = SignedRealizeIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    // ── bundles ──

    function _signQuotesWith(uint256 pk, MarketQuote[] memory quotes, uint64 ts)
        internal
        view
        returns (PriceBundle memory b)
    {
        bytes32 digest = BundleLib.digest(quotes, ts, address(marketRegistry), vm.getChainId());
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        b = PriceBundle({quotes: quotes, timestamp: ts, sig: abi.encodePacked(r, s, v)});
    }

    function _signQuotesAt(MarketQuote[] memory p, uint64 ts) internal view returns (PriceBundle memory) {
        return _signQuotesWith({pk: SIGNER_PK, quotes: p, ts: ts});
    }

    function _signQuotes(MarketQuote[] memory p) internal view returns (PriceBundle memory) {
        return _signQuotesAt(p, uint64(vm.getBlockTimestamp()));
    }

    function _mktQuotes(uint192 mark, uint192 exec) internal view returns (MarketQuote[] memory p) {
        p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: MKT, mark: mark, exec: exec, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    function _mktQuotes2(uint192 markA, uint192 execA, uint192 markB, uint192 execB)
        internal
        view
        returns (MarketQuote[] memory p)
    {
        p = new MarketQuote[](2);
        p[0] = MarketQuote({marketId: MKT, mark: markA, exec: execA, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        p[1] = MarketQuote({marketId: MKT2, mark: markB, exec: execB, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    function _bundleFor(uint16 id, uint192 mark, uint192 exec) internal view returns (PriceBundle memory) {
        MarketQuote[] memory p = new MarketQuote[](1);
        p[0] = MarketQuote({marketId: id, mark: mark, exec: exec, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        return _signQuotes(p);
    }

    function _bundle(uint192 mark, uint192 exec) internal view returns (PriceBundle memory) {
        return _bundleFor({id: MKT, mark: mark, exec: exec});
    }

    function _bundle2(uint192 markA, uint192 execA, uint192 markB, uint192 execB)
        internal
        view
        returns (PriceBundle memory)
    {
        MarketQuote[] memory p = new MarketQuote[](2);
        p[0] = MarketQuote({marketId: MKT, mark: markA, exec: execA, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        p[1] = MarketQuote({marketId: MKT2, mark: markB, exec: execB, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        return _signQuotes(p);
    }

    // ── execution ──

    /// @dev Writes a signed fill into the quote at `index`, in place. A bundle the pricing
    ///      signer signed is signed again over the new entry; any other signature is left as it
    ///      is, so a test of a bad signature still fails on the signature.
    function _setFill(PriceBundle memory b, uint256 index, int256 fillDelta)
        internal
        view
        returns (PriceBundle memory)
    {
        bool genuine = _signedByPricingSigner(b);
        b.quotes[index].fillDelta = fillDelta;
        if (genuine) b.sig = _signQuotesAt(b.quotes, b.timestamp).sig;
        return b;
    }

    /// @dev The bundle carrying `plan` as the signed fills of its entries, the way the pricing
    ///      engine signs a liquidation. Signed again only if the pricing signer signed it. No
    ///      external call: safe after vm.prank or an armed expectation.
    function _withPlan(PriceBundle memory b, Reduction[] memory plan) internal view returns (PriceBundle memory) {
        bool genuine = _signedByPricingSigner(b);
        BundleLib.setPlan(b, plan);
        if (genuine) b.sig = _signQuotesAt(b.quotes, b.timestamp).sig;
        return b;
    }

    /// @dev The bundle with the traded market's entry carrying `fillSize` on the intent's side,
    ///      as the pricing engine signs it for this fill. A bundle with no entry for the market
    ///      is returned untouched.
    ///      A CLOSE_ALL intent takes its side from the position, which is an external read: a
    ///      test that arms vm.expectRevert must build the bundle with this helper first and
    ///      then call _execSigned, or the read consumes the expectation.
    function _withFill(PriceBundle memory b, TradeIntent memory o, uint256 fillSize)
        internal
        view
        returns (PriceBundle memory)
    {
        uint256 index = BundleLib.indexOf(b, o.marketId);
        if (index == b.quotes.length) return b;
        bool buys = o.sizeDelta == CLOSE_ALL ? _positionSizeOn(o.account, o.marketId) < 0 : o.sizeDelta > 0;
        return _setFill(b, index, buys ? int256(fillSize) : -int256(fillSize));
    }

    /// @dev Compares against a fresh signature rather than recovering: vm.sign is deterministic,
    ///      and a call to the ecrecover precompile would consume an armed vm.expectRevert.
    function _signedByPricingSigner(PriceBundle memory b) internal view returns (bool) {
        return keccak256(b.sig) == keccak256(_signQuotesAt(b.quotes, b.timestamp).sig);
    }

    /// @dev The keeper executes the intent against a bundle that already carries its fill.
    function _execSigned(SignedTradeIntent memory si, PriceBundle memory b) internal {
        _execSignedCharging(si, b, _noCommission());
    }

    /// @dev `_execSigned` with a commission charged on the fill.
    function _execSignedCharging(SignedTradeIntent memory si, PriceBundle memory b, Commission memory commission)
        internal
    {
        vm.prank(keeper);
        tradeExecutor.executeTradeIntent(si, b, BundleLib.indexOf(b, si.intent.marketId), commission);
    }

    /// @dev Fills `fillSize` of the intent (current units; the whole size when partial fills are
    ///      not allowed): the pricing engine signs it into the bundle on the intent's side.
    function _exec(SignedTradeIntent memory si, PriceBundle memory b, uint256 fillSize) internal {
        _execCharging(si, b, fillSize, _noCommission());
    }

    /// @dev Fills `fillSize` of the intent, signed into the bundle, and charges `commission` on the fill.
    function _execCharging(
        SignedTradeIntent memory si,
        PriceBundle memory b,
        uint256 fillSize,
        Commission memory commission
    ) internal {
        _execSignedCharging(si, _withFill(b, si.intent, fillSize), commission);
    }

    /// @dev A fill charged nothing.
    function _noCommission() internal pure returns (Commission memory commission) {}

    /// @dev A commission of `rate` paid whole to one recipient.
    function _commissionTo(uint64 rate, address recipient) internal pure returns (Commission memory commission) {
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](1);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: 1e18});
    }

    function _execFunding(SignedFundingIntent memory si, PriceBundle memory b) internal {
        vm.prank(keeper);
        tradeExecutor.executeFundingIntent(si, b);
    }

    function _execRealize(SignedRealizeIntent memory si) internal {
        vm.prank(keeper);
        tradeExecutor.executeRealizeIntent(si);
    }

    /// @dev Realizes SUB's MKT position's pending cashflow, signed by the trader.
    function _realize() internal {
        _execRealize(_signRealizeAs(TRADER_PK, _realizeIntent()));
    }

    /// @dev Funds `account` from main (or returns collateral to it) against a bundle at `px`.
    function _fundAt(bytes32 account, int256 amount, uint192 px) internal {
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntentAs(account, amount)), _bundle({mark: px, exec: 0}));
    }

    function _fundSubAs(bytes32 account, int256 amount) internal {
        _fundAt(account, amount, MARK);
    }

    function _fundSub(int256 amount) internal {
        _fundSubAs(SUB, amount);
    }

    /// @dev Executes a funding as the keeper and reports the outcome: the revert's selector, or
    ///      zero on success.
    function _tryFundAt(bytes32 account, int256 amount, uint192 px) internal returns (bytes4 err) {
        SignedFundingIntent memory si = _signFundingAs(TRADER_PK, _fundingIntentAs(account, amount));
        vm.prank(keeper);
        try tradeExecutor.executeFundingIntent(si, _bundle({mark: px, exec: 0})) {
            return bytes4(0);
        } catch (bytes memory data) {
            if (data.length < 4) return bytes4(0xffffffff);
            assembly {
                err := mload(add(data, 0x20))
            }
        }
    }

    /// @dev True if any of the logs is the event with selector `topic0`.
    function _emitted(Vm.Log[] memory logs, bytes32 topic0) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == topic0) return true;
        }
        return false;
    }

    /// @dev The keeper cancels one of `nonceSigner`'s nonces.
    function _keeperCancel(address nonceSigner, uint256 nonce) internal {
        NonceCancel[] memory cancels = new NonceCancel[](1);
        cancels[0] = NonceCancel(nonceSigner, nonce);
        vm.prank(keeper);
        tradeExecutor.keeperCancelNonces(cancels);
    }

    /// @dev Fills `fillSize` of the intent at one price for mark and exec.
    function _execAt(TradeIntent memory o, uint192 px, uint256 fillSize) internal {
        _exec(_signAs(TRADER_PK, o), _bundle({mark: px, exec: px}), fillSize);
    }

    /// @dev Executes as the keeper and reports the outcome instead of reverting: the revert's
    ///      selector, or zero on success. For table-driven checks that label each case.
    function _tryExec(SignedTradeIntent memory si, PriceBundle memory b, uint256 fillSize)
        internal
        returns (bytes4 err)
    {
        return _tryExecCharging(si, b, fillSize, _noCommission());
    }

    /// @dev `_tryExec` with a commission charged on the fill.
    function _tryExecCharging(
        SignedTradeIntent memory si,
        PriceBundle memory b,
        uint256 fillSize,
        Commission memory commission
    ) internal returns (bytes4 err) {
        b = _withFill(b, si.intent, fillSize);
        vm.prank(keeper);
        try tradeExecutor.executeTradeIntent(si, b, BundleLib.indexOf(b, si.intent.marketId), commission) {
            return bytes4(0);
        } catch (bytes memory data) {
            if (data.length < 4) return bytes4(0xffffffff);
            assembly {
                err := mload(add(data, 32))
            }
        }
    }

    function _tryExecAt(TradeIntent memory o, uint192 px, uint256 fillSize) internal returns (bytes4) {
        return _tryExec(_signAs(TRADER_PK, o), _bundle({mark: px, exec: px}), fillSize);
    }

    /// @dev Opens a fresh subaccount holding a 10-unit book @ 2,000 with 3,000 collateral —
    ///      one identical baseline per ladder-battery operation.
    function _freshBook(int256 size) internal returns (bytes32 acct) {
        acct = _openSub(alice);
        _openFundedAs({account: acct, size: size, collateral: 3000e6});
    }

    /// @dev Funds `account` with `collateral`, then market-opens its position on MKT at MARK.
    ///      SUB2 carries the short mirrors.
    function _openFundedAs(bytes32 account, int256 size, int256 collateral) internal {
        TradeIntent memory o = _intentAs({account: account, sizeDelta: size, collateral: collateral});
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), SignedMath.abs(size));
    }

    function _positionSize() internal view returns (int256) {
        return _positionSizeOf(SUB);
    }

    function _positionSizeOf(bytes32 account) internal view returns (int256) {
        return _positionSizeOn(account, MKT);
    }

    function _positionSizeOn(bytes32 account, uint16 marketId) internal view returns (int256) {
        (IPositionManager.Position memory pos,) = positionManager.positionOf(account, marketId);
        return pos.size;
    }

    /// @dev The sequence number the next successful keeper operation will carry.
    function _nextSeq() internal view returns (uint64) {
        return tradeExecutor.opSeq() + 1;
    }

    function _nextLiqSeq() internal view returns (uint64) {
        return liquidationExecutor.opSeq() + 1;
    }

    // ── shared scenarios ──

    /// @dev SUB holds a 2-long MKT2 @ 1,000 opened with 1,000 cash and a 10-long MKT @ 2,000;
    ///      MKT2 marks at 2,000.
    function _hedge() internal {
        TradeIntent memory openWinner = _intentAs({account: SUB, sizeDelta: 2e18, collateral: 1000e6});
        openWinner.marketId = MKT2;
        _exec(_signAs(TRADER_PK, openWinner), _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 2e18);
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: 10e18})),
            _bundle2({markA: MARK, execA: MARK, markB: 2000e18, execB: 0}),
            10e18
        );
    }

    /// @dev _hedge with MKT closed at 1,850: (1850-2000)*10 = -1,500 vs 1,000 cash leaves SUB
    ///      owing 500, holding only the MKT2 winner (+2,000).
    function _hedgeInDebt() internal {
        _hedge();
        _exec(
            _signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})),
            _bundle2({markA: 1850e18, execA: 1850e18, markB: 2000e18, execB: 0}),
            10e18
        );
        assertEq(am.balanceOf(SUB), -500e6);
    }

    function _delegateFunding(bytes32 account, int256 amount) internal returns (FundingIntent memory o) {
        o = _fundingIntentAs(account, amount);
        o.signer = vm.addr(DELEGATE_PK);
    }
}
