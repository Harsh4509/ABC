// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/**
 * @notice One signature check for every trader-signed message: EOAs and contract wallets.
 * ECDSA recovery runs first so EIP-7702-delegated EOAs, which carry code but still sign with
 * their key, are not misrouted to ERC-1271; the 1271 fallback covers Safe multisigs and smart
 * accounts. Malformed signatures never revert, they are simply invalid.
 */
library SignatureLib {
    /**
     * @notice Whether `signature` over `digest` is the signer's: its ECDSA key first, then ERC-1271.
     * @param signer The address the message names as its signer.
     * @param digest The digest that was signed.
     * @param signature The signature to check.
     * @return True if the signature is valid for the signer.
     */
    function isValidSignatureNow(address signer, bytes32 digest, bytes memory signature) internal view returns (bool) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == signer) return true;
        return SignatureChecker.isValidERC1271SignatureNow(signer, digest, signature);
    }
}
