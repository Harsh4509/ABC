// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {console2} from "forge-std/console2.sol";

import {IAccountManager} from "src/interfaces/IAccountManager.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {Commission, FundingIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";

/// @notice Gas of the keeper operations at a fixed load: an account holding 1, 5 or 20 markets,
///         priced by a bundle carrying exactly those markets. Every measured operation is one
///         transaction (the suite runs isolated) on an account, a lane and markets that traded
///         before, charged a commission split between two recipients. Each test logs one
///         `BENCH|<name>|<gas>` line.
contract GasBenchTest is FullStackTestBase {
    uint192 internal constant LANE = 0xBE7C;
    uint64 internal constant RATE = 0.0005e18;
    uint192 internal constant UP = 2100e18;
    uint192 internal constant DOWN = 1820e18;
    int256 internal constant UNIT = 1e18;

    address internal partner;
    address internal treasury;
    address internal lpEquity;
    uint16[] internal _ids;
    uint64 internal _seq;

    function setUp() public override {
        super.setUp();
        positionManager.setMaxMarketsPerAccount(20);
        _ids.push(MKT);
        _ids.push(MKT2);
        for (uint256 i = 2; i < 20; ++i) {
            _ids.push(_listMarket());
        }
        partner = makeAddr("partner");
        treasury = makeAddr("treasury");
        lpEquity = makeAddr("lpEquity");
        _fund(partner, 1e6);
        _fund(treasury, 1e6);
        marketRegistry.setLPEquity(lpEquity);

        // the account, its lane and the commission recipients have all been used before
        _fundSub(25e6);
        _trade({index: 0, delta: UNIT / 10, held: 1, px: MARK});
        _trade({index: 0, delta: -UNIT / 10, held: 1, px: MARK});
    }

    /* ---------------------------- open -------------------------- */

    function test_bench_open_01() public {
        _benchOpen(1);
    }

    function test_bench_open_05() public {
        _benchOpen(5);
    }

    function test_bench_open_20() public {
        _benchOpen(20);
    }

    /* -------------------------- increase ------------------------ */

    function test_bench_increase_01() public {
        _benchTrade("increase", 1, UNIT, MARK);
    }

    function test_bench_increase_05() public {
        _benchTrade("increase", 5, UNIT, MARK);
    }

    function test_bench_increase_20() public {
        _benchTrade("increase", 20, UNIT, MARK);
    }

    /* --------------------------- reduce ------------------------- */

    function test_bench_reduce_01() public {
        _benchTrade("reduce", 1, -UNIT / 2, UP);
    }

    function test_bench_reduce_05() public {
        _benchTrade("reduce", 5, -UNIT / 2, UP);
    }

    function test_bench_reduce_20() public {
        _benchTrade("reduce", 20, -UNIT / 2, UP);
    }

    /* ---------------------------- close ------------------------- */

    function test_bench_close_01() public {
        _benchTrade("close", 1, -UNIT, UP);
    }

    function test_bench_close_05() public {
        _benchTrade("close", 5, -UNIT, UP);
    }

    function test_bench_close_20() public {
        _benchTrade("close", 20, -UNIT, UP);
    }

    /* --------------------------- funding ------------------------ */

    function test_bench_funding_01() public {
        _benchFunding(1);
    }

    function test_bench_funding_05() public {
        _benchFunding(5);
    }

    function test_bench_funding_20() public {
        _benchFunding(20);
    }

    /* -------------------------- liquidate ----------------------- */

    function test_bench_liquidate_01() public {
        _benchLiquidate(1);
    }

    function test_bench_liquidate_05() public {
        _benchLiquidate(5);
    }

    function test_bench_liquidate_20() public {
        _benchLiquidate(20);
    }

    /* ----------------------------- other ------------------------ */

    /// @dev The first position of a subaccount that never traded, signed in a lane never used.
    function test_bench_openFirstEver() public {
        _fundSubAs(SUB2, 300e6);
        TradeIntent memory o = _intent(UNIT);
        o.account = SUB2;
        o.maxCommissionRate = RATE;
        MarketQuote[] memory p = _quotes(1, MARK);
        p[0].fillDelta = UNIT;
        _execSignedCharging(_signAs(TRADER_PK, o), _signQuotes(p), _commission());
        _log("openFirstEver", 1);
    }

    /// @dev One market of a keeper mark push.
    function test_bench_applyMark() public {
        _book(1, 300e6);
        IMarketRegistry.Mark memory mark =
            IMarketRegistry.Mark({price: UP, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())});
        vm.prank(lpEquity);
        marketRegistry.applyMark(_ids[0], mark);
        _log("applyMark", 1);
    }

    /* ---------------------------- helpers ----------------------- */

    /// @dev Opens the account's `held`-th market.
    function _benchOpen(uint256 held) internal {
        _book(held - 1, int256(held) * 300e6);
        _trade({index: held - 1, delta: UNIT, held: held, px: MARK});
        _log("open", held);
    }

    /// @dev Trades the first of the account's `held` markets at `px`.
    function _benchTrade(string memory name, uint256 held, int256 delta, uint192 px) internal {
        _book(held, int256(held + 1) * 300e6);
        _trade({index: 0, delta: delta, held: held, px: px});
        _log(name, held);
    }

    /// @dev Moves collateral from main into the account holding `held` markets.
    function _benchFunding(uint256 held) internal {
        _book(held, int256(held) * 300e6);
        FundingIntent memory o = _fundingIntentAs(SUB, 100e6);
        o.nonce = NonceLib.pack(LANE, _seq++);
        _execFunding(_signFundingAs(TRADER_PK, o), _signQuotes(_quotes(held, MARK)));
        _log("funding", held);
    }

    /// @dev Liquidates one leg of an account holding `held` markets, after a fall that leaves it
    ///      between its maintenance and backstop lines.
    function _benchLiquidate(uint256 held) internal {
        _book(held, int256(held) * 210e6 - 24.8e6);
        MarketQuote[] memory p = _quotes(held, DOWN);
        p[0].fillDelta = -UNIT;
        PriceBundle memory b = _signQuotes(p);
        Commission memory commission = _commission();
        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, b, commission);
        _log("liquidate", held);
    }

    /// @dev Adds `collateral` to SUB, then opens one unit long in each of its first `held` markets.
    function _book(uint256 held, int256 collateral) internal {
        _fundSub(collateral);
        for (uint256 i; i < held; ++i) {
            _trade({index: i, delta: UNIT, held: i + 1, px: MARK});
        }
    }

    /// @dev Fills `delta` on SUB's market at `index`, against a bundle of its first `held`
    ///      markets at `px`, in the shared lane.
    function _trade(uint256 index, int256 delta, uint256 held, uint192 px) internal {
        TradeIntent memory o = _intent(delta);
        o.marketId = _ids[index];
        o.maxCommissionRate = RATE;
        o.nonce = NonceLib.pack(LANE, _seq++);
        MarketQuote[] memory p = _quotes(held, px);
        p[index].fillDelta = delta;
        _execSignedCharging(_signAs(TRADER_PK, o), _signQuotes(p), _commission());
    }

    /// @dev Quotes for the first `held` markets, mark and exec at `px`.
    function _quotes(uint256 held, uint192 px) internal view returns (MarketQuote[] memory p) {
        p = new MarketQuote[](held);
        for (uint256 i; i < held; ++i) {
            p[i] = MarketQuote({marketId: _ids[i], mark: px, exec: px, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        }
    }

    /// @dev RATE split evenly between two recipients.
    function _commission() internal view returns (Commission memory commission) {
        commission.rate = RATE;
        commission.shares = new IAccountManager.CommissionShare[](2);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: partner, share: 0.5e18});
        commission.shares[1] = IAccountManager.CommissionShare({recipient: treasury, share: 0.5e18});
    }

    /// @dev Logs the gas of the last call under `name` at `held` markets.
    function _log(string memory name, uint256 held) internal view {
        uint256 gasUsed = vm.lastCallGas().gasTotalUsed;
        console2.log(string.concat("BENCH|", name, "|", vm.toString(held), "|", vm.toString(gasUsed)));
    }
}
