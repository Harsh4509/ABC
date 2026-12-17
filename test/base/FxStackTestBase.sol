// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {LPEquity} from "src/LPEquity.sol";
import {MarginSnapshot, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {ScaleLib} from "src/libraries/ScaleLib.sol";

import {deployProxy} from "../helpers/Proxies.sol";
import {FullStackTestBase} from "./FullStackTestBase.sol";

/// @notice The full stack with two markets quoted in yen next to the two USD markets of the
///         base: NIK (the Nikkei, index units priced in JPY) and UJ (USD/JPY, USD units priced
///         in JPY per USD). Both sign fx = 1 / USDJPY. The LPEquity door is deployed so marks
///         and fx reach the registry by pushes as well as by trades.
///         Fixture ratios: IMR 10%, MMR 2%, BMR 0.5%, liquidation penalty 0.3%.
abstract contract FxStackTestBase is FullStackTestBase {
    uint64 internal constant WINDOW = 30;
    uint64 internal constant MAX_AGE = 300;

    // the spec's position: 100,000 USD of Nikkei at 38,000 with USDJPY 150
    uint192 internal constant NIK_ENTRY = 38_000e18;
    int256 internal constant NIK_UNITS = 394_736_842_105_263_157_894; // 394.7368…
    int256 internal constant UJ_UNITS = 100_000e18;
    uint256 internal constant CENT = 0.01e6; // collateral token units

    LPEquity internal lpEquity;
    uint16 internal NIK;
    uint16 internal UJ;

    function setUp() public virtual override {
        super.setUp();
        NIK = _listFreshMarket();
        UJ = _listFreshMarket();

        lpEquity = LPEquity(
            deployProxy(
                address(new LPEquity()),
                makeAddr("proxyAdmin"),
                abi.encodeCall(
                    LPEquity.initialize,
                    (address(this), address(am), address(marketRegistry), signer, MAX_BUNDLE_AGE, WINDOW, MAX_AGE)
                )
            )
        );
        lpEquity.setKeeper(keeper, true);
        marketRegistry.setLPEquity(address(lpEquity));
        am.setLPEquity(address(lpEquity));
    }

    /* ============================================================ */
    /* ========================== prices ========================== */
    /* ============================================================ */

    /// @dev USD per one yen at `usdjpy` yen per dollar (1e18).
    function _fx(uint256 usdjpy) internal pure returns (uint192) {
        return uint192(1e36 / usdjpy);
    }

    /// @dev A quote-currency price in USD at `fx`, floored: what the operator passes with a rate entry.
    function _usdPrice(uint256 price, uint256 fx) internal pure returns (uint256) {
        return price * fx / 1e18;
    }

    /// @dev An open quote with one price for mark and exec.
    function _open(uint16 id, uint192 price, uint192 fx) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: id, mark: price, exec: price, fx: fx, fillDelta: 0, session: Session.OPEN});
    }

    /// @dev A closed quote: the frozen last-close mark, no exec, the live fx.
    function _closed(uint16 id, uint192 mark, uint192 fx) internal pure returns (MarketQuote memory) {
        return MarketQuote({marketId: id, mark: mark, exec: 0, fx: fx, fillDelta: 0, session: Session.CLOSED});
    }

    /// @dev The Nikkei at `price` yen with USDJPY at `usdjpy`.
    function _nik(uint192 price, uint256 usdjpy) internal view returns (MarketQuote memory) {
        return _open(NIK, price, _fx(usdjpy));
    }

    /// @dev USD/JPY at `usdjpy`: the pair's own fx is its fx.
    function _uj(uint256 usdjpy) internal view returns (MarketQuote memory) {
        return _open(UJ, uint192(usdjpy), _fx(usdjpy));
    }

    /// @dev A quote on a USD-quoted market.
    function _usd(uint16 id, uint192 price) internal pure returns (MarketQuote memory) {
        return _open(id, price, 1e18);
    }

    function _p1(MarketQuote memory a) internal pure returns (MarketQuote[] memory p) {
        p = new MarketQuote[](1);
        p[0] = a;
    }

    /// @dev Two quotes, ascending by market id as the margin read requires.
    function _p2(MarketQuote memory a, MarketQuote memory b) internal pure returns (MarketQuote[] memory p) {
        p = new MarketQuote[](2);
        (p[0], p[1]) = a.marketId < b.marketId ? (a, b) : (b, a);
    }

    function _b1(MarketQuote memory a) internal view returns (PriceBundle memory) {
        return _signQuotes(_p1(a));
    }

    function _b2(MarketQuote memory a, MarketQuote memory b) internal view returns (PriceBundle memory) {
        return _signQuotes(_p2(a, b));
    }

    /* ============================================================ */
    /* ========================== actions ========================= */
    /* ============================================================ */

    /// @dev A fill-or-kill market order of `size` on `id`, filled in full against `b`.
    function _tradeOn(bytes32 account, uint16 id, int256 size, PriceBundle memory b) internal {
        TradeIntent memory o = _intent(size);
        o.account = account;
        o.marketId = id;
        uint256 fill = size == CLOSE_ALL ? SignedMath.abs(_splitAdjustedSize(account, id)) : SignedMath.abs(size);
        _exec(_signAs(TRADER_PK, o), b, fill);
    }

    /// @dev As _tradeOn, reporting the revert selector instead of reverting; zero on success.
    function _tryTradeOn(bytes32 account, uint16 id, int256 size, PriceBundle memory b) internal returns (bytes4) {
        TradeIntent memory o = _intent(size);
        o.account = account;
        o.marketId = id;
        return _tryExec(_signAs(TRADER_PK, o), b, SignedMath.abs(size));
    }

    /// @dev Moves collateral between main and `account` against `b`; reports the revert selector.
    function _tryFundWith(bytes32 account, int256 amount, PriceBundle memory b) internal returns (bytes4 err) {
        vm.prank(keeper);
        try tradeExecutor.executeFundingIntent(_signFundingAs(TRADER_PK, _fundingIntentAs(account, amount)), b) {
            return bytes4(0);
        } catch (bytes memory data) {
            if (data.length < 4) return bytes4(0xffffffff);
            assembly {
                err := mload(add(data, 0x20))
            }
        }
    }

    function _pushMarks(PriceBundle memory b) internal {
        vm.prank(keeper);
        lpEquity.pushMarks(b);
    }

    /* ============================================================ */
    /* =========================== reads ========================== */
    /* ============================================================ */

    function _splitAdjustedSize(bytes32 account, uint16 id) internal view returns (int256 size) {
        (size,) = positionManager.splitAdjustedPosition(account, id);
    }

    function _state(bytes32 account, MarketQuote[] memory p) internal view returns (MarginSnapshot memory) {
        return margin.state(account, p);
    }

    /// @dev The account's open value as Margin reads it: equity minus the ledger balance.
    function _openValue(bytes32 account, MarketQuote[] memory p) internal view returns (int256) {
        return margin.state(account, p).equity - ScaleLib.toSignedWad(am.balanceOf(account));
    }

    function _marketState(uint16 id) internal view returns (IMarketRegistry.MarketState memory) {
        return marketRegistry.stateOf(id);
    }

    /// @dev Token units as a signed wad amount, for comparing ledger moves with wad cash.
    function _wad(int256 units) internal pure returns (int256) {
        return units * int256(10 ** (18 - ScaleLib.DECIMALS));
    }
}
