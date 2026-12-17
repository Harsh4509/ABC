// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";

/// @notice Security probe: how far one accrual push can move a position, given each cap.
///         Roll and dividend are bounded by a fraction of the market's stored mark. Funding and
///         borrow are bounded by a rate, but the rate applies to the operator's usdPrice, which
///         is only checked to be nonzero. A fat-fingered usdPrice passes the rate cap.
///         These tests pin today's behavior; flip them when the price is bounded on chain.
contract AccrualPriceBoundTest is FullStackTestBase {
    uint256 internal constant SIZE = 10e18; // 10 units at MARK = 2,000 → 20,000 notional

    function setUp() public override {
        super.setUp();
        _openFundedAs({account: SUB, size: int256(SIZE), collateral: 3000e6});
    }

    /// @dev Roll: 1% of the stored mark per unit passes, one wei more is refused.
    function test_pushRoll_isBoundedByTheStoredMark() public {
        int256 bound = int256(uint256(MARK) / 100);
        _pushRoll(MKT, -bound);
        vm.expectRevert(abi.encodeWithSelector(IMarketRegistry.AccrualCapExceeded.selector, MKT));
        _pushRoll(MKT, -bound - 1);
    }

    /// @dev Funding at the 1% rate cap with a usdPrice 100x the stored mark: one push charges
    ///      the long its whole notional, 6.7x its collateral.
    function test_pushFunding_usdPriceIsNotBoundedByTheStoredMark() public {
        _pushFunding(MKT, -0.01e18, uint256(MARK) * 100);
        // 10 units × 1% × 200,000
        assertEq(positionManager.pendingCashflow(SUB, MKT), -20_000e18);
    }

    /// @dev Borrow has the same shape: the short pays rate × usdPrice per unit.
    function test_pushBorrow_usdPriceIsNotBoundedByTheStoredMark() public {
        bytes32 shortSub = _openSub(alice);
        _openFundedAs({account: shortSub, size: -int256(SIZE), collateral: 3000e6});
        _pushBorrow(MKT, -0.01e18, uint256(MARK) * 100);
        assertEq(positionManager.pendingCashflow(shortSub, MKT), -20_000e18);
    }
}
