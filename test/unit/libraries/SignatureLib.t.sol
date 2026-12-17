// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {ERC1271WalletMock} from "../../mocks/ERC1271WalletMock.sol";
import {SignatureLib} from "src/libraries/SignatureLib.sol";

contract SignatureLibHarness {
    function isValid(address signer, bytes32 digest, bytes memory sig) external view returns (bool) {
        return SignatureLib.isValidSignatureNow(signer, digest, sig);
    }
}

/// @notice The one signature check: EOA key first (so EIP-7702-delegated EOAs are not misrouted to
///         ERC-1271), then the ERC-1271 fallback for contract wallets. Never reverts.
contract SignatureLibTest is Test {
    SignatureLibHarness internal lib;
    bytes32 internal constant DIGEST = keccak256("digest");

    address internal signer;
    uint256 internal signerPk;
    address internal other;
    uint256 internal otherPk;

    function setUp() public {
        lib = new SignatureLibHarness();
        (signer, signerPk) = makeAddrAndKey("signer");
        (other, otherPk) = makeAddrAndKey("other");
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_EoaKeyIsValid() public view {
        assertTrue(lib.isValid(signer, DIGEST, _sign(signerPk, DIGEST)));
        assertFalse(lib.isValid(signer, DIGEST, _sign(otherPk, DIGEST)), "other key");
        assertFalse(lib.isValid(signer, keccak256("else"), _sign(signerPk, DIGEST)), "other digest");
    }

    function test_Eip7702DelegatedEoaStillValidatesByKey() public {
        // an EOA that carries code (EIP-7702 delegation) but signs with its key: the ECDSA path
        // must accept before any ERC-1271 call, which this code could not answer
        vm.etch(signer, hex"00");
        assertTrue(signer.code.length > 0);
        assertTrue(lib.isValid(signer, DIGEST, _sign(signerPk, DIGEST)));
        assertFalse(lib.isValid(signer, DIGEST, _sign(otherPk, DIGEST)));
    }

    function test_Erc1271WalletValidatesThroughItsOwner() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(signer);
        assertTrue(lib.isValid(address(wallet), DIGEST, _sign(signerPk, DIGEST)));
        assertFalse(lib.isValid(address(wallet), DIGEST, _sign(otherPk, DIGEST)), "wallet rejects");
    }

    function test_MalformedAndEmptySignaturesAreInvalidNotReverting() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(signer);
        assertFalse(lib.isValid(signer, DIGEST, hex"deadbeef"));
        assertFalse(lib.isValid(signer, DIGEST, ""));
        assertFalse(lib.isValid(address(wallet), DIGEST, hex"deadbeef"));
        assertFalse(lib.isValid(address(0), DIGEST, _sign(signerPk, DIGEST)));
    }
}
