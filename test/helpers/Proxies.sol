// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Vm} from "forge-std/Vm.sol";

Vm constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

/// @dev Deploys `implementation` behind a transparent proxy, initialized with `init`. The proxy
///      creates its own ProxyAdmin, owned by `adminOwner`, as the deploy script does.
function deployProxy(address implementation, address adminOwner, bytes memory init) returns (address) {
    return address(new TransparentUpgradeableProxy(implementation, adminOwner, init));
}

/// @dev The ProxyAdmin a transparent proxy created for itself, read from its ERC-1967 slot.
function proxyAdminOf(address proxy) view returns (ProxyAdmin) {
    return ProxyAdmin(address(uint160(uint256(VM.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
}

/// @dev The implementation a proxy delegates to, read from its ERC-1967 slot.
function implementationOf(address proxy) view returns (address) {
    return address(uint160(uint256(VM.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
}
