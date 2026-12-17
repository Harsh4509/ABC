// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountExecutor} from "src/AccountExecutor.sol";
import {LPEquity} from "src/LPEquity.sol";
import {IAccountExecutor, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {IAccountManager, MarginMode} from "src/interfaces/IAccountManager.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {IMarketRegistry} from "src/interfaces/IMarketRegistry.sol";
import {NonceCancel} from "src/interfaces/INonceLanes.sol";
import {IPositionManager} from "src/interfaces/IPositionManager.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";
import {
    Commission,
    SignedFundingIntent,
    SignedRealizeIntent,
    SignedTradeIntent
} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";
import {deployProxy} from "../../helpers/Proxies.sol";

/// @notice Every gate keyed on one address must refuse callers on both sides of that address.
///         A gate written as `msg.sender != x` and one written as `msg.sender < x` agree on any
///         single caller above x, so each gate is called from the lowest and the highest
///         address there is. The expected error is the gate's own, so a gate that lets the
///         caller through and fails later on the arguments still fails the test.
contract AccessControlExtremesTest is FullStackTestBase {
    address internal constant LOW = address(0x1000);
    address internal constant HIGH = address(type(uint160).max);

    LPEquity internal lpEquity;
    AccountExecutor internal accountDoor;

    function setUp() public override {
        super.setUp();
        lpEquity = LPEquity(
            deployProxy(
                address(new LPEquity()),
                makeAddr("proxyAdmin"),
                abi.encodeCall(
                    LPEquity.initialize,
                    (address(this), address(am), address(marketRegistry), signer, MAX_BUNDLE_AGE, 30, 300)
                )
            )
        );
        accountDoor = AccountExecutor(
            deployProxy(
                address(new AccountExecutor()),
                makeAddr("proxyAdmin"),
                abi.encodeCall(AccountExecutor.initialize, (address(this), address(am)))
            )
        );
        lpEquity.setSecurityAdmin(address(this));
        accountDoor.setSecurityAdmin(address(this));
        marketRegistry.setLPEquity(address(lpEquity));
        am.setLPEquity(address(lpEquity));
        // every role holder must sit strictly between the two probes
        assertGt(uint160(address(this)), uint160(LOW));
        assertLt(uint160(address(this)), uint160(HIGH));
    }

    /// @dev Calls `target` with `data` from LOW and from HIGH; each call must revert with `err`.
    function _gated(address target, bytes memory data, bytes memory err) internal {
        address[2] memory callers = [LOW, HIGH];
        for (uint256 i; i < 2; ++i) {
            vm.prank(callers[i]);
            (bool ok, bytes memory ret) = target.call(data);
            assertFalse(ok, "an outsider passed a gate");
            assertEq(ret, err, "the gate did not refuse with its own error");
        }
    }

    function _sel(bytes4 s) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(s);
    }

    /* ============================================================ */
    /* ===================== AccountManager ======================= */
    /* ============================================================ */

    function test_accountManager_internalCallerGates_shouldRefuseBothExtremes() public {
        bytes memory notAcct = _sel(IAccountManager.NotAccountExecutor.selector);
        _gated(address(am), abi.encodeCall(am.openSubaccountFor, (alice, MarginMode.CROSS)), notAcct);
        _gated(address(am), abi.encodeCall(am.depositWithOptionalPermit, (alice, MAIN, 1, "")), notAcct);
        _gated(address(am), abi.encodeCall(am.requestWithdrawalFor, (MAIN, 1, bytes32(uint256(1)))), notAcct);
        _gated(address(am), abi.encodeCall(am.payWithdrawal, (bytes32(uint256(1)))), notAcct);
        _gated(address(am), abi.encodeCall(am.setDelegateFor, (MAIN, address(0xBEEF), true, 0)), notAcct);
        _gated(address(am), abi.encodeCall(am.closeSubaccount, (SUB2)), notAcct);

        _gated(address(am), abi.encodeCall(am.moveFor, (MAIN, SUB, 1)), _sel(IAccountManager.NotTradeExecutor.selector));

        bytes memory notEither = _sel(IAccountManager.NotTradeOrLiquidationExecutor.selector);
        _gated(address(am), abi.encodeCall(am.applyProfit, (SUB, 1)), notEither);
        _gated(address(am), abi.encodeCall(am.applyLoss, (SUB, 1)), notEither);
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](1);
        shares[0] = IAccountManager.CommissionShare({recipient: alice, share: 1e18});
        _gated(address(am), abi.encodeCall(am.chargeCommission, (SUB, 1, shares)), notEither);

        bytes memory notLiq = _sel(IAccountManager.NotLiquidationExecutor.selector);
        _gated(address(am), abi.encodeCall(am.seizeToLP, (SUB, 1)), notLiq);
        _gated(address(am), abi.encodeCall(am.writeOffDebtIfFlat, (SUB)), notLiq);

        _gated(address(am), abi.encodeCall(am.withdrawFromLP, (1)), _sel(IAccountManager.NotLPEquity.selector));
        _gated(address(am), abi.encodeCall(am.depositFromLP, (1)), _sel(IAccountManager.NotLP.selector));
        _gated(address(am), abi.encodeCall(am.setDepositsPaused, (true)), _sel(IRoleBase.NotRiskAdmin.selector));
    }

    /* ============================================================ */
    /* ===================== MarketRegistry ======================= */
    /* ============================================================ */

    function test_marketRegistry_gates_shouldRefuseBothExtremes() public {
        IMarketRegistry.BookDelta memory delta;
        IMarketRegistry.Mark memory mark = IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: 1});
        bytes memory notPm = _sel(IMarketRegistry.NotPositionManager.selector);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.updateBook, (MKT, delta, mark)), notPm);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.settleBook, (MKT, delta)), notPm);
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.applyMark, (MKT, mark)),
            _sel(IMarketRegistry.NotLPEquity.selector)
        );

        bytes memory notRisk = _sel(IRoleBase.NotRiskAdmin.selector);
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.setStatus, (MKT, IMarketRegistry.MarketStatus.PAUSED)),
            notRisk
        );
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.setLiqPenaltyRate, (MKT, 0)), notRisk);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.setMaxCommission, (MKT, 0)), notRisk);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.setOiCaps, (MKT, 1, 1)), notRisk);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.setSizeRules, (MKT, 0, 0)), notRisk);
        IMarketRegistry.AccrualCaps memory caps;
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.setAccrualCaps, (MKT, caps)), notRisk);
        IMarketRegistry.MarketConfig memory config = marketRegistry.configOf(MKT);
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.listMarket, (config)), notRisk);

        bytes memory notOp = _sel(IRoleBase.NotOperator.selector);
        uint16[] memory ids = new uint16[](1);
        ids[0] = MKT;
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.pauseMarkets, (ids)), notOp);
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.pushFunding, (new IMarketRegistry.FundingUpdate[](0))),
            notOp
        );
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.pushRoll, (new IMarketRegistry.RollUpdate[](0))),
            notOp
        );
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.pushBorrow, (new IMarketRegistry.BorrowUpdate[](0))),
            notOp
        );
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.pushDividend, (new IMarketRegistry.DividendUpdate[](0))),
            notOp
        );
        _gated(address(marketRegistry), abi.encodeCall(marketRegistry.pushSplit, (MKT, 2e18)), notOp);

        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.setRiskParams, (new IMarketRegistry.RiskParamsUpdate[](0))),
            _sel(IRoleBase.NotOperatorOrRiskAdmin.selector)
        );
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.adjustAccruals, (new IMarketRegistry.AccrualAdjustment[](0))),
            _sel(IRoleBase.NotSecurityAdmin.selector)
        );
    }

    /// @dev The operator-or-risk-admin gate with the two roles split across the probes' range:
    ///      each holder passes alone, an outsider on either side does not.
    function test_operatorOrRiskAdmin_whenHeldBySeparateAddresses_shouldAdmitBothAndNoOneElse() public {
        address op = address(0x2000);
        address risk = address(uint160(type(uint160).max) - 1);
        marketRegistry.setOperator(op);
        marketRegistry.setRiskAdmin(risk);
        IMarketRegistry.RiskParamsUpdate[] memory none = new IMarketRegistry.RiskParamsUpdate[](0);
        vm.prank(op);
        marketRegistry.setRiskParams(none);
        vm.prank(risk);
        marketRegistry.setRiskParams(none);
        _gated(
            address(marketRegistry),
            abi.encodeCall(marketRegistry.setRiskParams, (none)),
            _sel(IRoleBase.NotOperatorOrRiskAdmin.selector)
        );
        address mid = address(0x8000000000000000000000000000000000000000);
        vm.prank(mid);
        vm.expectRevert(IRoleBase.NotOperatorOrRiskAdmin.selector);
        marketRegistry.setRiskParams(none);
    }

    /* ============================================================ */
    /* ===================== PositionManager ====================== */
    /* ============================================================ */

    function test_positionManager_gates_shouldRefuseBothExtremes() public {
        IMarketRegistry.Mark memory mark = IMarketRegistry.Mark({price: MARK, fx: 1e18, timestamp: 1});
        bytes memory notTrade = _sel(IPositionManager.NotTradeExecutor.selector);
        _gated(
            address(positionManager), abi.encodeCall(positionManager.applyDelta, (SUB, MKT, 1, MARK, mark)), notTrade
        );
        _gated(address(positionManager), abi.encodeCall(positionManager.settle, (SUB, MKT)), notTrade);
        bytes memory notLiq = _sel(IPositionManager.NotLiquidationExecutor.selector);
        _gated(address(positionManager), abi.encodeCall(positionManager.liquidate, (SUB, MKT, -1, MARK, mark)), notLiq);
        _gated(address(positionManager), abi.encodeCall(positionManager.closeAtMark, (SUB, MKT, mark)), notLiq);
        _gated(
            address(positionManager),
            abi.encodeCall(positionManager.setMaxMarketsPerAccount, (3)),
            _sel(IRoleBase.NotRiskAdmin.selector)
        );
    }

    /* ============================================================ */
    /* ========================== Doors =========================== */
    /* ============================================================ */

    function test_doors_roleGates_shouldRefuseBothExtremes() public {
        bytes memory notSec = _sel(IRoleBase.NotSecurityAdmin.selector);
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.setHalter, (alice, true)), notSec);
        _gated(address(liquidationExecutor), abi.encodeCall(liquidationExecutor.setHalter, (alice, true)), notSec);
        _gated(address(accountDoor), abi.encodeCall(accountDoor.setHalter, (alice, true)), notSec);
        _gated(address(lpEquity), abi.encodeCall(lpEquity.setHalter, (alice, true)), notSec);
        _gated(address(lpEquity), abi.encodeCall(lpEquity.setWindow, (1)), notSec);
        _gated(address(lpEquity), abi.encodeCall(lpEquity.setMaxAge, (1)), notSec);
        tradeExecutor.halt();
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.unhalt, ()), notSec);
        _gated(
            address(tradeExecutor),
            abi.encodeCall(tradeExecutor.setCancelDelay, (1)),
            _sel(IRoleBase.NotRiskAdmin.selector)
        );
    }

    function test_doors_listGates_shouldRefuseOutsiders() public {
        bytes memory notKeeper = _sel(IKeeperBase.NotKeeper.selector);
        PriceBundle memory b;
        Commission memory c;
        SignedTradeIntent memory st;
        SignedFundingIntent memory sf;
        SignedRealizeIntent memory sr;
        SignedAccountIntent memory sa;
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.executeTradeIntent, (st, b, 0, c)), notKeeper);
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.executeFundingIntent, (sf, b)), notKeeper);
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.executeRealizeIntent, (sr)), notKeeper);
        _gated(
            address(tradeExecutor), abi.encodeCall(tradeExecutor.keeperCancelNonces, (new NonceCancel[](0))), notKeeper
        );
        _gated(address(liquidationExecutor), abi.encodeCall(liquidationExecutor.liquidate, (SUB, b, c)), notKeeper);
        _gated(address(liquidationExecutor), abi.encodeCall(liquidationExecutor.backstopLiquidate, (SUB, b)), notKeeper);
        _gated(
            address(liquidationExecutor), abi.encodeCall(liquidationExecutor.forceClose, (SUB, MKT, b, 0)), notKeeper
        );
        _gated(address(liquidationExecutor), abi.encodeCall(liquidationExecutor.closeDust, (SUB, MKT, b, 0)), notKeeper);
        _gated(address(accountDoor), abi.encodeCall(accountDoor.executeAccountIntent, (sa, "")), notKeeper);
        _gated(address(lpEquity), abi.encodeCall(lpEquity.pushMarks, (b)), notKeeper);
        _gated(
            address(accountDoor),
            abi.encodeCall(accountDoor.executeWithdrawal, (bytes32(0))),
            _sel(IAccountExecutor.NotWithdrawalPayer.selector)
        );
        _gated(address(lpEquity), abi.encodeCall(lpEquity.withdraw, (1)), _sel(ILPEquity.NotLP.selector));
        _gated(address(tradeExecutor), abi.encodeCall(tradeExecutor.halt, ()), _sel(IKeeperBase.NotHalter.selector));
    }
}
