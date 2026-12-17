// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {LPEquity} from "src/LPEquity.sol";
import {RoleBase} from "src/RoleBase.sol";
import {IMargin} from "src/interfaces/IMargin.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";
import {ITradeExecutor} from "src/interfaces/ITradeExecutor.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";
import {deployProxy} from "../../helpers/Proxies.sol";

/// @notice The owner and the named roles every V3 contract inherits from RoleBase: only the owner
///         sets a role, a role is never zero, ownership cannot be renounced, and one address may
///         hold several roles.
contract RoleBaseTest is FullStackTestBase {
    address internal rando = makeAddr("rando");

    /// @dev Every contract that carries the roles in the full stack.
    function _holders() internal view returns (RoleBase[6] memory) {
        return [
            RoleBase(address(am)),
            RoleBase(address(marketRegistry)),
            RoleBase(address(positionManager)),
            RoleBase(address(margin)),
            RoleBase(address(tradeExecutor)),
            RoleBase(address(liquidationExecutor))
        ];
    }

    function test_setters_whenOwner_shouldSetAndEmit() public {
        address securityAdmin = makeAddr("securityAdmin");
        address riskAdmin = makeAddr("riskAdmin");
        address operator = makeAddr("operator");
        RoleBase[6] memory c = _holders();
        for (uint256 i; i < c.length; ++i) {
            vm.expectEmit(true, false, false, false, address(c[i]));
            emit IRoleBase.SecurityAdminSet(securityAdmin);
            c[i].setSecurityAdmin(securityAdmin);
            vm.expectEmit(true, false, false, false, address(c[i]));
            emit IRoleBase.RiskAdminSet(riskAdmin);
            c[i].setRiskAdmin(riskAdmin);
            vm.expectEmit(true, false, false, false, address(c[i]));
            emit IRoleBase.OperatorSet(operator);
            c[i].setOperator(operator);

            assertEq(c[i].securityAdmin(), securityAdmin);
            assertEq(c[i].riskAdmin(), riskAdmin);
            assertEq(c[i].operator(), operator);
        }
    }

    function test_setters_whenNotOwner_shouldRevert() public {
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando);
        RoleBase[6] memory c = _holders();
        for (uint256 i; i < c.length; ++i) {
            vm.startPrank(rando);
            vm.expectRevert(err);
            c[i].setSecurityAdmin(rando);
            vm.expectRevert(err);
            c[i].setRiskAdmin(rando);
            vm.expectRevert(err);
            c[i].setOperator(rando);
            vm.stopPrank();
        }
    }

    function test_setters_whenRoleHolderButNotOwner_shouldRevert() public {
        // a role never rotates itself or another role: rotation is the owner's
        address securityAdmin = makeAddr("securityAdmin");
        marketRegistry.setSecurityAdmin(securityAdmin);
        vm.prank(securityAdmin);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, securityAdmin));
        marketRegistry.setOperator(securityAdmin);
    }

    function test_setters_whenZeroAddress_shouldRevert() public {
        RoleBase[6] memory c = _holders();
        for (uint256 i; i < c.length; ++i) {
            vm.expectRevert(IRoleBase.ZeroRoleAddress.selector);
            c[i].setSecurityAdmin(address(0));
            vm.expectRevert(IRoleBase.ZeroRoleAddress.selector);
            c[i].setRiskAdmin(address(0));
            vm.expectRevert(IRoleBase.ZeroRoleAddress.selector);
            c[i].setOperator(address(0));
        }
    }

    function test_setters_whenOneAddressHoldsSeveralRoles_shouldAllow() public view {
        // the test contract owns every contract and holds every role, as one testnet key does
        RoleBase[6] memory c = _holders();
        for (uint256 i; i < c.length; ++i) {
            assertEq(Ownable(address(c[i])).owner(), address(this));
            assertEq(c[i].securityAdmin(), address(this));
            assertEq(c[i].riskAdmin(), address(this));
            assertEq(c[i].operator(), address(this));
        }
    }

    function test_renounceOwnership_whenCalled_shouldRevertForEveryone() public {
        RoleBase[6] memory c = _holders();
        for (uint256 i; i < c.length; ++i) {
            vm.expectRevert(IRoleBase.RenounceDisabled.selector);
            Ownable(address(c[i])).renounceOwnership();
            vm.prank(rando);
            vm.expectRevert(IRoleBase.RenounceDisabled.selector);
            Ownable(address(c[i])).renounceOwnership();
            assertEq(Ownable(address(c[i])).owner(), address(this), "ownership kept");
        }
    }

    function test_transferOwnership_whenOwner_shouldMoveRotationRights() public {
        address timelock = makeAddr("timelock");
        marketRegistry.transferOwnership(timelock);
        assertEq(marketRegistry.owner(), timelock);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        marketRegistry.setOperator(rando);
        vm.prank(timelock);
        marketRegistry.setOperator(rando);
        assertEq(marketRegistry.operator(), rando);
    }

    function test_rolesStartUnset_whenFreshlyInitialized() public {
        LPEquity fresh = LPEquity(
            deployProxy(
                address(new LPEquity()),
                makeAddr("proxyAdmin"),
                abi.encodeCall(
                    LPEquity.initialize, (address(this), address(am), address(marketRegistry), signer, 60, 30, 300)
                )
            )
        );
        assertEq(fresh.owner(), address(this));
        assertEq(fresh.securityAdmin(), address(0));
        assertEq(fresh.riskAdmin(), address(0));
        assertEq(fresh.operator(), address(0));

        // an unset role gates every caller out
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        fresh.setWindow(1);
    }

    function test_marginWiring_whenZeroAddress_shouldRevert() public {
        vm.expectRevert(IMargin.ZeroAddress.selector);
        margin.setAccountManager(address(0));
        vm.expectRevert(IMargin.ZeroAddress.selector);
        margin.setPositionManager(address(0));
        vm.expectRevert(IMargin.ZeroAddress.selector);
        margin.setMarketRegistry(address(0));
    }

    function test_setCancelDelay_whenAboveMax_shouldRevert() public {
        uint64 max = tradeExecutor.MAX_CANCEL_DELAY();
        tradeExecutor.setCancelDelay(max);
        assertEq(tradeExecutor.cancelDelay(), max);

        vm.expectRevert(abi.encodeWithSelector(ITradeExecutor.CancelDelayTooLong.selector, max + 1));
        tradeExecutor.setCancelDelay(max + 1);
    }

    function test_setCancelDelay_whenNotRiskAdmin_shouldRevert() public {
        tradeExecutor.setRiskAdmin(rando);
        vm.expectRevert(IRoleBase.NotRiskAdmin.selector);
        tradeExecutor.setCancelDelay(1);
        vm.prank(rando);
        tradeExecutor.setCancelDelay(1);
        assertEq(tradeExecutor.cancelDelay(), 1);
    }
}

