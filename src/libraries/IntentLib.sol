// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import {FundingIntent, RealizeIntent, TradeIntent} from "../interfaces/ITradeExecutor.sol";

/**
 * @notice EIP-712 hashing of trader intents.
 * The domain separator binds intents to a chain + Executor deployment (no cross-chain or
 * cross-version replay); the trader signs the full frozen type.
 */
library IntentLib {
    bytes32 internal constant TRADE_TYPEHASH = keccak256(
        "TradeIntent(address signer,bytes32 account,uint16 marketId,uint64 version,uint128 sAtCreation,int256 sizeDelta,bool reduceOnly,bool allowPartial,uint8 orderType,uint192 triggerPrice,uint192 priceBound,uint64 notBefore,uint64 validUntil,uint8 timeInForce,uint64 maxCommissionRate,uint256 reserved,bytes32 reservedData,uint256 nonce)"
    );

    bytes32 internal constant FUNDING_TYPEHASH = keccak256(
        "FundingIntent(address signer,bytes32 account,int256 amount,uint64 notBefore,uint64 validUntil,uint256 nonce)"
    );

    bytes32 internal constant REALIZE_TYPEHASH =
        keccak256("RealizeIntent(address signer,bytes32 account,uint16 marketId,uint64 version,uint256 nonce)");

    /**
     * @notice EIP-712 struct hash of a trade intent.
     * @dev Encoded in two halves (static types concatenate identically) to stay inside the
     *      legacy-codegen stack budget.
     * @param intent The trade intent.
     * @return The struct hash.
     */
    function hashTrade(TradeIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    TRADE_TYPEHASH,
                    intent.signer,
                    intent.account,
                    intent.marketId,
                    intent.version,
                    intent.sAtCreation,
                    intent.sizeDelta,
                    intent.reduceOnly,
                    intent.allowPartial,
                    uint8(intent.orderType)
                ),
                abi.encode(
                    intent.triggerPrice,
                    intent.priceBound,
                    intent.notBefore,
                    intent.validUntil,
                    uint8(intent.timeInForce),
                    intent.maxCommissionRate,
                    intent.reserved,
                    intent.reservedData,
                    intent.nonce
                )
            )
        );
    }

    /**
     * @notice EIP-712 struct hash of a funding intent.
     * @param intent The funding intent.
     * @return The struct hash.
     */
    function hashFunding(FundingIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                FUNDING_TYPEHASH,
                intent.signer,
                intent.account,
                intent.amount,
                intent.notBefore,
                intent.validUntil,
                intent.nonce
            )
        );
    }

    /**
     * @notice EIP-712 struct hash of a realize intent.
     * @param intent The realize intent.
     * @return The struct hash.
     */
    function hashRealize(RealizeIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(REALIZE_TYPEHASH, intent.signer, intent.account, intent.marketId, intent.version, intent.nonce)
        );
    }

    /**
     * @notice The EIP-712 digest the trader signs for a trade: its struct hash under `domainSeparator`.
     * @param intent The trade intent.
     * @param domainSeparator The trade door's EIP-712 domain separator.
     * @return The digest.
     */
    function digest(TradeIntent calldata intent, bytes32 domainSeparator) internal pure returns (bytes32) {
        return MessageHashUtils.toTypedDataHash(domainSeparator, hashTrade(intent));
    }

    /**
     * @notice The EIP-712 digest the trader signs for a funding: its struct hash under `domainSeparator`.
     * @param intent The funding intent.
     * @param domainSeparator The trade door's EIP-712 domain separator.
     * @return The digest.
     */
    function digest(FundingIntent calldata intent, bytes32 domainSeparator) internal pure returns (bytes32) {
        return MessageHashUtils.toTypedDataHash(domainSeparator, hashFunding(intent));
    }

    /**
     * @notice The EIP-712 digest the trader signs for a realize: its struct hash under `domainSeparator`.
     * @param intent The realize intent.
     * @param domainSeparator The trade door's EIP-712 domain separator.
     * @return The digest.
     */
    function digest(RealizeIntent calldata intent, bytes32 domainSeparator) internal pure returns (bytes32) {
        return MessageHashUtils.toTypedDataHash(domainSeparator, hashRealize(intent));
    }
}
