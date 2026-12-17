// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccountManager, TransferKind} from "src/interfaces/IAccountManager.sol";
import {IExecutorBase} from "src/interfaces/IExecutorBase.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILiquidationExecutor} from "src/interfaces/ILiquidationExecutor.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {BundleLib} from "../../helpers/BundleLib.sol";
import {MockPositionManager} from "../../mocks/MockPositionManager.sol";

/// @notice closeDust: keeper-only close of a position smaller than its market's min size, at
///         the mark, on a market of any status, with no margin gate and no penalty. Only the
///         position's market needs a price, a loss beyond the balance is booked as debt, and
///         debt left on a flat subaccount is written off.
contract LiquidationExecutorCloseDustTest is MarginTestBase {
    uint96 internal constant MIN = 2e18;

    function setUp() public override {
        super.setUp();
        fundLP(100_000e6);
        fund(sub, 1500e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        mr.setMinSize(BTC, MIN);
        mr.setMinSize(ETH, MIN);
    }

    function closeDust(bytes32 account, uint16 marketId, PriceBundle memory b) internal {
        vm.prank(keeper);
        liquidationExecutor.closeDust(account, marketId, b, BundleLib.indexOf(b, marketId));
    }

    function test_RevertWhen_CallerNotKeeper() public {
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.closeDust(sub, BTC, b, 0);
    }

    function test_RevertWhen_PositionAboveMinSize() public {
        PriceBundle memory b = bundle(quotes1(px(ETH, 3000e18)));
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, ETH, 10e18, MIN));
        closeDust(sub, ETH, b);
    }

    function test_RevertWhen_PositionAtMinSize() public {
        mr.setMinSize(BTC, 1e18);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, BTC, 1e18, uint128(1e18)));
        closeDust(sub, BTC, b);
    }

    function test_RevertWhen_MarketHasNoMinSize() public {
        mr.setMinSize(BTC, 0);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(ILiquidationExecutor.NotDust.selector, BTC, 1e18, uint96(0)));
        closeDust(sub, BTC, b);
    }

    function test_RevertWhen_NoPosition() public {
        bytes32 s2 = openSub(alice);
        PriceBundle memory b = bundle(quotes1(px(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(MockPositionManager.NoPosition.selector, s2, BTC));
        closeDust(s2, BTC, b);
    }

    function test_RevertWhen_BundleStale() public {
        PriceBundle memory b =
            signedBundle(quotes1(px(BTC, 61_000e18)), uint64(vm.getBlockTimestamp() - MAX_BUNDLE_AGE - 1));
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, MAX_BUNDLE_AGE + 1));
        closeDust(sub, BTC, b);
    }

    function test_RevertWhen_PriceIndexWrongMarket() public {
        PriceBundle memory b = bundle(quotes2(px(BTC, 61_000e18), px(ETH, 3000e18)));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, BTC));
        liquidationExecutor.closeDust(sub, BTC, b, 1); // entry 1 prices ETH
    }

    function test_RevertWhen_SessionClosed() public {
        PriceBundle memory b = bundle(quotes1(pxC(BTC, 61_000e18)));
        vm.expectRevert(abi.encodeWithSelector(IExecutorBase.MarketClosed.selector, BTC));
        closeDust(sub, BTC, b);
    }

    function test_ClosesAtMark_CreditsProfit_LeavesOtherLegs() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.DustClosed(nextSeq(), sub, BTC);
        closeDust(sub, BTC, bundle(quotes1(pxE(BTC, 61_000e18, 60_500e18)))); // exec ignored

        assertEq(pm.sizeOf(sub, BTC), 0);
        assertEq(pm.sizeOf(sub, ETH), 10e18);
        assertEq(am.balanceOf(sub), 2500e6);
        assertEq(am.balanceOf(am.lpAccount()), 99_000e6);
    }

    function test_ShortBelowMinSize_Closes() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 1500e6);
        setPos(s2, BTC, -1.5e18, 60_000e18);

        closeDust(s2, BTC, bundle(quotes1(px(BTC, 59_000e18))));
        assertEq(pm.sizeOf(s2, BTC), 0);
        assertEq(am.balanceOf(s2), 3000e6); // +1,500 on the short
    }

    function test_AnyMarketStatus_Closes() public {
        uint256 snap = vm.snapshotState();
        IMarketRegistry.MarketStatus[3] memory statuses = [
            IMarketRegistry.MarketStatus.ACTIVE,
            IMarketRegistry.MarketStatus.REDUCE_ONLY,
            IMarketRegistry.MarketStatus.PAUSED
        ];
        for (uint256 i; i < statuses.length; ++i) {
            mr.setStatus(BTC, statuses[i]);
            closeDust(sub, BTC, bundle(quotes1(px(BTC, 61_000e18))));
            assertEq(pm.sizeOf(sub, BTC), 0);
            vm.revertToState(snap);
        }
    }

    function test_LossBeyondBalance_GoesNegative_OtherLegRemains() public {
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.DustClosed(nextSeq(), sub, BTC);
        closeDust(sub, BTC, bundle(quotes1(px(BTC, 58_000e18))));

        assertEq(am.balanceOf(sub), -500e6); // ETH leg still open: not written off
        assertEq(pm.sizeOf(sub, ETH), 10e18);
    }

    function test_LastLeg_LossBeyondBalance_WritesOffDebt() public {
        bytes32 s2 = openSub(alice);
        fund(s2, 500e6);
        setPos(s2, BTC, 1e18, 60_000e18);

        vm.expectEmit(address(am));
        emit IAccountManager.LedgerTransfer(am.lpAccount(), s2, TransferKind.BAD_DEBT, 500e6);
        vm.expectEmit(address(liquidationExecutor));
        emit ILiquidationExecutor.DustClosed(nextSeq(), s2, BTC);
        closeDust(s2, BTC, bundle(quotes1(px(BTC, 59_000e18))));

        assertEq(pm.countOf(s2), 0);
        assertEq(am.balanceOf(s2), 0);
    }
}
