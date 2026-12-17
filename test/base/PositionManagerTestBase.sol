// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {MarketRegistry} from "src/MarketRegistry.sol";
import {PositionManager} from "src/PositionManager.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {MAX_BORROW_RATE, MAX_FUNDING_RATE} from "src/interfaces/IMarketRegistry.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";
import {PositionBookLib} from "src/libraries/PositionBookLib.sol";

import {borrowUpdate, defaultMarketConfig, dividendUpdate, fundingUpdate, rollUpdate} from "../helpers/AdminCalls.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {RegistryViews} from "../helpers/RegistryViews.sol";

using RegistryViews for MarketRegistry;

/// @notice Shared base for the PositionManager unit tests: a real MarketRegistry and PositionManager
///         behind proxies with a stand-in executor, two listed markets with a mark applied, and
///         position, accrual and settlement fixtures.
abstract contract PositionManagerTestBase is Test {
    MarketRegistry internal marketRegistry;
    PositionManager internal positionManager;

    address internal owner = makeAddr("owner");
    address internal riskAdmin = makeAddr("riskAdmin");
    address internal operator = makeAddr("operator");
    address internal securityAdmin = makeAddr("securityAdmin");
    address internal executor;
    address internal rando = makeAddr("rando");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    bytes32 internal ALICE_SUB_1; // alice's subaccount 1
    bytes32 internal ALICE_SUB_2; // alice's subaccount 2
    bytes32 internal BOB_SUB_1; // bob's subaccount 1
    uint16 internal MKT; // market 1
    uint16 internal MKT2; // market 2

    uint256 internal constant MARK = 2000e18; // mark price
    uint256 internal constant MARK2 = 365e18; // mark price

    function setUp() public virtual {
        vm.warp(1_000_000); // warp to 1_000_000

        marketRegistry = MarketRegistry(
            deployProxy(address(new MarketRegistry()), owner, abi.encodeCall(MarketRegistry.initialize, (owner)))
        );
        positionManager = PositionManager(
            deployProxy(
                address(new PositionManager()),
                owner,
                abi.encodeCall(PositionManager.initialize, (owner, address(marketRegistry), 32))
            )
        );
        executor = makeAddr("executor");

        vm.startPrank(owner);
        positionManager.setTradeExecutor(executor);
        positionManager.setLiquidationExecutor(executor);
        marketRegistry.setPositionManager(address(positionManager));
        marketRegistry.setRiskAdmin(riskAdmin);
        marketRegistry.setOperator(operator);
        marketRegistry.setSecurityAdmin(securityAdmin);
        positionManager.setRiskAdmin(riskAdmin);
        vm.stopPrank();

        MKT = _list();
        MKT2 = _list();

        ALICE_SUB_1 = AccountLib.toAccount(alice, 1);
        ALICE_SUB_2 = AccountLib.toAccount(alice, 2);
        BOB_SUB_1 = AccountLib.toAccount(bob, 1);
    }

    /// @dev The open interest of MKT equals the sum of the live records' footprints, and the
    ///      book value equals MKT's term from the stored fields and those footprints.
    function _assertBookEqualsRecords(bytes32[3] memory accts) internal view {
        PositionBookLib.Footprint memory sum;
        for (uint256 i; i < 3; ++i) {
            (IPositionManager.Position memory pos,) = positionManager.positionOf(accts[i], MKT);
            PositionBookLib.Footprint memory f = PositionBookLib.footprintOf(pos);
            sum.baseLong += f.baseLong;
            sum.baseShort += f.baseShort;
            sum.costBasis += f.costBasis;
            sum.accrualLong += f.accrualLong;
            sum.accrualShort += f.accrualShort;
        }
        IMarketRegistry.MarketState memory s = marketRegistry.stateOf(MKT);
        assertEq(s.openInterestLong, sum.baseLong);
        assertEq(s.openInterestShort, sum.baseShort);

        int256 oiLong = int256(uint256(s.openInterestLong));
        int256 oiShort = int256(uint256(s.openInterestShort));
        int256 term = sum.costBasis * 1e18 - (oiLong - oiShort) * int256(uint256(s.markValue))
            - (oiLong * s.accLong - sum.accrualLong + oiShort * s.accShort - sum.accrualShort) * 1e18;
        assertEq(marketRegistry.bookValue(), term);
    }

    /// @dev Lists a market and applies MARK to it from a bundle of the current block, so the
    ///      roll and dividend bounds have a stored mark to read before the first touch.
    function _list() internal returns (uint16 id) {
        id = _listFresh();
        vm.prank(address(positionManager));
        marketRegistry.updateBook(
            id,
            IMarketRegistry.BookDelta(0, 0, 0, 0, 0, 0),
            IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())})
        );
    }

    /// @dev Lists a market with no mark applied.
    function _listFresh() internal returns (uint16) {
        vm.prank(riskAdmin);
        return marketRegistry.listMarket(defaultMarketConfig("TEST/USD"));
    }

    /// @dev Pushes one funding entry with no markup: a positive rate credits longs and debits shorts.
    function _pushFunding(uint16 mkt, int256 rate, uint256 usdPrice) internal {
        vm.prank(operator);
        marketRegistry.pushFunding(fundingUpdate(mkt, rate, 0, usdPrice));
    }

    /// @dev Pushes one roll entry: rollPerUnit credits longs and debits shorts per current unit.
    function _pushRoll(uint16 mkt, int256 rollPerUnit) internal {
        vm.prank(operator);
        marketRegistry.pushRoll(rollUpdate(mkt, rollPerUnit));
    }

    /// @dev Pushes one borrow entry: shortRate × usdPrice per current unit lands on shorts only.
    function _pushBorrow(uint16 mkt, int256 shortRate, uint256 usdPrice) internal {
        vm.prank(operator);
        marketRegistry.pushBorrow(borrowUpdate(mkt, shortRate, usdPrice));
    }

    /// @dev Pushes one dividend entry: each side's amount per current unit is added to its index.
    function _pushDividend(uint16 mkt, int256 divPerUnitLong, int256 divPerUnitShort) internal {
        vm.prank(operator);
        marketRegistry.pushDividend(dividendUpdate(mkt, divPerUnitLong, divPerUnitShort));
    }

    /// @dev One random push on a market: funding, a roll, a borrow, a dividend, a split or a
    ///      warp, each bounded to its cap, its sign rule or a realistic range.
    function _randomAccrualStep(uint16 mkt, uint256 r) internal {
        uint256 a = uint256(keccak256(abi.encode(r, 1)));
        uint256 b = uint256(keccak256(abi.encode(r, 2)));
        uint256 kind = uint256(keccak256(abi.encode(r, 3))) % 6;
        if (kind == 0) {
            int256 cap = int256(MAX_FUNDING_RATE);
            _pushFunding(mkt, bound(int256(a), -cap, cap), bound(b, 1, 10_000e18));
        } else if (kind == 1) {
            int256 cap = marketRegistry.perUnitCap(mkt, marketRegistry.accrualCapsOf(mkt).maxRollPerUnit);
            _pushRoll(mkt, bound(int256(a), -cap, cap));
        } else if (kind == 2) {
            int256 cap = int256(MAX_BORROW_RATE);
            _pushBorrow(mkt, bound(int256(a), -cap, 0), bound(b, 1, 10_000e18));
        } else if (kind == 3) {
            int256 cap = marketRegistry.perUnitCap(mkt, marketRegistry.accrualCapsOf(mkt).maxDivPerUnit);
            int256 divLong = bound(int256(a), 0, cap);
            _pushDividend(mkt, divLong, bound(int256(b), -cap, -divLong));
        } else if (kind == 4) {
            vm.prank(operator);
            marketRegistry.pushSplit(mkt, bound(a, 0.25e18, 4e18));
        } else {
            vm.warp(vm.getBlockTimestamp() + bound(a, 1, 10 days));
        }
    }

    /// @dev A USD-quoted mark at the current timestamp: fx = 1e18.
    function _mark(uint256 price) internal view returns (IMarketRegistry.Mark memory) {
        return IMarketRegistry.Mark({price: price, fx: 1e18, timestamp: uint64(vm.getBlockTimestamp())});
    }

    function _delta(bytes32 acct, uint16 mkt, int256 d, uint256 exec, uint256 mark)
        internal
        returns (IPositionManager.DeltaResult memory r)
    {
        vm.prank(executor);
        r = positionManager.applyDelta(acct, mkt, d, exec, _mark(mark));
    }

    function _open(bytes32 acct, uint16 mkt, int256 size, uint256 px)
        internal
        returns (IPositionManager.DeltaResult memory)
    {
        return _delta(acct, mkt, size, px, px);
    }

    function _liquidate(bytes32 acct, uint16 mkt, int256 d, uint256 exec, uint256 mark)
        internal
        returns (IPositionManager.DeltaResult memory r)
    {
        vm.prank(executor);
        r = positionManager.liquidate(acct, mkt, d, exec, _mark(mark));
    }

    function _forceDelist(uint16 mkt) internal {
        // drop the registry's live count while the records stay, so the delist gate passes
        int256 live = int256(marketRegistry.livePositionsOf(mkt));
        vm.prank(address(positionManager));
        marketRegistry.updateBook(mkt, IMarketRegistry.BookDelta(0, 0, 0, 0, 0, -live), _mark(MARK));
        vm.prank(riskAdmin);
        marketRegistry.setStatus(mkt, IMarketRegistry.MarketStatus.DELISTED);
        vm.clearMockedCalls();
    }

    function _closeAtMark(bytes32 acct, uint16 mkt, uint256 mark)
        internal
        returns (IPositionManager.DeltaResult memory r)
    {
        vm.prank(executor);
        r = positionManager.closeAtMark(acct, mkt, _mark(mark));
    }
}
