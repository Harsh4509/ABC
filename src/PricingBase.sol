// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {KeeperBase} from "./KeeperBase.sol";
import {MarketQuote} from "./interfaces/IMargin.sol";
import {IMarketRegistry} from "./interfaces/IMarketRegistry.sol";
import {IPricingBase, PriceBundle} from "./interfaces/IPricingBase.sol";
import {PriceLib} from "./libraries/PriceLib.sol";

/**
 * @notice What every door that consumes signed prices shares: the keeper gate, the market
 *         registry as the anchor of the pricing domain, the pricing-signer allowlist, bundle
 *         freshness, bundle verification and the lookup of one market's quote. Inherited, so
 *         its storage carries a gap.
 */
abstract contract PricingBase is KeeperBase, IPricingBase {
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // market registry; also the anchor of the shared pricing domain
    IMarketRegistry public marketRegistry;
    // bundle freshness window, seconds
    uint64 public maxBundleAge;
    // allowed price signers
    mapping(address signer => bool) public pricingSigners;

    uint256[48] private __gap;

    /* ============================================================ */
    /* ======================= Initializer ======================== */
    /* ============================================================ */

    /**
     * @notice Initializes the keeper base, the market registry, the first pricing signer and the
     *         bundle freshness window.
     * @param owner_ The owner.
     * @param marketRegistry_ The market registry; nonzero.
     * @param pricingSigner_ The initial allowed price signer.
     * @param maxBundleAge_ The bundle freshness window, seconds.
     */
    function __PricingBase_init(address owner_, address marketRegistry_, address pricingSigner_, uint64 maxBundleAge_)
        internal
        onlyInitializing
    {
        __KeeperBase_init(owner_);
        if (marketRegistry_ == address(0)) revert ZeroAddress();
        marketRegistry = IMarketRegistry(marketRegistry_);
        pricingSigners[pricingSigner_] = true;
        maxBundleAge = maxBundleAge_;
        emit PricingSignerSet(pricingSigner_, true);
        emit MaxBundleAgeSet(maxBundleAge_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IPricingBase
    function setPricingSigner(address signer, bool allowed) external onlyOwner {
        pricingSigners[signer] = allowed;
        emit PricingSignerSet(signer, allowed);
    }

    /// @inheritdoc IPricingBase
    function setMaxBundleAge(uint64 age) external onlyOwner {
        maxBundleAge = age;
        emit MaxBundleAgeSet(age);
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice Verifies the bundle is genuine and fresh:
     *         1. the EIP-712 signature (shared pricing domain) recovers to an allowed signer,
     *         2. the bundle is not future-dated,
     *         3. the bundle is no older than maxBundleAge.
     * @param bundle The price bundle to verify.
     */
    function _verifyBundle(PriceBundle calldata bundle) internal view {
        address signer = PriceLib.recover(bundle, PriceLib.domainSeparator(address(marketRegistry)));
        if (signer == address(0) || !pricingSigners[signer]) {
            revert BadBundleSignature();
        }
        if (bundle.timestamp > block.timestamp) revert FutureBundle(bundle.timestamp);
        uint64 age = block.timestamp.toUint64() - bundle.timestamp;
        if (age > maxBundleAge) revert StaleBundle(age);
    }

    /**
     * @notice Returns the quote the keeper points at, checked to be the market's. The
     *         pointer replaces a scan of the bundle: it addresses a quote, it is not one.
     * @param bundle The price bundle.
     * @param priceIndex The quote's index in the bundle.
     * @param marketId The market the quote must price.
     * @return px The market's quote.
     */
    function _quoteAt(PriceBundle calldata bundle, uint256 priceIndex, uint16 marketId)
        internal
        pure
        returns (MarketQuote calldata px)
    {
        if (priceIndex >= bundle.quotes.length) revert PriceIndexMismatch(marketId);
        px = bundle.quotes[priceIndex];
        if (px.marketId != marketId) revert PriceIndexMismatch(marketId);
    }

    /**
     * @notice The signed mark a touch or a push applies, from one quote.
     * @param px The market's quote.
     * @param timestamp The bundle timestamp.
     * @return The quote's mark and fx with the bundle timestamp.
     */
    function _markOf(MarketQuote calldata px, uint64 timestamp) internal pure returns (IMarketRegistry.Mark memory) {
        return IMarketRegistry.Mark({price: px.mark, fx: px.fx, timestamp: timestamp});
    }
}
