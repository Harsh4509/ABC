// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {Test} from "forge-std/Test.sol";

import {AccountManager} from "src/AccountManager.sol";
import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {MarginMode} from "src/interfaces/IAccountManager.sol";
import {Commission} from "src/interfaces/IExecutorBase.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {grantAllRoles} from "../helpers/AdminCalls.sol";
import {BundleLib, Reduction} from "../helpers/BundleLib.sol";
import {CallRecorder} from "../helpers/CallRecorder.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockMarketRegistry} from "../mocks/MockMarketRegistry.sol";
import {MockPositionManager} from "../mocks/MockPositionManager.sol";

/// @notice Shared base for every test contract: deploys + wires the PM/MR mocks, the
///         AccountManager, Margin and the two executor doors, and provides fixtures/builders.
///         Thresholds are per-market fractions now (MarketRegistry.riskParamsOf); the fixture
///         derives them from the same multipliers the spec examples used — mmrFrac = imrFrac ×
///         0.5 and bmrFrac = imrFrac × 0.175
///         (doc: "BMR ≈ 35% of MMR") — so the Liquidations-doc examples come out EXACT.
abstract contract MarginTestBase is Test {
    using SafeCast for int256;
    using SafeCast for uint256;
    using AccountLib for address;
    using AccountLib for bytes32;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant MMR_MULT = 0.5e18;
    uint256 internal constant BMR_MULT = 0.175e18;
    uint64 internal constant MAX_BUNDLE_AGE = 60;

    // spec-example markets (mmrFrac = imrFrac × 0.5)
    uint16 internal constant BTC = 1; // imr 2.4% → mmr 1.2%, bmr 0.42%
    uint16 internal constant ETH = 2; // imr 2.0% → mmr 1.0%, bmr 0.35%
    uint16 internal constant AAPL = 3; // imr 3.0% → mmr 1.5%
    uint16 internal constant CL = 4; // imr 3.0% → mmr 1.5%, bmr 0.525%
    uint64 internal constant PENALTY_RATE = 3e15; // 0.30%

    uint256 internal constant SIGNER_PK = 0xA11CE;
    address internal signer;
    address internal keeper;
    address internal alice = address(0xA11);
    address internal accountExecutor;
    address internal lp;

    CallRecorder internal rec;
    AccountManager internal am;
    MockERC20 internal token;
    MockPositionManager internal pm;
    MockMarketRegistry internal mr;
    Margin internal margin;
    LiquidationExecutor internal liquidationExecutor;
    TradeExecutor internal tradeExecutor;

    bytes32 internal sub; // alice's default cross subaccount

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        signer = vm.addr(SIGNER_PK);
        keeper = makeAddr("keeper");
        accountExecutor = makeAddr("accountExecutor");
        lp = makeAddr("lp");

        rec = new CallRecorder();
        pm = new MockPositionManager(rec);
        mr = new MockMarketRegistry();
        token = new MockERC20(ScaleLib.DECIMALS);

        // deploy behind transparent proxies, mirroring the PM/MR deployment shape
        address proxyAdmin = makeAddr("proxyAdmin");
        am = AccountManager(
            deployProxy(
                address(new AccountManager()),
                proxyAdmin,
                abi.encodeCall(AccountManager.initialize, (address(this), address(token)))
            )
        );
        margin = Margin(
            deployProxy(
                address(new Margin()),
                proxyAdmin,
                abi.encodeCall(Margin.initialize, (address(this), address(am), address(pm), address(mr)))
            )
        );
        liquidationExecutor = LiquidationExecutor(
            deployProxy(
                address(new LiquidationExecutor()),
                proxyAdmin,
                abi.encodeCall(
                    LiquidationExecutor.initialize,
                    (address(this), address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE)
                )
            )
        );
        tradeExecutor = TradeExecutor(
            deployProxy(
                address(new TradeExecutor()),
                proxyAdmin,
                abi.encodeCall(
                    TradeExecutor.initialize,
                    (address(this), address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE, 0)
                )
            )
        );
        grantAllRoles(address(am), address(this));
        grantAllRoles(address(margin), address(this));
        grantAllRoles(address(liquidationExecutor), address(this));
        grantAllRoles(address(tradeExecutor), address(this));
        liquidationExecutor.setKeeper(keeper, true);
        tradeExecutor.setKeeper(keeper, true);
        // the deploy makes every named role a halter; the test contract holds them all
        liquidationExecutor.setHalter(address(this), true);
        tradeExecutor.setHalter(address(this), true);
        am.setTradeExecutor(address(tradeExecutor));
        am.setAccountExecutor(accountExecutor);
        am.setLiquidationExecutor(address(liquidationExecutor));
        am.setLP(lp);
        am.setPositionManager(address(pm));

        addMarket(BTC, 2.4e16);
        addMarket(ETH, 2.0e16);
        addMarket(AAPL, 3.0e16);
        addMarket(CL, 3.0e16);

        sub = openSub(alice);
    }

    /// @dev Registers a market with mmr/bmr fractions derived from imr by the spec-example
    ///      multipliers, mirroring the old global-multiplier fixture exactly.
    function addMarket(uint16 marketId, uint64 imrFrac) internal {
        mr.setMarket(
            marketId,
            imrFrac,
            (uint256(imrFrac) * MMR_MULT / WAD).toUint64(),
            (uint256(imrFrac) * BMR_MULT / WAD).toUint64(),
            PENALTY_RATE
        );
    }

    // ── account / position fixtures ──
    function acct(address master, uint96 subId) internal pure returns (bytes32) {
        return bytes32((uint256(uint160(master)) << 96) | uint256(subId));
    }

    /// @dev Opens a cross subaccount for `master` through the account-door role.
    function openSub(address master) internal returns (bytes32) {
        vm.prank(accountExecutor);
        return master.toAccount(am.openSubaccountFor(master, MarginMode.CROSS));
    }

    /// @dev Ledger balances are collateral token units (USDC 6 decimals), not wad. Allowance-funded
    ///      deposit into the master's main (the zeroed permit is swallowed by the try/catch), then
    ///      allocated to `account` through the trade-door role.
    function fund(bytes32 account, uint256 units) internal {
        if (units == 0) return;
        address master = account.getMaster();
        token.mint(master, units);
        vm.prank(master);
        token.approve(address(am), units);
        vm.prank(accountExecutor);
        am.depositWithOptionalPermit(master, master.mainOf(), units, "");
        vm.prank(address(tradeExecutor));
        am.moveFor(master.mainOf(), account, units);
    }

    function fundLP(uint256 units) internal {
        token.mint(lp, units);
        vm.startPrank(lp);
        token.approve(address(am), units);
        am.depositFromLP(units);
        vm.stopPrank();
    }

    function setPos(bytes32 account, uint16 marketId, int128 size, uint128 entry) internal {
        pm.setPosition(account, marketId, size, entry);
    }

    // ── price builders ──
    function px(uint16 marketId, uint192 mark) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: marketId, mark: mark, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    function pxE(uint16 marketId, uint192 mark, uint192 exec) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: marketId, mark: mark, exec: exec, fx: 1e18, fillDelta: 0, session: Session.OPEN});
    }

    function pxC(uint16 marketId, uint192 mark) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: marketId, mark: mark, exec: 0, fx: 1e18, fillDelta: 0, session: Session.CLOSED});
    }

    /// @dev An open print of a market quoted in another currency: `fx` is USD per quote unit.
    function pxFx(uint16 marketId, uint192 mark, uint192 fx) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: marketId, mark: mark, exec: 0, fx: fx, fillDelta: 0, session: Session.OPEN});
    }

    /// @dev A closed session of such a market: the mark is frozen, the rate is live.
    function pxFxC(uint16 marketId, uint192 mark, uint192 fx) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: marketId, mark: mark, exec: 0, fx: fx, fillDelta: 0, session: Session.CLOSED});
    }

    /// @dev A CLOSING session: tradable, so it carries an exec like an open print.
    function pxClosing(uint16 marketId, uint192 mark, uint192 exec) internal pure returns (MarketQuote memory) {
        return
            MarketQuote({marketId: marketId, mark: mark, exec: exec, fx: 1e18, fillDelta: 0, session: Session.CLOSING});
    }

    function quotes1(MarketQuote memory a) internal pure returns (MarketQuote[] memory p) {
        p = new MarketQuote[](1);
        p[0] = a;
    }

    function quotes2(MarketQuote memory a, MarketQuote memory b) internal pure returns (MarketQuote[] memory p) {
        p = new MarketQuote[](2);
        p[0] = a;
        p[1] = b;
    }

    function quotes3(MarketQuote memory a, MarketQuote memory b, MarketQuote memory c)
        internal
        pure
        returns (MarketQuote[] memory p)
    {
        p = new MarketQuote[](3);
        p[0] = a;
        p[1] = b;
        p[2] = c;
    }

    // ── bundle signing ──
    function signedBundle(MarketQuote[] memory quotes, uint64 timestamp) internal view returns (PriceBundle memory) {
        return signedBundleAs(quotes, timestamp, SIGNER_PK, address(mr), vm.getChainId());
    }

    function bundle(MarketQuote[] memory quotes) internal view returns (PriceBundle memory) {
        return signedBundle(quotes, vm.getBlockTimestamp().toUint64());
    }

    function signedBundleAs(
        MarketQuote[] memory quotes,
        uint64 timestamp,
        uint256 pk,
        address verifyingContract,
        uint256 chainId
    ) internal pure returns (PriceBundle memory b) {
        bytes32 digest = BundleLib.digest(quotes, timestamp, verifyingContract, chainId);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        b = PriceBundle({quotes: quotes, timestamp: timestamp, sig: abi.encodePacked(r, s, v)});
    }

    // ── plan builders ──
    /// @dev One plan leg: the signed fill of `marketId`, negative to reduce a long.
    function red(uint16 marketId, int256 fillDelta) internal pure returns (Reduction memory) {
        return Reduction({marketId: marketId, fillDelta: fillDelta});
    }

    /// @dev The bundle carrying `plan` as the signed fills of its entries, the way the pricing
    ///      engine signs a liquidation. A bundle the pricing signer signed is signed again over
    ///      the new entries; any other signature is left as it is, so a test of a bad signature
    ///      still fails on the signature. No external call: safe after vm.prank or an armed
    ///      expectation.
    function planned(PriceBundle memory b, Reduction[] memory plan) internal view returns (PriceBundle memory) {
        bool genuine = keccak256(b.sig) == keccak256(signedBundle(b.quotes, b.timestamp).sig);
        BundleLib.setPlan(b, plan);
        if (genuine) b.sig = signedBundle(b.quotes, b.timestamp).sig;
        return b;
    }

    function plan1(Reduction memory a) internal pure returns (Reduction[] memory p) {
        p = new Reduction[](1);
        p[0] = a;
    }

    function plan2(Reduction memory a, Reduction memory b) internal pure returns (Reduction[] memory p) {
        p = new Reduction[](2);
        p[0] = a;
        p[1] = b;
    }

    // ── convenience ──
    function liqAs(address caller, bytes32 account, Reduction[] memory reductions, PriceBundle memory b) internal {
        vm.prank(caller);
        liquidationExecutor.liquidate(account, planned(b, reductions), _noCommission());
    }

    /// @dev The keeper liquidates against a bundle that already carries its plan.
    function liqPlanned(bytes32 account, PriceBundle memory b) internal {
        vm.prank(keeper);
        liquidationExecutor.liquidate(account, b, _noCommission());
    }

    /// @dev A liquidation charged no commission.
    function _noCommission() internal pure returns (Commission memory commission) {}

    function liq(bytes32 account, Reduction[] memory reductions, PriceBundle memory b) internal {
        liqAs(keeper, account, reductions, b);
    }

    function backstop(bytes32 account, PriceBundle memory b) internal {
        vm.prank(keeper);
        liquidationExecutor.backstopLiquidate(account, b);
    }

    /// @dev The sequence number the next successful keeper operation will carry.
    function nextSeq() internal view returns (uint64) {
        return liquidationExecutor.opSeq() + 1;
    }

    function assertCall(uint256 index, string memory expected) internal view {
        assertEq(rec.entryAt(index), expected, "unexpected call order");
    }
}
