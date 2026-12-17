// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {Reduction} from "../helpers/BundleLib.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IMargin, MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";

/// @notice Security probe, found by the LP book invariant under a non-default seed: on a
///         market without a min size, a position of a few wei rounds to zero size after a
///         reverse split while its record stays live. Margin.state then reverts MissingMark
///         for the whole cross account, so nothing that reads margin works on it: no trade,
///         no withdrawal, no liquidation of its other legs. closeDust refuses a zero size
///         against a zero min size; only a market-wide pause and forceClose clear it.
///         These tests pin today's behavior; flip them when the zero-size leg is handled.
contract DustAfterReverseSplitTest is FullStackTestBase {
    function setUp() public override {
        super.setUp();
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6}); // the real leg, on MKT
        _openOn(MKT2, -1); // one wei short on MKT2, which has no size rules
        marketRegistry.pushSplit(MKT2, 0.5e18); // a 1:2 reverse split: 1 wei × 0.5 floors to 0
    }

    function test_reverseSplit_whenPositionRoundsToZero_shouldBrickMarginForTheWholeAccount() public {
        (int256 size,) = positionManager.splitAdjustedPosition(SUB, MKT2);
        assertEq(size, 0, "the split leaves a zero size");
        assertEq(positionManager.countOf(SUB), 2, "but the record is still live");

        MarketQuote[] memory q = _quotes(MARK);
        vm.expectRevert(IMargin.MissingMark.selector);
        margin.state(SUB, q);

        // the trader cannot trade the healthy leg, nor take margin out
        TradeIntent memory o = _intentAs({account: SUB, sizeDelta: -1e18, collateral: 0});
        PriceBundle memory b = _withFill(_bundle2(MARK, MARK, _mark2(), _mark2()), o, 1e18);
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        vm.prank(keeper);
        vm.expectRevert(IMargin.MissingMark.selector);
        tradeExecutor.executeTradeIntent(si, b, 0, _noCommission());
        assertEq(_tryFundAt(SUB, -100e6, MARK), IMargin.MissingMark.selector);
    }

    function test_reverseSplit_whenPositionRoundsToZero_shouldMakeTheAccountUnliquidatable() public {
        // MKT crashes 25%: the 10-long on 3,000 of collateral is far underwater
        uint192 crash = MARK * 3 / 4;
        Reduction[] memory plan = new Reduction[](1);
        plan[0] = Reduction({marketId: MKT, fillDelta: -5e18});
        PriceBundle memory b = _withPlan(_bundle2(crash, crash, _mark2(), _mark2()), plan);
        vm.prank(keeper);
        vm.expectRevert(IMargin.MissingMark.selector);
        liquidationExecutor.liquidate(SUB, b, _noCommission());

        PriceBundle memory bs = _bundle2(crash, 0, _mark2(), 0);
        vm.prank(keeper);
        vm.expectRevert(IMargin.MissingMark.selector);
        liquidationExecutor.backstopLiquidate(SUB, bs);
    }

    function test_reverseSplit_whenPositionRoundsToZero_closeDustRefusesAndOnlyForceCloseClears() public {
        PriceBundle memory b = _bundle2(MARK, 0, _mark2(), 0);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, MKT2, 0, uint96(0)));
        liquidationExecutor.closeDust(SUB, MKT2, b, 1);

        // the way out stops the whole market: pause it, then force close the record
        marketRegistry.pauseMarkets(_ids(MKT2));
        vm.prank(keeper);
        liquidationExecutor.forceClose(SUB, MKT2, b, 1);
        assertEq(positionManager.countOf(SUB), 1);
        margin.state(SUB, _quotes(MARK)); // readable again
    }

    /* ------------------------------- helpers ------------------------------ */

    function _openOn(uint16 id, int256 size) internal {
        TradeIntent memory o = _intentAs({account: SUB, sizeDelta: size, collateral: 0});
        o.marketId = id;
        _exec(_signAs(TRADER_PK, o), _bundle2(MARK, MARK, MARK, MARK), SignedMath.abs(size));
    }

    /// @dev MKT2's mark at its current split scale.
    function _mark2() internal view returns (uint192) {
        return uint192(uint256(MARK) * 1e18 / marketRegistry.splitFactorOf(MKT2));
    }

    function _quotes(uint192 mark) internal view returns (MarketQuote[] memory) {
        return _mktQuotes2(mark, mark, _mark2(), _mark2());
    }

    function _ids(uint16 id) internal pure returns (uint16[] memory ids) {
        ids = new uint16[](1);
        ids[0] = id;
    }
}
