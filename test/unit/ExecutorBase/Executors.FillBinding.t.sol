// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarginState} from "src/interfaces/IMargin.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";
import {CLOSE_ALL, ITradeExecutor, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";
import {BundleLib} from "../../helpers/BundleLib.sol";

/// @notice The fill a trade applies, and each leg a liquidation reduces, is the one the pricing
///         engine signed with the exec price: size and side come from the market's quote, never
///         from the keeper. Every other door ignores the field.
contract ExecutorsFillBindingTest is FullStackTestBase {
    /* ============================================================ */
    /* ===================== signature binding ==================== */
    /* ============================================================ */

    function test_executeTradeIntent_whenFillChangedAfterSigning_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), si.intent, 1e18);

        // the keeper cannot resize a signed fill
        b.quotes[0].fillDelta = 2e18;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _execSigned(si, b);

        // nor flip its side
        b.quotes[0].fillDelta = -1e18;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _execSigned(si, b);

        b.quotes[0].fillDelta = 1e18;
        _execSigned(si, b);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenFxChangedAfterSigning_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), si.intent, 1e18);
        b.quotes[0].fx = 2e18;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _execSigned(si, b);
    }

    /// A bundle signed over the old types (MarketPrice, without fx and fillDelta) does not
    /// verify: a signer that has not migrated cannot price anything.
    function test_executeTradeIntent_whenBundleSignedWithTheOldEntryType_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), si.intent, 1e18);

        bytes32 oldEntryType = keccak256("MarketPrice(uint16 marketId,uint192 mark,uint192 exec,uint8 session)");
        bytes32 oldBundleType = keccak256(
            "PriceBundle(MarketPrice[] prices,uint64 timestamp)MarketPrice(uint16 marketId,uint192 mark,uint192 exec,uint8 session)"
        );
        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = keccak256(
            abi.encode(oldEntryType, b.quotes[0].marketId, b.quotes[0].mark, b.quotes[0].exec, b.quotes[0].session)
        );
        bytes32 structHash = keccak256(abi.encode(oldBundleType, keccak256(abi.encodePacked(hashes)), b.timestamp));
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", BundleLib.pricingDomainSeparator(address(marketRegistry), block.chainid), structHash
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, digest);
        b.sig = abi.encodePacked(r, s, v);

        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        _execSigned(si, b);
    }

    /* ============================================================ */
    /* ============================ side ========================== */
    /* ============================================================ */

    function test_executeTradeIntent_whenSellFillForBuyIntent_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _setFill(_bundle({mark: MARK, exec: MARK}), 0, -1e18);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        _execSigned(si, b);
    }

    function test_executeTradeIntent_whenBuyFillForSellIntent_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: -1e18, collateral: 500e6}));
        PriceBundle memory b = _setFill(_bundle({mark: MARK, exec: MARK}), 0, 1e18);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        _execSigned(si, b);
    }

    function test_executeTradeIntent_whenCloseAllFilledOnPositionsSide_shouldRevert() public {
        // a long closes by selling: a buy fill would double it
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        SignedTradeIntent memory closeLong = _signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL}));
        PriceBundle memory buy = _setFill(_bundle({mark: MARK, exec: MARK}), 0, 10e18);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        _execSigned(closeLong, buy);
        assertEq(_positionSize(), 10e18);

        // a short closes by buying
        _openFundedAs({account: SUB2, size: -10e18, collateral: 3000e6});
        TradeIntent memory o = _intent({sizeDelta: CLOSE_ALL});
        o.account = SUB2;
        PriceBundle memory sell = _setFill(_bundle({mark: MARK, exec: MARK}), 0, -10e18);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        _execSigned(_signAs(TRADER_PK, o), sell);
        assertEq(_positionSizeOf(SUB2), -10e18);
    }

    function test_executeTradeIntent_whenReduceOnlyFilledOnPositionsSide_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory o = _marketIntent({sizeDelta: -4e18});
        o.reduceOnly = true;
        PriceBundle memory buy = _setFill(_bundle({mark: MARK, exec: MARK}), 0, 4e18);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        _execSigned(_signAs(TRADER_PK, o), buy);
        assertEq(_positionSize(), 10e18);
    }

    /* ============================================================ */
    /* ============================ size ========================== */
    /* ============================================================ */

    function test_executeTradeIntent_whenExecSignedWithoutFill_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK}); // fillDelta 0
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, 0, 1e18));
        _execSigned(si, b);
    }

    function test_executeTradeIntent_whenFillIsMostNegativeInt_shouldRevertWithoutOverflow() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: -1e18, collateral: 500e6}));
        PriceBundle memory b = _setFill(_bundle({mark: MARK, exec: MARK}), 0, type(int256).min);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidFill.selector, uint256(1) << 255, 1e18));
        _execSigned(si, b);
    }

    function test_executeTradeIntent_whenTwoBundlesFillPartially_shouldSumTheSignedSizes() public {
        _fundSub(3000e6);
        TradeIntent memory limit = _limitIntent({sizeDelta: 10e18, limit: 2000e18});
        SignedTradeIntent memory si = _signAs(TRADER_PK, limit);

        _execSigned(si, _setFill(_bundle({mark: MARK, exec: MARK}), 0, 4e18));
        assertEq(_positionSize(), 4e18);
        _execSigned(si, _setFill(_bundle({mark: MARK, exec: MARK}), 0, 6e18));
        assertEq(_positionSize(), 10e18);
    }

    function testFuzz_executeTradeIntent_shouldMoveThePositionByExactlyTheSignedFill(
        uint256 sizeSeed,
        uint256 fillSeed,
        bool sells
    ) public {
        uint256 size = bound(sizeSeed, 1, 10e18);
        uint256 fillSize = bound(fillSeed, 1, size);
        _fundSub(5000e6);
        TradeIntent memory o = _marketIntent({sizeDelta: sells ? -int256(size) : int256(size)});
        int256 fillDelta = sells ? -int256(fillSize) : int256(fillSize);

        // a second market's quote carries a fill of its own: it is not this trade's
        PriceBundle memory b = _bundle2({markA: MARK, execA: MARK, markB: 1000e18, execB: 1000e18});
        b = _setFill(b, 1, 7e18);
        b = _setFill(b, 0, fillDelta);
        _execSigned(_signAs(TRADER_PK, o), b);

        assertEq(_positionSize(), fillDelta);
        assertEq(_positionSizeOn(SUB, MKT2), 0);
    }

    /* ============================================================ */
    /* ==================== doors that ignore it ================== */
    /* ============================================================ */

    function test_executeFundingIntent_whenBundleCarriesAFill_shouldIgnoreIt() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        PriceBundle memory b = _setFill(_bundle({mark: MARK, exec: MARK}), 0, -10e18);
        _execFunding(_signFundingAs(TRADER_PK, _fundingIntent({amount: 500e6})), b);
        assertEq(am.balanceOf(SUB), 3500e6);
        assertEq(_positionSize(), 10e18);
    }

    /* ============================================================ */
    /* ===================== liquidation legs ===================== */
    /* ============================================================ */

    /// The liquidation door reads the same field: every quote with a fill is a leg, reduced by
    /// exactly the signed size.
    function test_liquidate_shouldReduceByExactlyTheSignedFill() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        uint192 mark = _firstLiquidatableMark();
        PriceBundle memory b = _setFill(_bundle({mark: mark, exec: mark}), 0, -5e18);

        vm.prank(keeper);
        liquidationExecutor.liquidate(SUB, b, _noCommission());
        assertEq(_positionSize(), 5e18);
    }

    function test_liquidate_whenNoEntryCarriesAFill_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        uint192 mark = _firstLiquidatableMark();
        PriceBundle memory b = _bundle({mark: mark, exec: mark});

        vm.prank(keeper);
        vm.expectRevert(ILiquidationExecutor.EmptyPlan.selector);
        liquidationExecutor.liquidate(SUB, b, _noCommission());
    }

    function test_liquidate_whenFillOnThePositionsSide_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        uint192 mark = _firstLiquidatableMark();
        PriceBundle memory b = _setFill(_bundle({mark: mark, exec: mark}), 0, 5e18);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.WrongFillSide.selector, MKT));
        liquidationExecutor.liquidate(SUB, b, _noCommission());
        assertEq(_positionSize(), 10e18);
    }

    function test_liquidate_whenFillChangedAfterSigning_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        uint192 mark = _firstLiquidatableMark();
        PriceBundle memory b = _setFill(_bundle({mark: mark, exec: mark}), 0, -5e18);
        b.quotes[0].fillDelta = -10e18;

        vm.prank(keeper);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liquidationExecutor.liquidate(SUB, b, _noCommission());
    }

    /// @dev Walks the mark down from MARK until SUB's account classifies LIQUIDATABLE.
    function _firstLiquidatableMark() internal view returns (uint192 mark) {
        for (mark = MARK; mark > 0; mark -= 5e18) {
            if (margin.classify(SUB, _mktQuotes(mark, 0)) == MarginState.LIQUIDATABLE) return mark;
        }
        revert("no liquidatable mark");
    }
}
