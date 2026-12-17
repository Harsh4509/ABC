// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice PricingBase edges: a bundle signed long ago is stale by its full age, and a price
///         index that points at another market's quote is refused whichever side of the
///         requested market that quote sits on.
contract PricingBaseEdgesTest is MarginTestBase {
    function setUp() public override {
        super.setUp();
        fundLP(100_000e6);
        fund(sub, 5000e6);
        setPos(sub, ETH, 1e18, 3000e18);
        mr.setStatus(ETH, IMarketRegistry.MarketStatus.REDUCE_ONLY);
    }

    /// @dev Timestamp 1 is older than half the block time: the age is the full difference.
    function test_verifyBundle_whenSignedLongAgo_shouldBeStaleByItsFullAge() public {
        PriceBundle memory b = signedBundle(quotes1(px(ETH, 3000e18)), 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, uint64(vm.getBlockTimestamp() - 1)));
        liquidationExecutor.forceClose(sub, ETH, b, 0);
    }

    /// @dev ETH sits between BTC and AAPL: an index at either neighbour is refused.
    function test_quoteAt_whenIndexPointsAtANeighbour_shouldRevertOnBothSides() public {
        PriceBundle memory b = bundle(quotes3(px(BTC, 60_000e18), px(ETH, 3000e18), px(AAPL, 200e18)));
        for (uint32 i; i < 3; i += 2) {
            vm.prank(keeper);
            vm.expectRevert(abi.encodeWithSelector(IPricingBase.PriceIndexMismatch.selector, ETH));
            liquidationExecutor.forceClose(sub, ETH, b, i);
        }
        vm.prank(keeper);
        liquidationExecutor.forceClose(sub, ETH, b, 1);
        assertEq(pm.sizeOf(sub, ETH), 0);
    }
}
