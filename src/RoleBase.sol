// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {IRoleBase} from "./interfaces/IRoleBase.sol";

/**
 * @notice The owner and the named roles every V3 contract inherits. The owner is the timelock:
 *         it rewires contracts and rotates the roles. Renouncing ownership is disabled.
 *         Inherited, so its storage carries a gap.
 */
abstract contract RoleBase is IRoleBase, OwnableUpgradeable {
    /* ============================================================ */
    /* ==================== State Variables ======================= */
    /* ============================================================ */

    // critical calls that cannot wait for the timelock
    address public securityAdmin;
    // market and risk configuration
    address public riskAdmin;
    // automated, frequent operations
    address public operator;

    uint256[47] private __gap;

    /* ============================================================ */
    /* ======================== Modifiers ========================= */
    /* ============================================================ */

    // Each modifier calls a function instead of holding the check: a modifier body is copied into
    // every function that carries it, a function is stored once.

    /// @dev Restricts the function to the security admin.
    modifier onlySecurityAdmin() {
        _checkSecurityAdmin();
        _;
    }

    /// @dev Restricts the function to the risk admin.
    modifier onlyRiskAdmin() {
        _checkRiskAdmin();
        _;
    }

    /// @dev Restricts the function to the operator.
    modifier onlyOperator() {
        _checkOperator();
        _;
    }

    /// @dev Restricts the function to the operator and the risk admin.
    modifier onlyOperatorOrRiskAdmin() {
        _checkOperatorOrRiskAdmin();
        _;
    }

    /* ============================================================ */
    /* ======================= Initializer ======================== */
    /* ============================================================ */

    /**
     * @notice Initializes the owner. The named roles start unset; the owner sets them.
     * @param owner_ The owner.
     */
    function __RoleBase_init(address owner_) internal onlyInitializing {
        __Ownable_init(owner_);
    }

    /* ============================================================ */
    /* ===================== Admin Functions ====================== */
    /* ============================================================ */

    /// @inheritdoc IRoleBase
    function setSecurityAdmin(address securityAdmin_) external onlyOwner {
        if (securityAdmin_ == address(0)) revert ZeroRoleAddress();
        securityAdmin = securityAdmin_;
        emit SecurityAdminSet(securityAdmin_);
    }

    /// @inheritdoc IRoleBase
    function setRiskAdmin(address riskAdmin_) external onlyOwner {
        if (riskAdmin_ == address(0)) revert ZeroRoleAddress();
        riskAdmin = riskAdmin_;
        emit RiskAdminSet(riskAdmin_);
    }

    /// @inheritdoc IRoleBase
    function setOperator(address operator_) external onlyOwner {
        if (operator_ == address(0)) revert ZeroRoleAddress();
        operator = operator_;
        emit OperatorSet(operator_);
    }

    /// @notice Disabled: without an owner, no contract could be rewired again.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /* ============================================================ */
    /* ===================== Internal Functions =================== */
    /* ============================================================ */

    /// @dev Reverts unless the caller is the security admin.
    function _checkSecurityAdmin() internal view {
        if (msg.sender != securityAdmin) revert NotSecurityAdmin();
    }

    /// @dev Reverts unless the caller is the risk admin.
    function _checkRiskAdmin() internal view {
        if (msg.sender != riskAdmin) revert NotRiskAdmin();
    }

    /// @dev Reverts unless the caller is the operator.
    function _checkOperator() internal view {
        if (msg.sender != operator) revert NotOperator();
    }

    /// @dev Reverts unless the caller is the operator or the risk admin.
    function _checkOperatorOrRiskAdmin() internal view {
        if (msg.sender != operator && msg.sender != riskAdmin) revert NotOperatorOrRiskAdmin();
    }
}
