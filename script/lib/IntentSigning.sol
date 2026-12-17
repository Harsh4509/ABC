// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

import {AccountIntent, SignedAccountIntent} from "src/interfaces/IAccountExecutor.sol";
import {MarketQuote} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {
    FundingIntent,
    RealizeIntent,
    SignedFundingIntent,
    SignedTradeIntent,
    TradeIntent
} from "src/interfaces/ITradeExecutor.sol";
import {AccountIntentLib} from "src/libraries/AccountIntentLib.sol";
import {IntentLib} from "src/libraries/IntentLib.sol";
import {PriceLib} from "src/libraries/PriceLib.sol";

/// @title  IntentSigning
/// @notice Off-chain side of the four signed objects the doors accept, for scripts that play the
///         trader and the pricing engine: trade and funding intents (TradeExecutor domain
///         "OstiumTrade"), account intents (AccountExecutor domain "OstiumAccount") and price
///         bundles (shared "OstiumPricing" domain anchored on the MarketRegistry). The struct
///         hashes are memory twins of the calldata-only libraries in src/libraries; the type
///         hashes are shared.
library IntentSigning {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function domainSeparator(string memory name, address verifyingContract) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                PriceLib.DOMAIN_TYPEHASH,
                keccak256(bytes(name)),
                keccak256(bytes("1")),
                block.chainid,
                verifyingContract
            )
        );
    }

    function hashTradeIntent(TradeIntent memory o) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    IntentLib.TRADE_TYPEHASH,
                    o.signer,
                    o.account,
                    o.marketId,
                    o.version,
                    o.sAtCreation,
                    o.sizeDelta,
                    o.reduceOnly,
                    o.allowPartial,
                    uint8(o.orderType)
                ),
                abi.encode(
                    o.triggerPrice,
                    o.priceBound,
                    o.notBefore,
                    o.validUntil,
                    uint8(o.timeInForce),
                    o.maxCommissionRate,
                    o.reserved,
                    o.reservedData,
                    o.nonce
                )
            )
        );
    }

    function hashFundingIntent(FundingIntent memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(IntentLib.FUNDING_TYPEHASH, o.signer, o.account, o.amount, o.notBefore, o.validUntil, o.nonce)
        );
    }

    function hashRealizeIntent(RealizeIntent memory o) internal pure returns (bytes32) {
        return keccak256(abi.encode(IntentLib.REALIZE_TYPEHASH, o.signer, o.account, o.marketId, o.version, o.nonce));
    }

    function signFundingIntent(uint256 pk, FundingIntent memory o, address tradeExecutor)
        internal
        view
        returns (SignedFundingIntent memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", domainSeparator("OstiumTrade", tradeExecutor), hashFundingIntent(o))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return SignedFundingIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function signTradeIntent(uint256 pk, TradeIntent memory o, address tradeExecutor)
        internal
        view
        returns (SignedTradeIntent memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", domainSeparator("OstiumTrade", tradeExecutor), hashTradeIntent(o))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return SignedTradeIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function hashAccountIntent(AccountIntent memory o) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AccountIntentLib.ACCOUNT_INTENT_TYPEHASH,
                o.signer,
                uint8(o.kind),
                uint8(o.mode),
                o.account,
                o.amount,
                o.delegate,
                o.allowed,
                o.delegateUntil,
                o.validUntil,
                o.nonce
            )
        );
    }

    function signAccountIntent(uint256 pk, AccountIntent memory o, address accountExecutor)
        internal
        view
        returns (SignedAccountIntent memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", domainSeparator("OstiumAccount", accountExecutor), hashAccountIntent(o))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return SignedAccountIntent({intent: o, sig: abi.encodePacked(r, s, v)});
    }

    function hashBundle(MarketQuote[] memory quotes, uint64 timestamp) internal pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](quotes.length);
        for (uint256 i; i < quotes.length; ++i) {
            MarketQuote memory p = quotes[i];
            hashes[i] = keccak256(
                abi.encode(PriceLib.MARKET_QUOTE_TYPEHASH, p.marketId, p.mark, p.exec, p.fx, p.fillDelta, p.session)
            );
        }
        return keccak256(abi.encode(PriceLib.PRICE_BUNDLE_TYPEHASH, keccak256(abi.encodePacked(hashes)), timestamp));
    }

    /// @dev Signs a bundle as the pricing engine; `anchor` is the MarketRegistry proxy.
    function signBundle(uint256 pk, MarketQuote[] memory quotes, uint64 timestamp, address anchor)
        internal
        view
        returns (PriceBundle memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", PriceLib.domainSeparator(anchor), hashBundle(quotes, timestamp))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return PriceBundle({quotes: quotes, timestamp: timestamp, sig: abi.encodePacked(r, s, v)});
    }

    /// @dev EIP-2612 permit for the collateral token, encoded the way AccountManager decodes it.
    function signPermit(
        uint256 pk,
        address owner,
        address spender,
        uint256 value,
        uint256 nonce,
        uint256 deadline,
        bytes32 tokenDomainSeparator
    ) internal pure returns (bytes memory) {
        bytes32 permitTypehash = keccak256(
            "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
        );
        bytes32 structHash = keccak256(abi.encode(permitTypehash, owner, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", tokenDomainSeparator, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(deadline, v, r, s);
    }
}
