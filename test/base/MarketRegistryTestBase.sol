// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {MAX_BORROW_RATE, MAX_FUNDING_MARKUP, MAX_FUNDING_RATE} from "src/interfaces/IMarketRegistry.sol";
import {CashLib} from "src/libraries/CashLib.sol";

import {
    accrualAdjustment,
    borrowUpdate,
    defaultMarketConfig,
    dividendUpdate,
    fundingUpdate,
    rollUpdate
} from "../helpers/AdminCalls.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {RegistryViews} from "../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice Shared base for the MarketRegistry unit tests: a registry behind a proxy with every
///         role held by its own address and a stand-in position manager, plus listing, accrual
///         and book fixtures.
abstract contract MarketRegistryTestBase is Test {
    struct Sums {
        int256 costBasis;
        int256 accrualLong;
        int256 accrualShort;
    }

    // the footprints every touch carried in, per market
    mapping(uint16 => Sums) internal _sums;

    MarketRegistry internal marketRegistry;

    address internal owner = makeAddr("owner");
    address internal securityAdmin = makeAddr("securityAdmin");
    address internal riskAdmin = makeAddr("riskAdmin");
    address internal operator = makeAddr("operator");
    address internal positionManager = makeAddr("positionManager");
    address internal lpEquity = makeAddr("lpEquity");
    address internal rando = makeAddr("rando");

    int256 internal constant WAD = 1e18;

    uint256 internal constant MARK = 2000e18;

    function setUp() public virtual {
        marketRegistry = MarketRegistry(
            deployProxy(address(new MarketRegistry()), owner, abi.encodeCall(MarketRegistry.initialize, (owner)))
        );
        vm.startPrank(owner);
        marketRegistry.setPositionManager(positionManager);
        marketRegistry.setSecurityAdmin(securityAdmin);
        marketRegistry.setRiskAdmin(riskAdmin);
        marketRegistry.setOperator(operator);
        vm.stopPrank();
    }

    /// @dev The default test market, named ETH/USD.
    function _cfg() internal pure returns (IMarketRegistry.MarketConfig memory) {
        return defaultMarketConfig("ETH/USD");
    }

    /// @dev Lists a market and applies MARK to it from a bundle of the current block, so the
    ///      roll and dividend bounds have a stored mark to read.
    function _list() internal returns (uint16 id) {
        id = _listFresh();
        vm.prank(positionManager);
        _updateBook(id, _delta(0, 0, 0, 0, 0), MARK);
    }

    /// @dev Lists a market with no mark applied.
    function _listFresh() internal returns (uint16) {
        vm.prank(riskAdmin);
        return marketRegistry.listMarket(_cfg());
    }

    /// @dev Pushes one funding entry as the operator.
    function _funding(uint16 id, int256 rate, uint256 markup, uint256 price) internal {
        vm.prank(operator);
        marketRegistry.pushFunding(fundingUpdate(id, rate, markup, price));
    }

    /// @dev Pushes one roll entry as the operator.
    function _roll(uint16 id, int256 amount) internal {
        vm.prank(operator);
        marketRegistry.pushRoll(rollUpdate(id, amount));
    }

    /// @dev Pushes one borrow entry as the operator.
    function _borrow(uint16 id, int256 rate, uint256 price) internal {
        vm.prank(operator);
        marketRegistry.pushBorrow(borrowUpdate(id, rate, price));
    }

    /// @dev Pushes one dividend entry as the operator.
    function _dividend(uint16 id, int256 long, int256 short) internal {
        vm.prank(operator);
        marketRegistry.pushDividend(dividendUpdate(id, long, short));
    }

    /// @dev Applies one adjustment as the owner.
    function _adjust(uint16 id, int256 deltaLong, int256 deltaShort, IMarketRegistry.AdjustmentTarget target) internal {
        vm.prank(securityAdmin);
        marketRegistry.adjustAccruals(accrualAdjustment(id, deltaLong, deltaShort, target, ""));
    }

    function _delist() internal returns (uint16 id) {
        id = _list();
        vm.prank(riskAdmin);
        marketRegistry.setStatus(id, IMarketRegistry.MarketStatus.DELISTED);
    }

    /// @dev One random accrual action on a market: a borrow charge, a roll, a dividend, a
    ///      funding entry, a split, an adjustment or a warp, each bounded to its cap or a
    ///      realistic range.
    function _randomAccrualStep(uint16 id, uint256 r) internal {
        uint256 a = uint256(keccak256(abi.encode(r, 1)));
        uint256 b = uint256(keccak256(abi.encode(r, 2)));
        uint256 c = uint256(keccak256(abi.encode(r, 3)));
        uint256 kind = r % 7;
        if (kind == 0) {
            int256 cap = int256(MAX_BORROW_RATE);
            _borrow(id, bound(int256(a), -cap, 0), bound(b, 1, 10_000e18));
        } else if (kind == 1) {
            int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxRollPerUnit);
            _roll(id, bound(int256(a), -cap, cap));
        } else if (kind == 2) {
            int256 cap = marketRegistry.perUnitCap(id, marketRegistry.accrualCapsOf(id).maxDivPerUnit);
            int256 long = bound(int256(a), 0, cap);
            _dividend(id, long, bound(int256(b), -cap, -long));
        } else if (kind == 3) {
            int256 cap = int256(MAX_FUNDING_RATE);
            uint256 markupCap = MAX_FUNDING_MARKUP;
            _funding(id, bound(int256(a), -cap, cap), bound(c, 0, markupCap), bound(b, 1, 10_000e18));
        } else if (kind == 4) {
            vm.prank(operator);
            marketRegistry.pushSplit(id, bound(a, 0.25e18, 4e18));
        } else if (kind == 5) {
            int256 deltaLong = bound(int256(a), -100e18, 100e18);
            int256 deltaShort = bound(int256(b), -100e18, 100e18);
            if (deltaLong != 0 || deltaShort != 0) {
                _adjust(id, deltaLong, deltaShort, IMarketRegistry.AdjustmentTarget(c % 5));
            }
        } else {
            vm.warp(vm.getBlockTimestamp() + bound(a, 1, 10 days));
        }
    }

    function _delta(int256 baseLong, int256 baseShort, int256 costBasis, int256 accrualLong, int256 accrualShort)
        internal
        pure
        returns (IMarketRegistry.BookDelta memory)
    {
        return IMarketRegistry.BookDelta(baseLong, baseShort, costBasis, accrualLong, accrualShort, 0);
    }

    /// @dev An open-interest-only delta, as the cap and side tests need it.
    function _updateOi(uint16 id, int256 deltaLong, int256 deltaShort, uint256 mark) internal {
        _updateBook(id, _delta(deltaLong, deltaShort, 0, 0, 0), mark);
    }

    /// @dev A touch priced at `mark` from a bundle of the current block.
    function _updateBook(uint16 id, IMarketRegistry.BookDelta memory delta, uint256 mark) internal {
        _touch(id, delta, mark, uint64(vm.getBlockTimestamp()));
    }

    /// @dev A touch, with its footprint added to the test's own sums.
    function _touch(uint16 id, IMarketRegistry.BookDelta memory delta, uint256 mark, uint64 markAt) internal {
        marketRegistry.updateBook(id, delta, IMarketRegistry.Mark({price: mark, fx: 1e18, timestamp: markAt}));
        Sums storage held = _sums[id];
        held.costBasis += delta.costBasis;
        held.accrualLong += delta.accrualLong;
        held.accrualShort += delta.accrualShort;
    }

    /// @dev Long 10 and short 4 at the 2,000 mark with zero indices: a book worth nothing.
    function _openTenLongFourShort(uint16 id) internal {
        vm.startPrank(positionManager);
        _updateBook(id, _delta(10e18, 0, 10e18 * 2000e18, 0, 0), MARK);
        _updateBook(id, _delta(0, 4e18, -(4e18 * 2000e18), 0, 0), MARK);
        vm.stopPrank();
        assertEq(marketRegistry.bookValue(), 0);
    }

    function _bookValueWad() internal view returns (int256) {
        return CashLib.floorDiv(marketRegistry.bookValue(), int256(marketRegistry.BOOK_SCALE()));
    }

    /// @dev One market's term of the book value, from its stored open interest, mark and
    ///      indices and the sums the touches carried in.
    function _bookTermOf(uint16 id) internal view returns (int256) {
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        Sums memory held = _sums[id];
        int256 oiLong = int256(uint256(s.openInterestLong));
        int256 oiShort = int256(uint256(s.openInterestShort));
        return held.costBasis * WAD - (oiLong - oiShort) * int256(uint256(s.markValue))
            - (oiLong * s.accLong - held.accrualLong + oiShort * s.accShort - held.accrualShort) * WAD;
    }

    /// @dev The accrual is a view of the stored indices and split factor.
    function _assertAccrualMatchesState(uint16 id) internal view {
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(id);
        IMarketRegistry.Accrual memory accrual = marketRegistry.accrualOf(id);
        assertEq(accrual.indexLong, s.accLong);
        assertEq(accrual.indexShort, s.accShort);
        assertEq(accrual.splitFactor, s.splitFactor);
    }

    function _assertBookValueMatchesState() internal view {
        uint16[] memory ids = marketRegistry.allMarketIds();
        int256 sum;
        for (uint256 i; i < ids.length; ++i) {
            sum += _bookTermOf(ids[i]);
        }
        assertEq(marketRegistry.bookValue(), sum);
    }
}
