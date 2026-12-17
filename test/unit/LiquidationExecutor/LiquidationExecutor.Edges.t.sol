// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Test.sol";

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {Commission} from "src/interfaces/IExecutorBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";

/// @notice Liquidation edges the main suites leave open: a plan's totals add up across legs,
///         a leg's pending accrual settles with its PnL, a backstop whose balance is below the
///         reserve seizes nothing, and a zero penalty books no second loss.
/// Default fixture = Liquidations §2.3: collateral 2,000; 1 BTC entry 60,000 (mark 58,900, exec
/// 58,870); 10 ETH entry 3,000 (mark 2,990, exec 2,985) → LIQUIDATABLE.
contract LiquidationExecutorEdgesTest is MarginTestBase {
    using AccountLib for address;

    uint64 internal constant BPS = 0.0001e18;

    address internal treasury = makeAddr("treasury");
    MarketQuote[] internal ps;

    function setUp() public override {
        super.setUp();
        openSub(treasury);
        mr.setMaxCommission(BTC, 100 * BPS);
        mr.setMaxCommission(ETH, 50 * BPS);

        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(pxE(BTC, 58_900e18, 58_870e18));
        ps.push(pxE(ETH, 2990e18, 2985e18));
    }

    /* ------------------------------ plan totals ------------------------------ */

    /// @dev Two legs: the event's notional is the sum of both legs' exec notionals, the penalty
    ///      is charged on that sum, and the commission is the sum of each leg's.
    function test_liquidate_whenTwoLegs_shouldSumNotionalPenaltyAndCommissionAcrossLegs() public {
        Reduction[] memory plan = plan2(red(BTC, -0.6e18), red(ETH, -1e18));
        PriceBundle memory b = planned(bundle(ps), plan);
        int256 subBefore = am.balanceOf(sub);

        vm.recordLogs();
        vm.prank(keeper);
        liquidationExecutor.liquidate(sub, b, _to(BPS, treasury));
        (uint256 notional, uint256 penalty) = _liquidatedTotals(vm.getRecordedLogs());

        // 0.6 × 58,870 + 1 × 2,985 = 35,322 + 2,985
        assertEq(notional, 38_307e18, "notional is not the sum of the legs");
        assertEq(penalty, 114_921e15, "0.30% of the summed notional");
        // 1 bps of each leg: 3.5322 + 0.2985
        assertEq(am.balanceOf(treasury.mainOf()), 3_830_700, "commission is not the sum of the legs");
        // losses 0.6 × 1,130 + 1 × 15 = 693, then penalty and commission
        assertEq(am.balanceOf(sub), subBefore - 693e6 - 114_921_000 - 3_830_700);
    }

    /// @dev A leg's pending accrual settles together with its realized PnL.
    function test_liquidate_whenLegHasPendingAccrual_shouldSettleAccrualAndPnlTogether() public {
        pm.setPending(sub, BTC, -10e18);
        int256 lpBefore = am.balanceOf(am.lpAccount());

        PriceBundle memory b = planned(bundle(ps), plan1(red(BTC, -0.6e18)));
        vm.prank(keeper);
        liquidationExecutor.liquidate(sub, b, _noCommission());

        // 0.6 × (60,000 − 58,870) = 678 loss, 10 accrual, 105.966 penalty
        assertEq(am.balanceOf(sub), 2000e6 - 678e6 - 10e6 - 105_966_000);
        assertEq(am.balanceOf(am.lpAccount()) - lpBefore, 678e6 + 10e6 + 105_966_000);
    }

    /// @dev Zero penalty rate: the only loss booked is the leg's own; no zero penalty transfer follows.
    function test_liquidate_whenPenaltyIsZero_shouldBookOnlyTheLegLoss() public {
        uint16 m5 = 5;
        mr.setMarket(m5, 2.4e16, 1.2e16, 4.2e15, 0);
        bytes32 s2 = openSub(alice);
        fund(s2, 300e6);
        setPos(s2, m5, 1e18, 50_080e18); // equity 220 ∈ [bmr 210, mmr 600)

        PriceBundle memory b = planned(bundle(quotes1(pxE(m5, 50_000e18, 50_000e18))), plan1(red(m5, -1e18)));
        vm.recordLogs();
        vm.prank(keeper);
        liquidationExecutor.liquidate(s2, b, _noCommission());

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_transfers(logs, TransferKind.PNL), 1, "the leg's loss");
        assertEq(_transfers(logs, TransferKind.PENALTY), 0, "a zero penalty was booked");
        assertEq(am.balanceOf(s2), 220e6);
    }

    /* -------------------------------- backstop ------------------------------- */

    /// @dev After the open legs close, the balance (100) is below the closed leg's reserve:
    ///      nothing is seized, the closed leg rides through, and nothing underflows.
    function test_backstop_whenBalanceAfterSettlementIsBelowTheReserve_shouldSeizeNothing() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1200e6);
        setPos(s2, BTC, 1e18, 60_000e18); // mark 58,900 → −1,100
        setPos(s2, AAPL, 100e18, 200e18); // frozen at 190 → −1,000, reserve 285
        int256 lpBefore = am.balanceOf(am.lpAccount());

        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.BackstopLiquidated(nextSeq(), s2, -900e18);
        backstop(s2, bundle(quotes2(px(BTC, 58_900e18), pxC(AAPL, 190e18))));

        assertEq(am.balanceOf(s2), 100e6, "the balance below the reserve is kept");
        assertEq(am.balanceOf(am.lpAccount()) - lpBefore, 1100e6, "the LP gets the BTC loss only");
        assertEq(pm.sizeOf(s2, BTC), 0);
        assertEq(pm.sizeOf(s2, AAPL), 100e18, "the closed leg rides through");
    }

    /* -------------------------------- helpers -------------------------------- */

    function _transfers(Vm.Log[] memory logs, TransferKind kind) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(am) && logs[i].topics[0] == IAccountManager.LedgerTransfer.selector
                    && logs[i].topics[3] == bytes32(uint256(kind))
            ) ++n;
        }
    }

    function _liquidatedTotals(Vm.Log[] memory logs) internal view returns (uint256 notional, uint256 penalty) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(liquidationExecutor)
                    && logs[i].topics[0] == ILiquidationExecutor.Liquidated.selector
            ) {
                (,,,,, notional, penalty,) = abi.decode(
                    logs[i].data, (int256, uint256, int256, uint256, uint256, uint256, uint256, bool)
                );
                return (notional, penalty);
            }
        }
        revert("no Liquidated event");
    }

    function _to(uint64 rate, address recipient) internal pure returns (Commission memory commission) {
        commission.rate = rate;
        commission.shares = new IAccountManager.CommissionShare[](1);
        commission.shares[0] = IAccountManager.CommissionShare({recipient: recipient, share: uint64(WAD)});
    }
}
