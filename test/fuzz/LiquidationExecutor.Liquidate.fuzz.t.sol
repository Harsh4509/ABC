// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {SubStatus} from "src/interfaces/IAccountManager.sol";
import {MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../base/MarginTestBase.sol";
import {RiskShapeLib} from "../helpers/RiskShapeLib.sol";

/// @notice Property tests for the two liquidation paths under fuzzed marks / collateral /
///         plan sizes and fuzzed BTC margin factors, equal ratios included (RiskShapeLib).
///         Calls may legitimately revert (wrong zone, undersized plan); the properties are
///         asserted whenever a call SUCCEEDS, plus ledger conservation always.
contract LiquidationExecutorLiquidateFuzzTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    /// Re-registers BTC at its fixture IMR with fuzzed factors, equal-ratio shapes included.
    function _setBtcFactors(uint256 riskSeed) internal returns (RiskShapeLib.Shape shape) {
        uint64 mmrFactor;
        uint64 bmrFactor;
        (shape, mmrFactor, bmrFactor) = RiskShapeLib.factorsFrom(riskSeed);
        uint64 imr = uint64(mr.imrFraction(BTC));
        (uint64 mmr, uint64 bmr) = RiskShapeLib.fractions(imr, mmrFactor, bmrFactor);
        mr.setMarket(BTC, imr, mmr, bmr, PENALTY_RATE);
    }

    function _conservation() internal view {
        int256 total = am.balanceOf(sub) + am.balanceOf(acct(alice, 0)) + am.balanceOf(am.lpAccount());
        assertEq(total + int256(am.pendingWithdrawals()), int256(am.totalDeposits()), "ledger conservation violated");
        assertEq(token.balanceOf(address(am)), am.totalDeposits(), "escrow/ledger mismatch");
    }

    /// Whatever the keeper submits: a SUCCESSFUL liquidate leaves the account restored
    /// (free ≥ MMR_open) or with a strictly improved free-bucket ratio, and the ledger
    /// conserves value. (All-open book: free = equity.)
    function testFuzz_LiquidateSuccess_RestoresOrImproves(
        uint256 riskSeed,
        uint256 cSeed,
        uint256 markSeed,
        uint256 execSeed,
        uint256 unitsSeed
    ) public {
        uint256 collateral = bound(cSeed, 0, 5000e6);
        uint192 mark = bound(markSeed, 40_000e18, 70_000e18).toUint192();
        uint192 exec = bound(execSeed, uint256(mark) * 95 / 100, uint256(mark) * 105 / 100).toUint192();
        uint256 units = bound(unitsSeed, 1, 1e18);
        _setBtcFactors(riskSeed);

        fund(sub, collateral);
        setPos(sub, BTC, 1e18, 60_000e18);
        MarketQuote[] memory p = quotes1(pxE(BTC, mark, exec));
        PriceBundle memory b = bundle(p);
        MarginSnapshot memory snap = margin.state(sub, p);
        int256 eq0 = snap.equity;
        uint256 mmr0 = snap.mmrOpen;

        vm.prank(keeper);
        try liquidationExecutor.liquidate(sub, planned(b, plan1(red(BTC, -int256(units)))), _noCommission()) {
            MarginSnapshot memory snap2 = margin.state(sub, p);
            int256 eq1 = snap2.equity;
            uint256 mmr1 = snap2.mmrOpen;
            bool restored = eq1 >= mmr1.toInt256();
            bool improved = eq1 * mmr0.toInt256() > eq0 * mmr1.toInt256();
            assertTrue(restored || improved, "successful liquidate neither restored nor improved");
        } catch {}
        _conservation();
    }

    /// A SUCCESSFUL backstop always empties the account: zero balance, zero positions, still OPEN.
    function testFuzz_BackstopSuccess_Empties(uint256 riskSeed, uint256 cSeed, uint256 markSeed, bool closed) public {
        uint256 collateral = bound(cSeed, 0, 5000e6);
        uint192 mark = bound(markSeed, 20_000e18, 70_000e18).toUint192();
        _setBtcFactors(riskSeed);

        fund(sub, collateral);
        setPos(sub, BTC, 1e18, 60_000e18);
        MarketQuote[] memory p = quotes1(closed ? pxC(BTC, mark) : px(BTC, mark));
        PriceBundle memory b = bundle(p);

        vm.prank(keeper);
        try liquidationExecutor.backstopLiquidate(sub, b) {
            assertEq(am.balanceOf(sub), 0, "backstop left a balance");
            assertEq(pm.countOf(sub), 0, "backstop left positions");
            assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN), "subaccount not open");
        } catch {}
        _conservation();
    }

    /// The two gates partition the space: for any pre-state exactly one of
    /// {NotLiquidatable, liquidate-eligible, UseBackstop} holds, and backstop's gate is the
    /// exact complement at the BMR line. With BMR = MMR the liquidate window is empty, so
    /// every breach of maintenance must route to the backstop.
    function testFuzz_GatesPartition(uint256 riskSeed, uint256 cSeed, uint256 markSeed) public {
        uint256 collateral = bound(cSeed, 0, 5000e6);
        uint192 mark = bound(markSeed, 40_000e18, 70_000e18).toUint192();
        RiskShapeLib.Shape shape = _setBtcFactors(riskSeed);

        fund(sub, collateral);
        setPos(sub, BTC, 1e18, 60_000e18);
        MarketQuote[] memory p = quotes1(pxE(BTC, mark, mark));
        PriceBundle memory b = bundle(p);
        MarginSnapshot memory snap3 = margin.state(sub, p);
        int256 eq = snap3.equity;
        uint256 mmr = snap3.mmrOpen;
        uint256 bmr = snap3.bmrOpen;
        if (RiskShapeLib.bmrEqualsMmr(shape)) assertEq(bmr, mmr, "BMR = MMR shape must give equal requirements");

        vm.prank(keeper);
        try liquidationExecutor.liquidate(sub, planned(b, plan1(red(BTC, -1))), _noCommission()) {
            // a 1-wei reduction can only succeed inside the liquidatable window (and only if
            // it restores — irrelevant here; success implies the pre-gate passed)
            assertTrue(eq < mmr.toInt256() && eq >= bmr.toInt256(), "liquidate ran outside its window");
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            if (eq >= mmr.toInt256()) {
                assertEq(sel, bytes4(keccak256("NotLiquidatable(int256,uint256)")), "wrong gate above MMR");
            } else if (eq < bmr.toInt256()) {
                assertEq(sel, bytes4(keccak256("UseBackstop(int256,uint256)")), "wrong gate below BMR");
            }
            // inside the window: HealthNotImproved (a 1-wei plan may not move the ratio) — acceptable
        }

        // re-read: a successful liquidate above may have mutated the book
        MarginSnapshot memory snap4 = margin.state(sub, p);
        int256 eqNow = snap4.equity;
        uint256 bmrNow = snap4.bmrOpen;
        vm.prank(keeper);
        try liquidationExecutor.backstopLiquidate(sub, b) {
            assertTrue(eqNow < bmrNow.toInt256(), "backstop ran at/above BMR");
        } catch {
            assertTrue(eqNow >= bmrNow.toInt256(), "backstop reverted below BMR");
        }
    }
}
