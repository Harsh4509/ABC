// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

/// @notice One leg of a liquidation plan as the pricing engine signs it: the fill written into
///         the market's quote. Negative sells, reducing a long.
struct Reduction {
    uint16 marketId;
    int256 fillDelta;
}

/// @notice Test-side EIP-712 hashing for memory bundles (mirrors src/libraries/PriceLib.sol,
///         which operates on calldata): the shared pricing domain (anchored on the MarketRegistry)
///         plus a generic domain separator for signing trader intents against a door.
library BundleLib {
    bytes32 internal constant MARKET_QUOTE_TYPEHASH =
        keccak256("MarketQuote(uint16 marketId,uint192 mark,uint192 exec,uint192 fx,int256 fillDelta,uint8 session)");

    bytes32 internal constant PRICE_BUNDLE_TYPEHASH = keccak256(
        "PriceBundle(MarketQuote[] quotes,uint64 timestamp)MarketQuote(uint16 marketId,uint192 mark,uint192 exec,uint192 fx,int256 fillDelta,uint8 session)"
    );

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    function domainSeparator(string memory name, address verifyingContract, uint256 chainId)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes("1")), chainId, verifyingContract)
        );
    }

    /// @dev The pricing-engine bundle domain: name OstiumPricing, anchored on the MarketRegistry.
    function pricingDomainSeparator(address anchor, uint256 chainId) internal pure returns (bytes32) {
        return domainSeparator("OstiumPricing", anchor, chainId);
    }

    function structHash(MarketQuote[] memory quotes, uint64 timestamp) internal pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](quotes.length);
        for (uint256 i; i < quotes.length; ++i) {
            MarketQuote memory p = quotes[i];
            hashes[i] =
                keccak256(abi.encode(MARKET_QUOTE_TYPEHASH, p.marketId, p.mark, p.exec, p.fx, p.fillDelta, p.session));
        }
        return keccak256(abi.encode(PRICE_BUNDLE_TYPEHASH, keccak256(abi.encodePacked(hashes)), timestamp));
    }

    function digest(MarketQuote[] memory quotes, uint64 timestamp, address anchor, uint256 chainId)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked("\x19\x01", pricingDomainSeparator(anchor, chainId), structHash(quotes, timestamp))
        );
    }

    /// @dev The price index a keeper passes for `marketId`: its entry's position in the bundle,
    ///      or one past the end when the bundle has no entry for it.
    function indexOf(PriceBundle memory bundle, uint16 marketId) internal pure returns (uint32) {
        uint256 n = bundle.quotes.length;
        for (uint256 i; i < n; ++i) {
            if (bundle.quotes[i].marketId == marketId) return uint32(i);
        }
        return uint32(n);
    }

    /// @dev Makes `plan` the bundle's only fills, in place and unsigned: the caller signs the
    ///      result. Every other entry is cleared; a leg whose market has no entry is left out.
    function setPlan(PriceBundle memory bundle, Reduction[] memory plan) internal pure {
        for (uint256 i; i < bundle.quotes.length; ++i) {
            bundle.quotes[i].fillDelta = 0;
        }
        for (uint256 i; i < plan.length; ++i) {
            uint256 index = indexOf(bundle, plan[i].marketId);
            if (index < bundle.quotes.length) bundle.quotes[index].fillDelta = plan[i].fillDelta;
        }
    }
}
