// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import {AccountIntent} from "../interfaces/IAccountExecutor.sol";

/// @notice EIP-712 hashing of trader account intents under the account door's domain.
library AccountIntentLib {
    bytes32 internal constant ACCOUNT_INTENT_TYPEHASH = keccak256(
        "AccountIntent(address signer,uint8 kind,uint8 mode,bytes32 account,uint256 amount,address delegate,bool allowed,uint64 delegateUntil,uint64 validUntil,uint256 nonce)"
    );

    /**
     * @notice EIP-712 struct hash of an account intent.
     * @param intent The account intent.
     * @return The struct hash.
     */
    function hashIntent(AccountIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ACCOUNT_INTENT_TYPEHASH,
                intent.signer,
                uint8(intent.kind),
                uint8(intent.mode),
                intent.account,
                intent.amount,
                intent.delegate,
                intent.allowed,
                intent.delegateUntil,
                intent.validUntil,
                intent.nonce
            )
        );
    }

    /**
     * @notice The EIP-712 digest the trader signs for an account intent: its struct hash under
     *         `domainSeparator`. Unique per intent, so a withdrawal request is keyed by it.
     * @param intent The account intent.
     * @param domainSeparator The account door's EIP-712 domain separator.
     * @return The digest.
     */
    function digest(AccountIntent calldata intent, bytes32 domainSeparator) internal pure returns (bytes32) {
        return MessageHashUtils.toTypedDataHash(domainSeparator, hashIntent(intent));
    }
}
