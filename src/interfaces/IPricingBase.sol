// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IKeeperBase} from "./IKeeperBase.sol";
import {MarketQuote} from "./IMargin.sol";
import {IMarketRegistry} from "./IMarketRegistry.sol";

/* ============================================================ */
/* ===================== Structs & Enums ====================== */
/* ============================================================ */

/**
 * @notice The price set an operation needs, under one pricing-engine signature.
 * @param quotes One quote per market the operation needs: mark, exec, fx and fill.
 * @param timestamp Freshness anchor for the whole bundle.
 * @param sig Pricing-engine EIP-712 signature over the bundle (shared pricing domain, PriceLib).
 */
struct PriceBundle {
    MarketQuote[] quotes;
    uint64 timestamp;
    bytes sig;
}

/**
 * @title IPricingBase
 * @notice What every door that consumes signed prices shares: the pricing-signer allowlist
 *         and the bundle freshness window, anchored on the market registry's pricing domain.
 */
interface IPricingBase is IKeeperBase {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when a pricing signer is added or removed.
     * @param signer The signer address.
     * @param allowed True if added.
     */
    event PricingSignerSet(address indexed signer, bool allowed);

    /**
     * @notice Emitted when the bundle freshness window is changed.
     * @param maxBundleAge The new freshness window, in seconds.
     */
    event MaxBundleAgeSet(uint64 maxBundleAge);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the bundle signer is not an allowed pricing signer.
    error BadBundleSignature();
    /// @notice Thrown when the bundle is older than maxBundleAge.
    error StaleBundle(uint64 age);
    /// @notice Thrown when the bundle's timestamp is in the future.
    error FutureBundle(uint64 timestamp);
    /// @notice Thrown when a price index is out of the bundle or addresses another market.
    error PriceIndexMismatch(uint16 marketId);
    /// @notice Thrown when a required address parameter is address(0).
    error ZeroAddress();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Adds or removes a pricing-engine signer. Owner only.
     * @param signer The signer address.
     * @param allowed True to add.
     */
    function setPricingSigner(address signer, bool allowed) external;

    /**
     * @notice Sets the bundle freshness window. Owner only.
     * @param age The new window, seconds.
     */
    function setMaxBundleAge(uint64 age) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice True if the address is an allowed pricing signer.
     * @param signer The address to query.
     * @return True if allowed.
     */
    function pricingSigners(address signer) external view returns (bool);

    /**
     * @notice The bundle freshness window, seconds.
     * @return The window, seconds.
     */
    function maxBundleAge() external view returns (uint64);

    /**
     * @notice The market registry; also the anchor of the shared pricing domain.
     * @return The MarketRegistry contract.
     */
    function marketRegistry() external view returns (IMarketRegistry);
}
