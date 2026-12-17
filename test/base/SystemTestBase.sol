// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {Test} from "forge-std/Test.sol";

import {IntentSigning} from "script/lib/IntentSigning.sol";
import {AccountExecutor} from "src/AccountExecutor.sol";
import {AccountManager} from "src/AccountManager.sol";
import {LPEquity} from "src/LPEquity.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {RoleBase} from "src/RoleBase.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {AccountIntent, AccountOpKind, IAccountExecutor} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, MarginMode} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    Commission,
    FundingIntent,
    OrderType,
    RealizeIntent,
    SignedRealizeIntent,
    TimeInForce,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {deployProxy} from "../helpers/Proxies.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice A production-shaped V3 system for end-to-end journeys: every contract behind its own
///         proxy, all four keeper doors (trade, account, liquidation, LP equity), the three named
///         roles held by different addresses, the owner separate from all of them, the withdrawal
///         payer a TimelockController, and the halters the three named roles as the deploy
///         script sets them. Users act only through signed intents at the doors; no test calls
///         the AccountManager, PositionManager or MarketRegistry as an internal caller.
abstract contract SystemTestBase is Test {
    using AccountLib for address;
    using AccountLib for bytes32;

    uint256 internal constant PRICING_PK = 0x9A1C;
    uint256 internal constant ALICE_PK = 0xA11CE;
    uint256 internal constant BOB_PK = 0xB0B;
    uint256 internal constant CAROL_PK = 0xCA401;
    uint256 internal constant DELEGATE_PK = 0xDE1E;

    uint64 internal constant MAX_BUNDLE_AGE = 60;
    uint64 internal constant CANCEL_DELAY = 10;
    uint64 internal constant LP_WINDOW = 30;
    uint64 internal constant LP_MAX_AGE = 300;
    uint256 internal constant WITHDRAWAL_DELAY = 1 hours;

    uint192 internal constant BTC_PX = 50_000e18;
    uint192 internal constant ETH_PX = 2000e18;
    uint192 internal constant NIKKEI_PX = 40_000e18; // yen
    uint192 internal constant JPY_FX = 0.0065e18; // USD per yen

    MockERC20 internal usdc;
    AccountManager internal am;
    MarketRegistry internal registry;
    PositionManager internal positions;
    Margin internal margin;
    TradeExecutor internal tradeDoor;
    LiquidationExecutor internal liquidationDoor;
    AccountExecutor internal accountDoor;
    LPEquity internal lpDoor;
    TimelockController internal withdrawalTimelock;

    address internal owner = makeAddr("e2e.owner");
    address internal proxyAdminOwner = makeAddr("e2e.proxyAdminOwner");
    address internal securityAdmin = makeAddr("e2e.securityAdmin");
    address internal riskAdmin = makeAddr("e2e.riskAdmin");
    address internal operator = makeAddr("e2e.operator");
    address internal keeper = makeAddr("e2e.keeper");
    address internal approver = makeAddr("e2e.approver");
    address internal rejecter = makeAddr("e2e.rejecter");
    address internal lp = makeAddr("e2e.lp");
    address internal treasury = makeAddr("e2e.treasury");
    address internal pricingSigner;
    address internal alice;
    address internal bob;
    address internal carol;
    address internal delegate;

    uint16 internal BTC;
    uint16 internal ETH;
    uint16 internal NIKKEI;

    // the last nonce lane each signer used; every intent takes a fresh lane unless a test chains
    mapping(address => uint192) internal _lane;
    // every account the journeys touched, for the ledger conservation check
    bytes32[] internal _known;
    mapping(bytes32 => bool) internal _isKnown;

    function setUp() public virtual {
        vm.warp(1_750_000_000);
        pricingSigner = vm.addr(PRICING_PK);
        alice = vm.addr(ALICE_PK);
        bob = vm.addr(BOB_PK);
        carol = vm.addr(CAROL_PK);
        delegate = vm.addr(DELEGATE_PK);

        usdc = new MockERC20(ScaleLib.DECIMALS);
        _deploy();
        _wire();
        _list();
        _handOff();

        // the LP funds the vault, and the LP door certifies a first round
        _lpDeposit(5_000_000e6);
        _pushAllMarks();
        _track(lp.mainOf());
        _track(treasury.mainOf());
    }

    /* ============================================================ */
    /* ======================== Deployment ======================== */
    /* ============================================================ */

    function _proxy(address impl, bytes memory init) internal returns (address) {
        return deployProxy(impl, proxyAdminOwner, init);
    }

    function _deploy() internal {
        address me = address(this); // the deployer owns everything until the handoff
        registry =
            MarketRegistry(_proxy(address(new MarketRegistry()), abi.encodeCall(MarketRegistry.initialize, (me))));
        positions = PositionManager(
            _proxy(
                address(new PositionManager()), abi.encodeCall(PositionManager.initialize, (me, address(registry), 8))
            )
        );
        am = AccountManager(
            _proxy(address(new AccountManager()), abi.encodeCall(AccountManager.initialize, (me, address(usdc))))
        );
        margin = Margin(
            _proxy(
                address(new Margin()),
                abi.encodeCall(Margin.initialize, (me, address(am), address(positions), address(registry)))
            )
        );
        tradeDoor = TradeExecutor(
            _proxy(
                address(new TradeExecutor()),
                abi.encodeCall(
                    TradeExecutor.initialize,
                    (
                        me,
                        address(margin),
                        address(am),
                        address(positions),
                        address(registry),
                        pricingSigner,
                        MAX_BUNDLE_AGE,
                        CANCEL_DELAY
                    )
                )
            )
        );
        liquidationDoor = LiquidationExecutor(
            _proxy(
                address(new LiquidationExecutor()),
                abi.encodeCall(
                    LiquidationExecutor.initialize,
                    (
                        me,
                        address(margin),
                        address(am),
                        address(positions),
                        address(registry),
                        pricingSigner,
                        MAX_BUNDLE_AGE
                    )
                )
            )
        );
        accountDoor = AccountExecutor(
            _proxy(address(new AccountExecutor()), abi.encodeCall(AccountExecutor.initialize, (me, address(am))))
        );
        lpDoor = LPEquity(
            _proxy(
                address(new LPEquity()),
                abi.encodeCall(
                    LPEquity.initialize,
                    (me, address(am), address(registry), pricingSigner, MAX_BUNDLE_AGE, LP_WINDOW, LP_MAX_AGE)
                )
            )
        );
        address[] memory approvers = new address[](1);
        approvers[0] = approver;
        address[] memory anyone = new address[](1); // address(0): anyone executes a ready payout
        withdrawalTimelock = new TimelockController(WITHDRAWAL_DELAY, approvers, anyone, address(this));
        withdrawalTimelock.grantRole(withdrawalTimelock.CANCELLER_ROLE(), rejecter);
        withdrawalTimelock.renounceRole(withdrawalTimelock.DEFAULT_ADMIN_ROLE(), address(this));
    }

    function _roleHolders() internal view returns (RoleBase[8] memory) {
        return [
            RoleBase(address(registry)),
            RoleBase(address(positions)),
            RoleBase(address(am)),
            RoleBase(address(margin)),
            RoleBase(address(tradeDoor)),
            RoleBase(address(liquidationDoor)),
            RoleBase(address(accountDoor)),
            RoleBase(address(lpDoor))
        ];
    }

    function _wire() internal {
        RoleBase[8] memory c = _roleHolders();
        for (uint256 i; i < c.length; ++i) {
            c[i].setSecurityAdmin(address(this));
            c[i].setRiskAdmin(address(this));
            c[i].setOperator(address(this));
        }
        am.setTradeExecutor(address(tradeDoor));
        am.setAccountExecutor(address(accountDoor));
        am.setLiquidationExecutor(address(liquidationDoor));
        am.setPositionManager(address(positions));
        am.setLPEquity(address(lpDoor));
        am.setLP(lp);
        registry.setPositionManager(address(positions));
        registry.setLPEquity(address(lpDoor));
        positions.setTradeExecutor(address(tradeDoor));
        positions.setLiquidationExecutor(address(liquidationDoor));

        tradeDoor.setKeeper(keeper, true);
        liquidationDoor.setKeeper(keeper, true);
        accountDoor.setKeeper(keeper, true);
        lpDoor.setKeeper(keeper, true);
        address[3] memory halters = [securityAdmin, riskAdmin, operator];
        for (uint256 i; i < halters.length; ++i) {
            tradeDoor.setHalter(halters[i], true);
            liquidationDoor.setHalter(halters[i], true);
            accountDoor.setHalter(halters[i], true);
            lpDoor.setHalter(halters[i], true);
        }
        accountDoor.setWithdrawalPayer(address(withdrawalTimelock), true);
    }

    function _list() internal {
        BTC = registry.listMarket(_config("BTC/USD", 0.02e18, 0.5e18, 0.25e18, 0, 0));
        ETH = registry.listMarket(_config("ETH/USD", 0.05e18, 0.5e18, 0.25e18, 0.01e18, 0.01e18));
        NIKKEI = registry.listMarket(_config("NIKKEI/JPY", 0.05e18, 0.5e18, 0.25e18, 0, 0));
    }

    function _config(
        string memory name,
        uint64 imr,
        uint64 mmrFactor,
        uint64 bmrFactor,
        uint96 stepSize,
        uint96 minSize
    ) internal pure returns (IMarketRegistry.MarketConfig memory) {
        return IMarketRegistry.MarketConfig({
            imrFraction: imr,
            mmrFactor: mmrFactor,
            bmrFactor: bmrFactor,
            liqPenaltyRate: 0.005e18,
            maxCommission: 0.001e18,
            maxOINotionalLong: 50_000_000e18,
            maxOINotionalShort: 50_000_000e18,
            accrualCaps: IMarketRegistry.AccrualCaps({
                maxFundingRate: 0.01e18,
                maxFundingMarkup: 0.001e18,
                maxBorrowRate: 0.01e18,
                maxRollPerUnit: 0.01e18,
                maxDivPerUnit: 0.05e18
            }),
            stepSize: stepSize,
            minSize: minSize,
            name: name
        });
    }

    function _handOff() internal {
        RoleBase[8] memory c = _roleHolders();
        for (uint256 i; i < c.length; ++i) {
            c[i].setSecurityAdmin(securityAdmin);
            c[i].setRiskAdmin(riskAdmin);
            c[i].setOperator(operator);
            c[i].transferOwnership(owner);
        }
    }

    /* ============================================================ */
    /* ========================= Prices =========================== */
    /* ============================================================ */

    mapping(uint16 => uint192) internal _mark;
    mapping(uint16 => uint192) internal _fx;
    mapping(uint16 => Session) internal _session;

    function _markOf(uint16 id) internal view returns (uint192) {
        uint192 m = _mark[id];
        if (m != 0) return m;
        if (id == BTC) return BTC_PX;
        if (id == ETH) return ETH_PX;
        return NIKKEI_PX;
    }

    function _fxOf(uint16 id) internal view returns (uint192) {
        uint192 f = _fx[id];
        if (f != 0) return f;
        return id == NIKKEI ? JPY_FX : 1e18;
    }

    function _setMark(uint16 id, uint192 px) internal {
        _mark[id] = px;
    }

    function _setSession(uint16 id, Session s) internal {
        _session[id] = s;
    }

    /// @dev Every listed market's quote at its current mark, sorted by id, no fills.
    function _quotes() internal view returns (MarketQuote[] memory q) {
        uint256 n;
        for (uint16 id = 1; id < registry.nextMarketId(); ++id) {
            if (registry.isListed(id)) ++n;
        }
        q = new MarketQuote[](n);
        uint256 k;
        for (uint16 id = 1; id < registry.nextMarketId(); ++id) {
            if (!registry.isListed(id)) continue;
            q[k++] = MarketQuote({
                marketId: id, mark: _markOf(id), exec: 0, fx: _fxOf(id), fillDelta: 0, session: _session[id]
            });
        }
    }

    function _sign(MarketQuote[] memory q) internal view returns (PriceBundle memory) {
        return IntentSigning.signBundle(PRICING_PK, q, uint64(vm.getBlockTimestamp()), address(registry));
    }

    function _bundle() internal view returns (PriceBundle memory) {
        return _sign(_quotes());
    }

    /// @dev The bundle with `id` carrying an exec at its mark and the signed fill.
    function _bundleWithFill(uint16 id, int256 fillDelta) internal view returns (PriceBundle memory b, uint32 index) {
        MarketQuote[] memory q = _quotes();
        for (uint256 i; i < q.length; ++i) {
            if (q[i].marketId != id) continue;
            q[i].exec = q[i].mark;
            q[i].fillDelta = fillDelta;
            index = uint32(i);
        }
        b = _sign(q);
    }

    function _indexOf(PriceBundle memory b, uint16 id) internal pure returns (uint32) {
        for (uint256 i; i < b.quotes.length; ++i) {
            if (b.quotes[i].marketId == id) return uint32(i);
        }
        return uint32(b.quotes.length);
    }

    /* ============================================================ */
    /* ===================== Account door ========================= */
    /* ============================================================ */

    function _nextNonce(address signer) internal returns (uint256) {
        return NonceLib.pack(++_lane[signer], 0);
    }

    function _accountIntent(address signer, AccountOpKind kind, bytes32 account)
        internal
        returns (AccountIntent memory o)
    {
        o.signer = signer;
        o.kind = kind;
        o.account = account;
        o.nonce = _nextNonce(signer);
    }

    function _execAccount(uint256 pk, AccountIntent memory o, bytes memory permit) internal {
        vm.prank(keeper);
        accountDoor.executeAccountIntent(IntentSigning.signAccountIntent(pk, o, address(accountDoor)), permit);
    }

    function _permit(uint256 pk, uint256 amount) internal view returns (bytes memory) {
        address holder = vm.addr(pk);
        return IntentSigning.signPermit(
            pk,
            holder,
            address(am),
            amount,
            usdc.nonces(holder),
            vm.getBlockTimestamp() + 1 hours,
            usdc.DOMAIN_SEPARATOR()
        );
    }

    /// @dev A wallet holding `amount` USDC deposits it with a permit; the first deposit opens the
    ///      main and its first CROSS subaccount. Returns that subaccount.
    function _onboard(uint256 pk, uint256 amount) internal returns (bytes32 sub) {
        address who = vm.addr(pk);
        usdc.mint(who, amount);
        AccountIntent memory o = _accountIntent(who, AccountOpKind.DEPOSIT, who.mainOf());
        o.amount = amount;
        _execAccount(pk, o, _permit(pk, amount));
        sub = who.toAccount(AccountLib.toSubId(MarginMode.CROSS, 1));
        _track(who.mainOf());
        _track(sub);
    }

    function _openSubVia(uint256 pk, MarginMode mode) internal returns (bytes32 sub) {
        address who = vm.addr(pk);
        uint96 next = am.nextSubId(who);
        AccountIntent memory o = _accountIntent(who, AccountOpKind.OPEN_SUB, who.mainOf());
        o.mode = mode;
        _execAccount(pk, o, "");
        sub = who.toAccount(AccountLib.toSubId(mode, uint88(next)));
        _track(sub);
    }

    function _closeSubVia(uint256 pk, bytes32 sub) internal {
        _execAccount(pk, _accountIntent(vm.addr(pk), AccountOpKind.CLOSE_SUB, sub), "");
    }

    function _grant(uint256 masterPk, bytes32 scope, address who, uint64 until) internal {
        AccountIntent memory o = _accountIntent(vm.addr(masterPk), AccountOpKind.SET_DELEGATE, scope);
        o.delegate = who;
        o.allowed = true;
        o.delegateUntil = until;
        _execAccount(masterPk, o, "");
    }

    /// @dev Requests a withdrawal of `amount` from the master's main, signed by `pk`; returns its id.
    function _requestWithdrawal(uint256 pk, address master, uint256 amount) internal returns (bytes32 id) {
        AccountIntent memory o = _accountIntent(vm.addr(pk), AccountOpKind.WITHDRAW, master.mainOf());
        o.amount = amount;
        id = keccak256(
            abi.encodePacked(
                "\x19\x01",
                IntentSigning.domainSeparator("OstiumAccount", address(accountDoor)),
                IntentSigning.hashAccountIntent(o)
            )
        );
        _execAccount(pk, o, "");
    }

    /// @dev The approvers schedule the payout, the delay passes and anyone runs it.
    function _approveAndPay(bytes32 id) internal {
        bytes memory call_ = abi.encodeCall(IAccountExecutor.executeWithdrawal, (id));
        vm.prank(approver);
        withdrawalTimelock.schedule(address(accountDoor), 0, call_, bytes32(0), id, WITHDRAWAL_DELAY);
        vm.warp(vm.getBlockTimestamp() + WITHDRAWAL_DELAY);
        withdrawalTimelock.execute(address(accountDoor), 0, call_, bytes32(0), id);
    }

    /* ============================================================ */
    /* ====================== Trade door ========================== */
    /* ============================================================ */

    function _tradeIntent(address signer, bytes32 account, uint16 id, int256 size)
        internal
        returns (TradeIntent memory o)
    {
        o.signer = signer;
        o.account = account;
        o.marketId = id;
        o.sAtCreation = registry.splitFactorOf(id);
        o.sizeDelta = size;
        o.orderType = OrderType.MARKET;
        o.timeInForce = TimeInForce.IOC;
        o.maxCommissionRate = 0.001e18;
        o.nonce = _nextNonce(signer);
    }

    function _fillOf(TradeIntent memory o) internal view returns (int256) {
        if (o.sizeDelta != CLOSE_ALL) return o.sizeDelta;
        (int256 size,) = positions.splitAdjustedPosition(o.account, o.marketId);
        return -size;
    }

    function _execTrade(uint256 pk, TradeIntent memory o, Commission memory commission) internal {
        (PriceBundle memory b, uint32 index) = _bundleWithFill(o.marketId, _fillOf(o));
        vm.prank(keeper);
        tradeDoor.executeTradeIntent(IntentSigning.signTradeIntent(pk, o, address(tradeDoor)), b, index, commission);
    }

    function _trade(uint256 pk, bytes32 account, uint16 id, int256 size) internal {
        _execTrade(pk, _tradeIntent(vm.addr(pk), account, id, size), _noCommission());
    }

    function _tryTrade(uint256 pk, bytes32 account, uint16 id, int256 size) internal returns (bytes memory err) {
        TradeIntent memory o = _tradeIntent(vm.addr(pk), account, id, size);
        (PriceBundle memory b, uint32 index) = _bundleWithFill(id, _fillOf(o));
        vm.prank(keeper);
        try tradeDoor.executeTradeIntent(
            IntentSigning.signTradeIntent(pk, o, address(tradeDoor)), b, index, _noCommission()
        ) {}
        catch (bytes memory data) {
            err = data;
        }
    }

    function _fundSub(uint256 pk, bytes32 sub, int256 amount) internal {
        FundingIntent memory o;
        o.signer = vm.addr(pk);
        o.account = sub;
        o.amount = amount;
        o.nonce = _nextNonce(o.signer);
        PriceBundle memory b = _bundle();
        vm.prank(keeper);
        tradeDoor.executeFundingIntent(IntentSigning.signFundingIntent(pk, o, address(tradeDoor)), b);
    }

    function _realize(uint256 pk, bytes32 sub, uint16 id) internal {
        RealizeIntent memory o;
        o.signer = vm.addr(pk);
        o.account = sub;
        o.marketId = id;
        o.version = positions.liveVersion(sub, id);
        o.nonce = _nextNonce(o.signer);
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                IntentSigning.domainSeparator("OstiumTrade", address(tradeDoor)),
                IntentSigning.hashRealizeIntent(o)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        vm.prank(keeper);
        tradeDoor.executeRealizeIntent(SignedRealizeIntent({intent: o, sig: abi.encodePacked(r, s, v)}));
    }

    function _noCommission() internal pure returns (Commission memory c) {}

    function _commissionTo(address recipient, uint64 rate) internal pure returns (Commission memory c) {
        c.rate = rate;
        c.shares = new IAccountManager.CommissionShare[](1);
        c.shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: 1e18});
    }

    /* ============================================================ */
    /* ======================= Other doors ======================== */
    /* ============================================================ */

    function _pushAllMarks() internal {
        PriceBundle memory b = _bundle();
        vm.prank(keeper);
        lpDoor.pushMarks(b);
    }

    function _lpDeposit(uint256 amount) internal {
        usdc.mint(lp, amount);
        vm.startPrank(lp);
        usdc.approve(address(am), amount);
        am.depositFromLP(amount);
        vm.stopPrank();
    }

    /// @dev A liquidation plan reducing each listed leg by `fills[i]` (0 = priced only).
    function _liquidationBundle(uint16[] memory ids, int256[] memory fills) internal view returns (PriceBundle memory) {
        MarketQuote[] memory q = _quotes();
        for (uint256 i; i < q.length; ++i) {
            for (uint256 j; j < ids.length; ++j) {
                if (q[i].marketId != ids[j] || fills[j] == 0) continue;
                q[i].exec = q[i].mark;
                q[i].fillDelta = fills[j];
            }
        }
        return _sign(q);
    }

    function _state(bytes32 account) internal view returns (MarginSnapshot memory) {
        return margin.state(account, _quotes());
    }

    function _size(bytes32 account, uint16 id) internal view returns (int256 size) {
        (size,) = positions.splitAdjustedPosition(account, id);
    }

    /* ============================================================ */
    /* ===================== System checks ======================== */
    /* ============================================================ */

    function _track(bytes32 account) internal {
        if (_isKnown[account]) return;
        _isKnown[account] = true;
        _known.push(account);
    }

    /// @dev The escrow holds exactly the deposits, and the ledger (every account the journey
    ///      touched, the LP included) plus the escrowed withdrawals is exactly the deposits:
    ///      no journey creates or destroys a token unit.
    function _assertConservation() internal view {
        assertEq(usdc.balanceOf(address(am)), am.totalDeposits(), "escrow != total deposits");
        int256 sum;
        for (uint256 i; i < _known.length; ++i) {
            sum += am.balanceOf(_known[i]);
        }
        assertEq(sum + int256(am.pendingWithdrawals()), int256(am.totalDeposits()), "ledger + pending != deposits");
    }

    /// @dev The registry's open interest per side equals the sum of the tracked accounts' sizes,
    ///      and live positions equal the number of open legs.
    function _assertBookMatches(uint16 id) internal view {
        IMarketRegistry.MarketState memory st = registry.stateOf(id);
        uint256 longs;
        uint256 shorts;
        uint256 legs;
        for (uint256 i; i < _known.length; ++i) {
            (IPositionManager.Position memory p,) = positions.positionOf(_known[i], id);
            if (p.size == 0) continue;
            ++legs;
            uint256 base = SignedMath.abs(p.size) * 1e18 / p.splitFactorSnapshot;
            if (p.size > 0) longs += base;
            else shorts += base;
        }
        assertEq(st.openInterestLong, longs, "OI long != records");
        assertEq(st.openInterestShort, shorts, "OI short != records");
        assertEq(st.livePositions, legs, "live positions != records");
    }
}
