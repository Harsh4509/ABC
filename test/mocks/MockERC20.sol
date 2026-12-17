// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

import {SignatureLib} from "src/libraries/SignatureLib.sol";

/// @notice Mintable ERC20 with configurable decimals and EIP-2612 permit that, like FiatToken v2.2
///         (native USDC), accepts both EOA and ERC-1271 owners — ECDSA first, 1271 fallback — and
///         also offers the bytes-signature permit variant. Stands in for USDC (6) and other-decimal
///         tokens so the same suite covers both.
contract MockERC20 is ERC20, ERC20Permit {
    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint8 internal immutable _decimals;

    constructor(uint8 decimals_) ERC20("MockERC20", "MOCK") ERC20Permit("MockERC20") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    /// @inheritdoc ERC20Permit
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        public
        override
    {
        _permit(owner, spender, value, deadline, abi.encodePacked(r, s, v));
    }

    /// @notice The FiatToken v2.2 variant: any signature encoding the owner accepts (EOA or ERC-1271).
    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes memory signature) external {
        _permit(owner, spender, value, deadline, signature);
    }

    function _permit(address owner, address spender, uint256 value, uint256 deadline, bytes memory signature) internal {
        if (block.timestamp > deadline) revert ERC2612ExpiredSignature(deadline);
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline));
        bytes32 digest = _hashTypedDataV4(structHash);
        if (!SignatureLib.isValidSignatureNow(owner, digest, signature)) {
            revert ERC2612InvalidSigner(address(0), owner);
        }
        _approve(owner, spender, value);
    }
}
