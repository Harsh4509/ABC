// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {AccountExecutor} from "src/AccountExecutor.sol";
import {AccountManager} from "src/AccountManager.sol";
import {Margin} from "src/Margin.sol";
import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {AccountIntent, AccountOpKind} from "src/interfaces/IAccountExecutor.sol";
import {MarginMode, SubStatus} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarginState, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, Commission, FundingIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {CircleUsdcLib} from "./lib/CircleUsdc.sol";
import {DeployConfigLib} from "./lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry} from "./lib/DeploymentRegistry.sol";
import {IntentSigning} from "./lib/IntentSigning.sol";

/// @title  SmokeTrade
/// @notice End-to-end trade on a deployed system: a trader gets mock USDC, opens a cross
///         subaccount and deposits through the account door, opens a position through the trade
///         door against a bundle signed by the pricing signer, then closes it. The broadcaster is
///         the keeper and the pricing signer (the operator on testnets); the trader only signs.
///
///         Env: OPERATOR_PRIVATE_KEY (broadcaster = keeper + pricing signer + USDC minter),
///              TRADER_PRIVATE_KEY, and optionally MARKET_ID (1), MARK (1e18 USD, default 110000),
///              POSITION_SIZE (1e18 base units, default 0.1), DEPOSIT_USDC (whole dollars, default
///              10000). Not SIZE: the nix shell sets that to the binutils `size` tool.
contract SmokeTrade is Script {
    using AccountLib for address;
    using AccountLib for bytes32;

    // the nonce lane the smoke run signs on at each door, apart from the lanes a frontend uses
    uint192 internal constant SMOKE_LANE = uint192(uint256(keccak256("ostium.smoke-trade")));

    error SubNotOpen(bytes32 account);
    error PositionStillOpen(int128 size);

    struct Ctx {
        Deployment d;
        address trader;
        uint256 traderPk;
        uint256 signerPk;
        bytes32 sub;
        uint16 marketId;
        uint192 mark;
        int256 size;
        uint256 depositUnits;
    }

    function run() external {
        smoke(
            DeploymentRegistry.read(DeployConfigLib.deploymentName()),
            vm.envUint("TRADER_PRIVATE_KEY"),
            vm.envUint("OPERATOR_PRIVATE_KEY")
        );
    }

    /// @notice The whole smoke trade against `d`. Public so a test can run it on an in-process
    ///         deployment.
    function smoke(Deployment memory d, uint256 traderPk, uint256 operatorPk) public {
        Ctx memory c;
        c.d = d;
        c.traderPk = traderPk;
        c.trader = vm.addr(c.traderPk);
        c.signerPk = operatorPk;
        c.marketId = uint16(vm.envOr("MARKET_ID", uint256(1)));
        c.mark = uint192(vm.envOr("MARK", uint256(110_000)) * 1e18);
        c.size = vm.envOr("POSITION_SIZE", int256(0.1e18));
        c.depositUnits = vm.envOr("DEPOSIT_USDC", uint256(10_000)) * 1e6;

        vm.startBroadcast(c.signerPk);
        fundTrader(c);
        openSubaccount(c);
        deposit(c);
        fundSubaccount(c);
        openPosition(c);
        closePosition(c);
        vm.stopBroadcast();

        PositionManager pm = PositionManager(c.d.positionManager.proxy);
        (IPositionManager.Position memory pos,) = pm.positionOf(c.sub, c.marketId);
        if (pos.size != 0) revert PositionStillOpen(pos.size);
        AccountManager am = AccountManager(c.d.accountManager.proxy);
        console2.log("main ledger", am.balanceOf(c.trader.mainOf()));
        console2.log("sub ledger", am.balanceOf(c.sub));
        console2.log("LP ledger", am.balanceOf(am.lpAccount()));
    }

    /// @dev 1. The trader gets USDC from the mock's minter (the broadcaster).
    function fundTrader(Ctx memory c) internal {
        if (c.d.collateralTokenIsMock) CircleUsdcLib.mint(c.d.collateralToken, c.trader, c.depositUnits);
        console2.log("trader", c.trader, "USDC balance", IERC20(c.d.collateralToken).balanceOf(c.trader));
    }

    /// @dev 2. A cross subaccount through the account door.
    function openSubaccount(Ctx memory c) internal {
        AccountManager am = AccountManager(c.d.accountManager.proxy);
        AccountExecutor ae = AccountExecutor(c.d.accountExecutor.proxy);
        uint96 counter = am.nextSubId(c.trader);
        if (counter == 0) counter = 1; // main opens with the first sub and starts the counter at 1
        c.sub = c.trader.toAccount(AccountLib.toSubId(MarginMode.CROSS, uint88(counter)));

        AccountIntent memory o;
        o.signer = c.trader;
        o.kind = AccountOpKind.OPEN_SUB;
        o.mode = MarginMode.CROSS;
        o.account = c.trader.mainOf();
        o.nonce = nextAccountNonce(ae, c.trader);
        ae.executeAccountIntent(IntentSigning.signAccountIntent(c.traderPk, o, address(ae)), "");
        if (am.subStatusOf(c.sub) != SubStatus.OPEN) revert SubNotOpen(c.sub);
        console2.log("subaccount opened");
        console2.logBytes32(c.sub);
    }

    /// @dev 3. Deposit into main with an EIP-2612 permit, through the account door.
    function deposit(Ctx memory c) internal {
        AccountManager am = AccountManager(c.d.accountManager.proxy);
        AccountExecutor ae = AccountExecutor(c.d.accountExecutor.proxy);
        IERC20Permit token = IERC20Permit(c.d.collateralToken);

        AccountIntent memory o;
        o.signer = c.trader;
        o.kind = AccountOpKind.DEPOSIT;
        o.account = c.trader.mainOf();
        o.amount = c.depositUnits;
        o.nonce = nextAccountNonce(ae, c.trader);
        bytes memory permit = IntentSigning.signPermit(
            c.traderPk,
            c.trader,
            address(am),
            c.depositUnits,
            token.nonces(c.trader),
            block.timestamp + 1 hours,
            token.DOMAIN_SEPARATOR()
        );
        ae.executeAccountIntent(IntentSigning.signAccountIntent(c.traderPk, o, address(ae)), permit);
        console2.log("main ledger after deposit", am.balanceOf(c.trader.mainOf()));
    }

    /// @dev 4. Move half the deposit to the sub through the trade door's funding intent.
    function fundSubaccount(Ctx memory c) internal {
        MarketRegistry mr = MarketRegistry(c.d.marketRegistry.proxy);
        TradeExecutor te = TradeExecutor(c.d.tradeExecutor.proxy);
        AccountManager am = AccountManager(c.d.accountManager.proxy);
        PriceBundle memory bundle = IntentSigning.signBundle(
            c.signerPk, quotes(c.marketId, c.mark, 0, 0), uint64(block.timestamp), address(mr)
        );
        FundingIntent memory o;
        o.signer = c.trader;
        o.account = c.sub;
        o.amount = int256(c.depositUnits / 2);
        o.nonce = nextTradeNonce(te, c.trader);
        te.executeFundingIntent(IntentSigning.signFundingIntent(c.traderPk, o, address(te)), bundle);
        console2.log("sub ledger after funding", am.balanceOf(c.sub));
    }

    /// @dev 5. Buy `size` at the bundle's exec, the whole size in one fill.
    function openPosition(Ctx memory c) internal {
        MarketRegistry mr = MarketRegistry(c.d.marketRegistry.proxy);
        TradeExecutor te = TradeExecutor(c.d.tradeExecutor.proxy);
        PriceBundle memory bundle = IntentSigning.signBundle(
            c.signerPk, quotes(c.marketId, c.mark, c.mark * 1001 / 1000, c.size), uint64(block.timestamp), address(mr)
        );
        TradeIntent memory o;
        o.signer = c.trader;
        o.account = c.sub;
        o.marketId = c.marketId;
        o.sAtCreation = mr.splitFactorOf(c.marketId);
        o.sizeDelta = c.size;
        o.nonce = nextTradeNonce(te, c.trader);
        Commission memory noCommission;
        // the bundle holds one quote, at index 0
        te.executeTradeIntent(IntentSigning.signTradeIntent(c.traderPk, o, address(te)), bundle, 0, noCommission);
        logPosition("after open", c, bundle.quotes);
    }

    /// @dev 6. Close everything at a slightly higher mark.
    function closePosition(Ctx memory c) internal {
        MarketRegistry mr = MarketRegistry(c.d.marketRegistry.proxy);
        TradeExecutor te = TradeExecutor(c.d.tradeExecutor.proxy);
        PositionManager pm = PositionManager(c.d.positionManager.proxy);
        uint192 mark = c.mark * 1005 / 1000;
        // the fill is signed with the exec price: the whole position, toward flat
        (int256 size,) = pm.splitAdjustedPosition(c.sub, c.marketId);
        PriceBundle memory bundle = IntentSigning.signBundle(
            c.signerPk, quotes(c.marketId, mark, mark * 999 / 1000, -size), uint64(block.timestamp), address(mr)
        );
        TradeIntent memory o;
        o.signer = c.trader;
        o.account = c.sub;
        o.marketId = c.marketId;
        o.sAtCreation = mr.splitFactorOf(c.marketId);
        o.sizeDelta = CLOSE_ALL;
        o.reduceOnly = true;
        o.nonce = nextTradeNonce(te, c.trader);
        Commission memory noCommission;
        // the bundle holds one quote, at index 0
        te.executeTradeIntent(IntentSigning.signTradeIntent(c.traderPk, o, address(te)), bundle, 0, noCommission);
        logPosition("after close", c, bundle.quotes);
    }

    /// @dev Nonces are lane(192) | seq(64), and a lane executes its seqs strictly in order.
    ///      The smoke run keeps its own lane on each door and takes the lane's next seq, so reruns
    ///      line up.
    function nextTradeNonce(TradeExecutor te, address trader) internal view returns (uint256) {
        return NonceLib.pack(SMOKE_LANE, te.nextSeq(trader, SMOKE_LANE));
    }

    /// @dev The account door's twin of nextTradeNonce, on its own lanes.
    function nextAccountNonce(AccountExecutor ae, address trader) internal view returns (uint256) {
        return NonceLib.pack(SMOKE_LANE, ae.nextSeq(trader, SMOKE_LANE));
    }

    /// @dev One USD-quoted entry carrying the fill the exec price is signed for.
    function quotes(uint16 marketId, uint192 mark, uint192 exec, int256 fillDelta)
        internal
        pure
        returns (MarketQuote[] memory p)
    {
        p = new MarketQuote[](1);
        p[0] = MarketQuote({
            marketId: marketId, mark: mark, exec: exec, fx: 1e18, fillDelta: fillDelta, session: Session.OPEN
        });
    }

    function logPosition(string memory label, Ctx memory c, MarketQuote[] memory p) internal view {
        PositionManager pm = PositionManager(c.d.positionManager.proxy);
        Margin margin = Margin(c.d.margin.proxy);
        (IPositionManager.Position memory pos,) = pm.positionOf(c.sub, c.marketId);
        MarginSnapshot memory s = margin.state(c.sub, p);
        console2.log(label);
        console2.log("  size (1e18)", pos.size);
        console2.log("  entry (1e18)", pos.entryPrice);
        console2.log("  equity (1e18)", s.equity);
        console2.log("  imr / mmrOpen (1e18)", s.imr, s.mmrOpen);
        console2.log("  closedGains (1e18)", s.closedGains);
        console2.log("  margin state", uint8(margin.classify(c.sub, p)));
    }
}
