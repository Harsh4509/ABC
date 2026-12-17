// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    CLOSE_ALL,
    FundingIntent,
    ITradeExecutor,
    SignedFundingIntent,
    SignedTradeIntent,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice TradeExecutor intent authentication: keeper gate, halt, trader signature, account
///         and version checks, and the validity window.
contract TradeExecutorAuthTest is TradeExecutorTestBase {
    // ── access: onlyKeeper ──

    function test_executeTradeIntent_whenCallerNotKeeper_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        PriceBundle memory b = _withFill(_bundle({mark: MARK, exec: MARK}), si.intent, 1e18);
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        tradeExecutor.executeTradeIntent(si, b, 0, _noCommission());
    }

    // ── access: halt ──

    function test_executeTradeIntent_whenDoorHalted_shouldRevert() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        tradeExecutor.halt();
        vm.expectRevert(IKeeperBase.Halted.selector);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        // the halt is the trade door's alone
        assertFalse(liquidationExecutor.halted());
    }

    function test_executeFundingIntent_whenDoorHalted_shouldRevert() public {
        SignedFundingIntent memory si = _signFundingAs(TRADER_PK, _fundingIntent(500e6));
        tradeExecutor.halt();
        vm.expectRevert(IKeeperBase.Halted.selector);
        _execFunding(si, _bundle({mark: MARK, exec: 0}));
    }

    function test_executeTradeIntent_whenUnhalted_shouldExecute() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        tradeExecutor.halt();
        tradeExecutor.unhalt();
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSizeOn(SUB, MKT), 1e18);
    }

    function test_invalidateLane_whenDoorHalted_shouldSucceed() public {
        // a trader cancels through a halt: the halt gates keepers, not traders
        tradeExecutor.halt();
        vm.prank(alice);
        tradeExecutor.invalidateLane(42);
        assertEq(tradeExecutor.laneOf(alice, 42).invalidFrom, uint64(vm.getBlockTimestamp() + CANCEL_DELAY));
    }

    // ── signature: _verifySignature ──

    function test_executeTradeIntent_whenSignatureNotSigners_shouldRevert() public {
        // a limit order signed by a foreign key recovers to the wrong signer
        SignedTradeIntent memory si = _signAs(OTHER_PK, _limitIntent({sizeDelta: 1e18, limit: 2100e18}));
        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenSignatureMalformed_shouldRevert() public {
        // garbage sig bytes recover to address(0) rather than a wrong signer
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        si.sig = hex"deadbeef";
        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenSignerIsErc1271Wallet_shouldExecute() public {
        uint256 ownerPk = 0x5AFE;
        ERC1271WalletMock wallet = new ERC1271WalletMock(vm.addr(ownerPk));
        _fund(address(wallet), 10_000e6);
        bytes32 walletSub = _openSub(address(wallet));

        FundingIntent memory f = _fundingIntentAs(walletSub, 500e6);
        f.signer = address(wallet);
        _execFunding(_signFundingAs(ownerPk, f), _bundle({mark: MARK, exec: 0}));

        TradeIntent memory o = _intentAs({account: walletSub, sizeDelta: 1e18, collateral: 0});
        o.signer = address(wallet);
        _exec(_signAs(ownerPk, o), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSizeOn(walletSub, MKT), 1e18);
        assertEq(am.balanceOf(walletSub), 500e6);
    }

    function test_executeTradeIntent_whenErc1271WalletRejects_shouldRevert() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(vm.addr(0x5AFE));
        _fund(address(wallet), 10_000e6);
        bytes32 walletSub = _openSub(address(wallet));

        TradeIntent memory o = _intentAs({account: walletSub, sizeDelta: 1e18, collateral: 0});
        o.signer = address(wallet);
        vm.expectRevert(ITradeExecutor.BadIntentSignature.selector);
        _exec(_signAs(OTHER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18); // not the wallet's owner
    }

    // ── account: _verifyAccount ──

    function test_executeTradeIntent_whenSubaccountClosed_shouldRevert() public {
        bytes32 closed = _openSub(alice);
        vm.prank(accountExecutor);
        am.closeSubaccount(closed);

        // exec 10% under mark covers the 10% IMR: the post-trade check alone would pass this open
        TradeIntent memory trade = _intentAs({account: closed, sizeDelta: 1e18, collateral: 0});
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, closed));
        _exec(_signAs(TRADER_PK, trade), _bundle({mark: MARK, exec: 1800e18}), 1e18);

        FundingIntent memory topUp = _fundingIntentAs(closed, 500e6);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.InvalidAccount.selector, closed));
        _execFunding(_signFundingAs(TRADER_PK, topUp), _bundle({mark: MARK, exec: 0}));
    }

    function test_executeTradeIntent_whenSignerNotMaster_shouldRevert() public {
        // alice signs over an open subaccount she does not master
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        o.account = _openSub(vm.addr(OTHER_PK));
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.Unauthorized.selector, alice, o.account));
        _exec(_signAs(TRADER_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenVersionStale_shouldRevert() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory tp = _takeProfitIntent({sizeDelta: -10e18, trigger: 2200e18, limit: 2200e18});
        tp.version = 1;
        SignedTradeIntent memory si = _signAs(TRADER_PK, tp);

        _exec(_signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})), _bundle({mark: MARK, exec: MARK}), 10e18);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.StaleVersion.selector, uint64(1), uint64(2)));
        _exec(si, _bundle({mark: MARK, exec: MARK}), 10e18);
    }

    function test_executeTradeIntent_whenVersionPinnedToLiveEpoch_shouldExecute() public {
        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        TradeIntent memory tp = _takeProfitIntent({sizeDelta: -10e18, trigger: 2100e18, limit: 2100e18});
        tp.version = 1;

        _exec(_signAs(TRADER_PK, tp), _bundle({mark: 2200e18, exec: 2200e18}), 10e18);
        assertEq(_positionSize(), 0);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
    }

    function test_executeTradeIntent_whenVersionWildcard_shouldExecuteOnAnyEpoch() public {
        SignedTradeIntent memory si = _signAs(TRADER_PK, _fundedIntent({sizeDelta: 1e18, collateral: 500e6}));
        assertEq(si.intent.version, 0);

        _openFundedAs({account: SUB, size: 10e18, collateral: 3000e6});
        _exec(_signAs(TRADER_PK, _intent({sizeDelta: CLOSE_ALL})), _bundle({mark: MARK, exec: MARK}), 10e18);

        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);
        assertEq(positionManager.liveVersion(SUB, MKT), 2);
    }

    // ── window: _requireInWindow ──

    function test_executeTradeIntent_whenBeforeWindow_shouldRevert() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        o.notBefore = uint64(vm.getBlockTimestamp() + 100);
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.NotYetValid.selector, o.notBefore));
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);

        vm.warp(o.notBefore);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenExpired_shouldRevert() public {
        TradeIntent memory valid = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        valid.validUntil = uint64(vm.getBlockTimestamp());
        _exec(_signAs(TRADER_PK, valid), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);

        TradeIntent memory o = _intent({sizeDelta: 1e18});
        o.validUntil = uint64(vm.getBlockTimestamp());
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.Expired.selector, o.validUntil));
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
    }

    function test_executeTradeIntent_whenNoExpirySet_shouldExecuteAfterLongDelay() public {
        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        assertEq(o.validUntil, 0);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        _exec(si, _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);
    }
}
