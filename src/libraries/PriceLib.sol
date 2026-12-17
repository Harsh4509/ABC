// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import {MarketQuote} from "../interfaces/IMargin.sol";
import {PriceBundle} from "../interfaces/IPricingBase.sol";

/**
 * @notice EIP-712 hashing + verification of pricing-engine price bundles.
 * The domain separator binds bundles to a chain + deployment through a shared anchor address
 * (the MarketRegistry, which every door already holds) rather than to one verifying contract,
 * so one signed bundle is accepted by the trade door, the liquidation door and the LP equity
 * door; the pricing engine signs (quotes[], timestamp) as typed data. A quote's exec, fx and
 * fillDelta are signed together, so a bundle that carries fills prices exactly those: one trade,
 * or the legs of one liquidation.
 */
library PriceLib {
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant NAME_HASH = keccak256("OstiumPricing");
    bytes32 internal constant VERSION_HASH = keccak256("1");

    bytes32 internal constant MARKET_QUOTE_TYPEHASH =
        keccak256("MarketQuote(uint16 marketId,uint192 mark,uint192 exec,uint192 fx,int256 fillDelta,uint8 session)");

    bytes32 internal constant PRICE_BUNDLE_TYPEHASH = keccak256(
        "PriceBundle(MarketQuote[] quotes,uint64 timestamp)MarketQuote(uint16 marketId,uint192 mark,uint192 exec,uint192 fx,int256 fillDelta,uint8 session)"
    );

    /**
     * @notice The bundle domain separator for this chain and `anchor` (the MarketRegistry).
     * @param anchor The verifying contract of the pricing domain: the MarketRegistry.
     * @return The domain separator.
     */
    function domainSeparator(address anchor) internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, anchor));
    }

    /**
     * @notice EIP-712 struct hash of a bundle (array of struct hashes per the spec).
     * @param bundle The price bundle.
     * @return The struct hash.
     */
    function hashBundle(PriceBundle calldata bundle) internal pure returns (bytes32) {
        uint256 n = bundle.quotes.length;
        bytes32[] memory hashes = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            MarketQuote calldata p = bundle.quotes[i];
            hashes[i] =
                keccak256(abi.encode(MARKET_QUOTE_TYPEHASH, p.marketId, p.mark, p.exec, p.fx, p.fillDelta, p.session));
        }
        return keccak256(abi.encode(PRICE_BUNDLE_TYPEHASH, keccak256(abi.encodePacked(hashes)), bundle.timestamp));
    }

    /**
     * @notice Recovers the EIP-712 signer of `bundle.sig` under `separator`; the
     *         caller checks it against its signer allowlist. Uses tryRecover: malformed
     *         signatures return address(0) rather than reverting (tryRecover never returns
     *         a zero signer with NoError).
     * @param bundle The price bundle with its signature.
     * @param separator The pricing domain separator.
     * @return The recovered signer, or address(0) for a malformed signature.
     */
    function recover(PriceBundle calldata bundle, bytes32 separator) internal pure returns (address) {
        bytes32 digest = MessageHashUtils.toTypedDataHash(separator, hashBundle(bundle));
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, bundle.sig);
        return err == ECDSA.RecoverError.NoError ? recovered : address(0);
    }
}
