// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMargin, MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";
import {SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";

/// @notice TradeExecutor price bundle checks: signer, signature, age, order, coverage of the traded
///         and held markets, and markets the bundle carries beyond them.
contract TradeExecutorBundleTest is TradeExecutorTestBase {
    // ── bundle: _verifyBundle ──

    function test_executeTradeIntent_whenBundleSignerNotAllowed_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _signQuotesWith({
            pk: OTHER_PK, quotes: _mktQuotes({mark: MARK, exec: MARK}), ts: uint64(vm.getBlockTimestamp())
        });
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenBundleSignatureMalformed_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        b.sig = hex"deadbeef";
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenBundleTampered_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        b.quotes[0].exec = 1990e18;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenBundleFutureDated_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _signQuotesAt(_mktQuotes({mark: MARK, exec: MARK}), uint64(vm.getBlockTimestamp() + 1));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.FutureBundle.selector, uint64(vm.getBlockTimestamp() + 1)));
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenBundleAtMaxAge_shouldExecute() public {
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        SignedTradeIntent memory first = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        vm.warp(vm.getBlockTimestamp() + MAX_BUNDLE_AGE);
        _exec(first, b, 1e18);
        assertEq(_positionSize(), 1e18);

        SignedTradeIntent memory second = _signAs(TRADER_PK, _intent({sizeDelta: 1e18}));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, uint64(MAX_BUNDLE_AGE + 1)));
        _exec(second, b, 1e18);
    }

    function test_executeTradeIntent_whenBundleUnsorted_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        MarketQuote[] memory p = new MarketQuote[](2);
        p[0] = MarketQuote({marketId: MKT2, mark: 1000e18, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        p[1] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        vm.expectRevert(IMargin.UnsortedBundle.selector);
        _exec(si, _signQuotes(p), 1e18);

        p[0] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        p[1] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        vm.expectRevert(IMargin.UnsortedBundle.selector);
        _exec(si, _signQuotes(p), 1e18);
    }

    function test_executeTradeIntent_whenTradedMarketNotInBundle_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, MKT));
        _exec(si, _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 1e18);
    }

    function test_executeTradeIntent_whenPriceIndexAddressesAnotherMarket_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b =
            _withFill(_bundle2({markA: MARK, execA: MARK, markB: 1000e18, execB: 1000e18}), si.intent, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, MKT));
        tradeExecutor.executeTradeIntent(si, b, 1, _noCommission()); // entry 1 prices MKT2
    }

    function test_executeTradeIntent_whenPriceIndexOutOfBundle_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), si.intent, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, MKT));
        tradeExecutor.executeTradeIntent(si, b, type(uint32).max, _noCommission());
    }

    function test_executeTradeIntent_whenHeldMarketNotInBundle_shouldRevert() public {
        TradeIntent memory openOther = _intentAs({account: SUB, sizeDelta: 1e18, collateral: 500e6});
        openOther.marketId = MKT2;
        // open position in MKT2
        _exec(_signAs(TRADER_PK, openOther), _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 1e18);

        // trade MKT without MKT2 in the bundle
        SignedTradeIntent memory si = _signAs(TRADER_PK, _intent({sizeDelta: 1e18}));
        vm.expectRevert(IMargin.MissingMark.selector);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    // ── bundle markets beyond the traded one ──

    function test_executeTradeIntent_whenBundleCarriesUntouchedMarket_shouldLeaveItsStateIntact() public {
        _pushDividend(MKT2, 3e18, -5e18);
        _pushDividend(MKT, 2e18, -4e18);
        IMarketRegistry.MarketState memory s2Before = marketRegistry.stateOf(MKT2);

        // the intent trades MKT only, MKT2 rides along in the bundle at mark 1,000
        _exec(
            _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6})),
            _bundle2({markA: MARK, execA: MARK, markB: 1000e18, execB: 0}),
            1e18
        );

        // the bundle's other market is only priced: indices, book and mark stay as they were
        IMarketRegistry.MarketState memory s2 = marketRegistry.stateOf(MKT2);
        assertEq(s2.accLong, 3e18);
        assertEq(s2.accShort, -5e18);
        assertEq(abi.encode(s2), abi.encode(s2Before));

        // the traded market's indices only move on pushes; the trade grows its book
        IMarketRegistry.MarketState memory s1 = marketRegistry.stateOf(MKT);
        assertEq(s1.accLong, 2e18);
        assertEq(s1.accShort, -4e18);
        assertEq(s1.openInterestLong, 1e18);
        assertEq(s1.markAt, vm.getBlockTimestamp());
    }

    function test_executeTradeIntent_whenBundleCarriesHeldMarket_shouldReadItsAccrualState() public {
        TradeIntent memory openOther = _intentAs({account: SUB, sizeDelta: 1e18, collateral: 500e6});
        openOther.marketId = MKT2;
        _exec(_signAs(TRADER_PK, openOther), _bundleFor({id: MKT2, mark: 1000e18, exec: 1000e18}), 1e18);

        // the intent trades MKT only, MKT2 rides along in the bundle at mark 1,000
        PriceBundle memory b = _bundle2({markA: MARK, execA: MARK, markB: 1000e18, execB: 0});
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), b);
        // the settle of MKT and the margin check over the held MKT2 leg each read their
        // market's accrual state from the registry
        uint16[] memory held = new uint16[](1);
        held[0] = MKT2;
        vm.expectCall(address(marketRegistry), abi.encodeCall(IMarketRegistry.accrualOf, (MKT)));
        vm.expectCall(address(marketRegistry), abi.encodeCall(IMarketRegistry.accrualsOf, (held)));
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: 1e18})), b, 1e18);
        assertEq(_positionSizeOn(SUB, MKT), 1e18);
        assertEq(_positionSizeOn(SUB, MKT2), 1e18);
    }

    function test_executeTradeIntent_whenBundleCarriesUnknownMarket_shouldIgnoreIt() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        MarketQuote[] memory p = new MarketQuote[](2);
        p[0] = MarketQuote({marketId: MKT, mark: MARK, exec: MARK, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        p[1] = MarketQuote({marketId: 99, mark: 1000e18, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});

        // a price for a market the account holds nothing in is inert, listed or not
        _exec(si, _signQuotes(p), 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenPausedMarketInBundle_shouldStillExecute() public {
        marketRegistry.setStatus(MKT2, IMarketRegistry.MarketStatus.PAUSED);

        // the paused market rides along in the bundle like any other
        PriceBundle memory b = _bundle2({markA: MARK, execA: MARK, markB: 1000e18, execB: 0});
        _exec(_signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6})), b, 1e18);
        assertEq(_positionSize(), 1e18);
    }
}
