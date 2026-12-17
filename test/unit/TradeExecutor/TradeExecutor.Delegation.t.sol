// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {FundingIntent, ITradeExecutor, SignedTradeIntent, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {NonceLib} from "src/libraries/NonceLib.sol";

import {TradeExecutorTestBase} from "../../base/TradeExecutorTestBase.sol";
import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";

/// @notice TradeExecutor delegated trading: master and sub delegates, revoked and expired grants.
contract TradeExecutorDelegationTest is TradeExecutorTestBase {
    using NonceLib for uint256;

    // ── delegation: _requireAuthority ──

    function test_executeTradeIntent_whenMasterDelegate_shouldActOnTheMastersBook() public {
        address delegate = vm.addr(DELEGATE_PK);
        _grant(MAIN, true);
        int256 mainBefore = am.balanceOf(MAIN);

        FundingIntent memory f = _delegateFunding(SUB, 500e6);
        vm.expectEmit(true, true, true, true, address(tradeExecutor));
        emit ITradeExecutor.FundingExecuted(_nextSeq(), SUB, delegate, f.nonce);
        _execFunding(_signFundingAs(DELEGATE_PK, f), _bundle({mark: MARK, exec: 0}));

        TradeIntent memory o = _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0});
        vm.expectEmit(true, true, true, true, address(tradeExecutor));
        emit ITradeExecutor.IntentExecuted(_nextSeq(), SUB, MKT, delegate, o.nonce, true, 1e18);
        _exec(_signAs(DELEGATE_PK, o), _bundle({mark: MARK, exec: MARK}), 1e18);

        assertEq(_positionSize(), 1e18);
        assertEq(am.balanceOf(MAIN), mainBefore - 500e6); // funded from the master's main
        assertEq(am.balanceOf(SUB), 500e6);
        assertEq(tradeExecutor.nextSeq(delegate, o.nonce.getLane()), 1);
        assertEq(tradeExecutor.nextSeq(alice, o.nonce.getLane()), 0); // lanes are the signer's
    }

    function test_executeTradeIntent_whenSubDelegate_shouldTradeTheSub() public {
        _fundSub(1000e6); // the master funds the sub
        _grant(SUB, true);
        int256 mainBefore = am.balanceOf(MAIN);

        _exec(
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0})),
            _bundle({mark: MARK, exec: MARK}),
            1e18
        );
        assertEq(_positionSize(), 1e18);
        assertEq(am.balanceOf(MAIN), mainBefore); // main untouched
    }

    function test_executeTradeIntent_whenSubDelegateTargetsAnotherSub_shouldRevert() public {
        _fundSub(1000e6); // the master funds the sub
        _grant(SUB, true);
        _exec(
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0})),
            _bundle({mark: MARK, exec: MARK}),
            1e18
        );

        SignedTradeIntent memory si =
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB2, sizeDelta: 1e18, collateral: 0}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), SUB2));
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenDelegateSignsForAnotherMaster_shouldRevert() public {
        _grant(MAIN, true); // alice's grant covers alice only
        address other = vm.addr(OTHER_PK);
        _fund(other, 10_000e6);
        bytes32 otherSub = _openSub(other);

        SignedTradeIntent memory si =
            _signAs(DELEGATE_PK, _delegateIntent({account: otherSub, sizeDelta: 1e18, collateral: 0}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), otherSub));
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenGrantRemoved_shouldRevert() public {
        _grant(MAIN, true);
        SignedTradeIntent memory si =
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0}));
        _grant(MAIN, false);

        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), SUB));
        _exec(si, b, 1e18);
    }

    function test_executeTradeIntent_whenRegranted_shouldReviveEarlierSignedIntents() public {
        _fundSub(500e6);
        _grant(MAIN, true);
        SignedTradeIntent memory si =
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0}));
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        _grant(MAIN, false);
        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), SUB));
        _exec(si, b, 1e18);

        _grant(MAIN, true);
        _exec(si, b, 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenDelegationExpired_shouldDropTheDelegatesRestingOrders() public {
        _fundSub(500e6);
        uint64 until = uint64(vm.getBlockTimestamp() + 1 hours);
        vm.prank(accountExecutor);
        am.setDelegateFor(MAIN, vm.addr(DELEGATE_PK), true, until);

        // a resting order signed by the delegate while the grant is active
        SignedTradeIntent memory si =
            _signAs(DELEGATE_PK, _delegateIntent({account: SUB, sizeDelta: 1e18, collateral: 0}));

        vm.warp(uint256(until) + 1);
        PriceBundle memory b = _bundle({mark: MARK, exec: MARK});
        vm.expectRevert(_unauthorized(vm.addr(DELEGATE_PK), SUB));
        _exec(si, b, 1e18);

        // a renewed grant revives it
        vm.prank(accountExecutor);
        am.setDelegateFor(MAIN, vm.addr(DELEGATE_PK), true, 0);
        _exec(si, b, 1e18);
        assertEq(_positionSize(), 1e18);
    }

    function test_executeTradeIntent_whenDelegateIsErc1271Wallet_shouldExecute() public {
        uint256 ownerPk = 0x5AFE;
        ERC1271WalletMock wallet = new ERC1271WalletMock(vm.addr(ownerPk));
        vm.prank(accountExecutor);
        am.setDelegateFor(MAIN, address(wallet), true, 0);

        TradeIntent memory o = _fundedIntent({sizeDelta: 1e18, collateral: 500e6});
        o.signer = address(wallet);
        _exec(_signAs(ownerPk, o), _bundle({mark: MARK, exec: MARK}), 1e18);
        assertEq(_positionSize(), 1e18);
    }
}
