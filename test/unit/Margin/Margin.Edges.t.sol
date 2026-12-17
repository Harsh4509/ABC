// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMargin, MarginSnapshot, MarketQuote} from "src/interfaces/IMargin.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";

/// @notice Margin edges the main suites leave open: the owner rewires each dependency, the
///         penalty cap answers zero without dividing when nothing was open before or the BMR
///         floor sits above free equity, closed gains and reserve add up across closed legs,
///         and every leg finds its mark in a bundle of any length.
contract MarginEdgesTest is MarginTestBase {
    function setUp() public override {
        super.setUp();
        fund(sub, 2000e6);
    }

    /* ------------------------------- wiring ------------------------------- */

    function test_setters_whenOwner_shouldRewire() public {
        address a = makeAddr("am2");
        address p = makeAddr("pm2");
        address m = makeAddr("mr2");

        vm.expectEmit(address(margin));
        emit IMargin.AccountManagerSet(a);
        margin.setAccountManager(a);
        vm.expectEmit(address(margin));
        emit IMargin.PositionManagerSet(p);
        margin.setPositionManager(p);
        vm.expectEmit(address(margin));
        emit IMargin.MarketRegistrySet(m);
        margin.setMarketRegistry(m);

        assertEq(address(margin.accountManager()), a);
        assertEq(address(margin.positionManager()), p);
        assertEq(address(margin.marketRegistry()), m);
    }

    /* ----------------------------- penalty cap ---------------------------- */

    /// @dev Nothing open before: no ratio to improve on, so no headroom, and no division by zero,
    ///      whichever side of zero freeBefore × mmrAfter falls.
    function test_capPenalty_whenNoOpenMmrBefore_shouldBeZero() public view {
        assertEq(margin.capPenalty(100e18, -10e18, 0, 0, 5e18, 1e18), 0);
        assertEq(margin.capPenalty(100e18, 10e18, 0, 0, 5e18, 1e18), 0);
    }

    /// @dev Improved (400/600 beats 100/1,000) but the BMR floor (450) is above free equity
    ///      after the cuts (400): no headroom, the cap is zero.
    function test_capPenalty_whenImprovedButBmrFloorAboveFreeEquity_shouldBeZero() public view {
        assertEq(margin.capPenalty(900e18, 100e18, 1000e18, 400e18, 600e18, 450e18), 0);
    }

    /* ---------------------------- closed legs ----------------------------- */

    /// @dev Two closed winners: closed gains and reserve are sums over both legs.
    function test_state_whenTwoClosedWinners_shouldSumGainsAndReserve() public {
        setPos(sub, AAPL, 100e18, 200e18); // +1,000 at 210; notional 21,000 × 1.5% = 315
        setPos(sub, CL, 10e18, 70e18); // +100 at 80; notional 800 × 1.5% = 12
        MarginSnapshot memory s = margin.state(sub, quotes2(pxC(AAPL, 210e18), pxC(CL, 80e18)));
        assertEq(s.closedGains, 1100e18);
        assertEq(s.reserve, 327e18);
        assertEq(s.mmrOpen, 0);
        assertEq(s.equity, 3100e18);
    }

    /* --------------------------- mark lookup ------------------------------ */

    /// @dev Positions on every market of a long bundle: each leg finds its own mark wherever it
    ///      sits, so equity counts every leg once.
    function test_state_whenLongBundle_shouldFindEveryLegsMark() public {
        uint16 n = 24;
        _listUpTo(n);
        MarketQuote[] memory q = new MarketQuote[](n);
        for (uint16 id = 1; id <= n; ++id) {
            setPos(sub, id, 1e18, 100e18);
            q[id - 1] = px(id, 100e18 + uint192(id) * 1e18); // leg `id` gains `id`
        }
        MarginSnapshot memory s = margin.state(sub, q);
        assertEq(s.equity, 2000e18 + int256(uint256(n) * (n + 1) / 2) * 1e18);
    }

    /// @dev For any bundle length and any held market in it, the leg is priced at its own mark;
    ///      leaving that market out of the bundle is refused.
    function testFuzz_state_shouldPriceTheHeldLegAtItsOwnMark(uint8 lenSeed, uint8 heldSeed) public {
        uint16 n = uint16(bound(lenSeed, 1, 40));
        uint16 held = uint16(bound(heldSeed, 1, n));
        _listUpTo(n);
        setPos(sub, held, 1e18, 100e18);
        MarketQuote[] memory q = new MarketQuote[](n);
        for (uint16 id = 1; id <= n; ++id) {
            q[id - 1] = px(id, 100e18 + uint192(id) * 1e18);
        }
        assertEq(margin.state(sub, q).equity, 2000e18 + int256(uint256(held)) * 1e18);

        MarketQuote[] memory missing = new MarketQuote[](n - 1);
        uint256 k;
        for (uint16 id = 1; id <= n; ++id) {
            if (id != held) missing[k++] = q[id - 1];
        }
        vm.expectRevert(IMargin.MissingMark.selector);
        margin.state(sub, missing);
    }

    function _listUpTo(uint16 n) internal {
        for (uint16 id = 5; id <= n; ++id) {
            addMarket(id, 2e16);
        }
    }
}
