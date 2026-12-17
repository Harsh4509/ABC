// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {BundleLib} from "../../helpers/BundleLib.sol";
import {MockPositionManager} from "../../mocks/MockPositionManager.sol";

/// @notice forceClose: keeper-only wind-down of a REDUCE_ONLY / PAUSED market's positions at
///         the mark, no margin gate, no penalty, only the wound-down market needs a price,
///         a loss beyond the balance is booked as debt instead of reverting, profit repays debt
///         before the LP pays out, and debt left on a flat subaccount is written off.
contract LiquidationExecutorForceCloseTest is MarginTestBase {
    function setUp() public override {
        super.setUp();
        fundLP(100_000e6);
        fund(sub, 1500e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        mr.setStatus(BTC, IMarketRegistry.MarketStatus.REDUCE_ONLY);
    }

    function forceClose(bytes32 account, uint16 marketId, PriceBundle memory b) internal {
        vm.prank(keeper);
        liquidationExecutor.forceClose(account, marketId, b, BundleLib.indexOf(b, marketId));
    }

    function test_RevertWhen_CallerNotKeeper() public {
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.forceClose(sub, BTC, b, 0);
    }

    function test_RevertWhen_MarketActive() public {
        mr.setStatus(BTC, IMarketRegistry.MarketStatus.ACTIVE);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.MarketNotWindingDown.selector, BTC));
        forceClose(sub, BTC, b);
    }

    function test_RevertWhen_MarketDelisted() public {
        mr.setStatus(BTC, IMarketRegistry.MarketStatus.DELISTED);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.MarketNotWindingDown.selector, BTC));
        forceClose(sub, BTC, b);
    }

    function test_RevertWhen_BundleStale() public {
        PriceBundle memory b =
            signedBundle(quotes1(px(BTC, 61_000e18)), uint64(vm.getBlockTimestamp() - MAX_BUNDLE_AGE - 1));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, MAX_BUNDLE_AGE + 1));
        forceClose(sub, BTC, b);
    }

    function test_RevertWhen_MarketMissingFromBundle() public {
        PriceBundle memory b = bundle(quotes1(px(ETH, 3000e18)));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, BTC));
        forceClose(sub, BTC, b);
    }

    function test_RevertWhen_PriceIndexWrongMarket() public {
        PriceBundle memory b = bundle(quotes2(px(BTC, 61_000e18), px(ETH, 3000e18)));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, BTC));
        liquidationExecutor.forceClose(sub, BTC, b, 1); // entry 1 prices ETH
    }

    function test_RevertWhen_SessionClosed() public {
        PriceBundle memory b = bundle(quotes1(pxC(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, BTC));
        forceClose(sub, BTC, b);
    }

    function test_ClosingSession_SettlesAtMark() public {
        forceClose(sub, BTC, bundle(quotes1(pxClosing(BTC, 61_000e18, 0))));
        assertEq(pm.sizeOf(sub, BTC), 0);
        assertEq(am.balanceOf(sub), 2500e6); // +1,000 at the live mark
    }

    function test_RevertWhen_NoPosition() public {
        bytes32 s2 = openSub(alice);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(MockPositionManager.NoPosition.selector, s2, BTC));
        forceClose(s2, BTC, b);
    }

    function test_ReduceOnly_ClosesAtMark_CreditsProfit_LeavesOtherLegs() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), sub, BTC);
        forceClose(sub, BTC, bundle(quotes1(pxE(BTC, 61_000e18, 60_500e18)))); // exec ignored

        assertEq(pm.sizeOf(sub, BTC), 0);
        assertEq(pm.sizeOf(sub, ETH), 10e18);
        assertEq(am.balanceOf(sub), 2500e6);
        assertEq(am.balanceOf(am.lpAccount()), 99_000e6);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }

    function test_Paused_SettlesPendingAccrual() public {
        mr.setStatus(BTC, IMarketRegistry.MarketStatus.PAUSED);
        pm.setPending(sub, BTC, -50e18);

        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), sub, BTC);
        forceClose(sub, BTC, bundle(quotes1(px(BTC, 59_000e18))));

        assertEq(am.balanceOf(sub), 450e6);
    }

    function test_LossBeyondBalance_GoesNegative_OtherLegRemains() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), sub, BTC);
        forceClose(sub, BTC, bundle(quotes1(px(BTC, 58_000e18))));

        assertEq(am.balanceOf(sub), -500e6); // ETH leg still open: not written off
        assertEq(am.balanceOf(am.lpAccount()), 102_000e6); // the full 2,000 loss
        assertEq(pm.sizeOf(sub, ETH), 10e18);
        assertEq(uint8(am.subStatusOf(sub)), uint8(SubStatus.OPEN));
    }

    function test_LastLeg_LossBeyondBalance_WritesOffDebt() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 500e6);
        setPos(s2, BTC, 1e18, 60_000e18);

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.BAD_DEBT, 500e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), s2, BTC);
        forceClose(s2, BTC, bundle(quotes1(px(BTC, 59_000e18))));

        assertEq(pm.countOf(s2), 0);
        assertEq(am.balanceOf(s2), 0);
        assertEq(am.balanceOf(am.lpAccount()), 100_500e6); // 1,000 in, 500 written off

        vm.prank(accountExecutor);
        am.closeSubaccount(s2);
        assertEq(uint8(am.subStatusOf(s2)), uint8(SubStatus.CLOSED));
    }

    function test_ProfitRepaysNegativeBalance() public {
        forceClose(sub, BTC, bundle(quotes1(px(BTC, 58_000e18)))); // −2,000 vs 1,500: −500
        mr.setStatus(ETH, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), sub, TransferKind.PNL, 2000e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), sub, ETH);
        forceClose(sub, ETH, bundle(quotes1(px(ETH, 3200e18))));

        assertEq(am.balanceOf(sub), 1500e6); // −500 + 2,000
        assertEq(am.balanceOf(am.lpAccount()), 100_000e6); // 102,000 − 2,000
    }

    function test_LastLegProfitShortOfDebt_WritesOffRemainder() public {
        forceClose(sub, BTC, bundle(quotes1(px(BTC, 58_000e18)))); // −500
        mr.setStatus(ETH, IMarketRegistry.MarketStatus.REDUCE_ONLY);

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), sub, TransferKind.PNL, 200e6);
        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), sub, TransferKind.BAD_DEBT, 300e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.ForceClosed(nextSeq(), sub, ETH);
        forceClose(sub, ETH, bundle(quotes1(px(ETH, 3020e18)))); // +200

        assertEq(pm.countOf(sub), 0);
        assertEq(am.balanceOf(sub), 0);
        assertEq(am.balanceOf(am.lpAccount()), 101_500e6); // 102,000 − 200 − 300 written off
    }
}
