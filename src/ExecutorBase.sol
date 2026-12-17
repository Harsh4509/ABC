// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {PricingBase} from "./PricingBase.sol";
import {IAccountManager} from "./interfaces/IAccountManager.sol";
import {IExecutorBase} from "./interfaces/IExecutorBase.sol";
import {IMargin} from "./interfaces/IMargin.sol";
import {IPositionManager} from "./interfaces/IPositionManager.sol";
import {ScaleLib} from "./libraries/ScaleLib.sol";

/**
 * @notice What the position-moving doors (trade, liquidation) share on top of the pricing
 *         base: the downstream wiring, the single net settle with the ledger's
 *         unit rounding, and the health comparison. Inherited, so its storage carries a gap.
 */
abstract contract ExecutorBase is PricingBase, IExecutorBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // margin risk engine
    IMargin public margin;
    // account ledger
    IAccountManager public accountManager;
    // position manager
    IPositionManager public positionManager;

    uint256[47] private __gap;

    /* ============================================================ */
    /* ======================= Initializer ======================== */
    /* ============================================================ */

    /**
     * @notice Initializes the pricing base and the downstream wiring; every address but the
     *         pricing signer must be nonzero.
     * @param owner_ The owner.
     * @param margin_ The margin risk engine.
     * @param accountManager_ The account ledger.
     * @param positionManager_ The position manager.
     * @param marketRegistry_ The market registry.
     * @param pricingSigner_ The initial allowed price signer.
     * @param maxBundleAge_ The bundle freshness window, seconds.
     */
    function __ExecutorBase_init(
        address owner_,
        address margin_,
        address accountManager_,
        address positionManager_,
        address marketRegistry_,
        address pricingSigner_,
        uint64 maxBundleAge_
    ) internal onlyInitializing {
        __PricingBase_init(owner_, marketRegistry_, pricingSigner_, maxBundleAge_);
        if (margin_ == address(0) || accountManager_ == address(0) || positionManager_ == address(0)) {
            revert ZeroAddress();
        }
        margin = IMargin(margin_);
        accountManager = IAccountManager(accountManager_);
        positionManager = IPositionManager(positionManager_);
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /**
     * @notice Settles the call's aggregated cash once against the ledger. The ledger is token
     *         units: credits floor, charges ceil — one pool-favoring rounding per operation.
     * @param account The settled subaccount.
     * @param net The aggregated cash: settled accruals + realized PnL, signed, 1e18.
     */
    function _settleNet(bytes32 account, int256 net) internal {
        if (net > 0) {
            accountManager.applyProfit(account, ScaleLib.toUnitsFloor(net.toUint256()));
        } else if (net < 0) {
            accountManager.applyLoss(account, ScaleLib.toUnitsCeil((-net).toUint256()));
        }
    }

    /**
     * @notice True iff the book after is strictly healthier than the book before:
     *         freeAfter/mmrOpenAfter > freeBefore/mmrOpenBefore, compared exactly by
     *         cross-multiplication.
     * @param freeBefore The free equity (equity − reserve) before.
     * @param mmrOpenBefore The open-leg MMR before.
     * @param freeAfter The free equity after.
     * @param mmrOpenAfter The open-leg MMR after.
     * @return True if the health ratio strictly improved.
     */
    function _healthImproved(int256 freeBefore, uint256 mmrOpenBefore, int256 freeAfter, uint256 mmrOpenAfter)
        internal
        pure
        returns (bool)
    {
        return freeAfter * mmrOpenBefore.toInt256() > freeBefore * mmrOpenAfter.toInt256();
    }

    /**
     * @notice True iff the book after is less healthy than the book before.
     * @param freeBefore The free equity (equity − reserve) before.
     * @param mmrOpenBefore The open-leg MMR before.
     * @param freeAfter The free equity after.
     * @param mmrOpenAfter The open-leg MMR after.
     * @return True if the health ratio worsened.
     */
    function _healthWorsened(int256 freeBefore, uint256 mmrOpenBefore, int256 freeAfter, uint256 mmrOpenAfter)
        internal
        pure
        returns (bool)
    {
        return _healthImproved(freeAfter, mmrOpenAfter, freeBefore, mmrOpenBefore);
    }
}
