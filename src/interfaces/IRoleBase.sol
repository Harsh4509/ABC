// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title IRoleBase
 * @notice The named roles every V3 contract carries next to its owner. The owner is the
 *         timelock and rotates the roles; each role holds one address. One address may
 *         hold several roles, as on testnets where one key runs everything; keeping production
 *         roles on separate keys is the deployment's job.
 *         - securityAdmin: high-threshold multisig for critical calls that cannot wait for the
 *           timelock, such as lifting a halt.
 *         - riskAdmin: manual multisig for market and risk configuration.
 *         - operator: automated caller for frequent operations, such as accrual pushes.
 */
interface IRoleBase {
    /* ============================================================ */
    /* ======================== Events ============================ */
    /* ============================================================ */

    /**
     * @notice Emitted when the security admin is set.
     * @param securityAdmin The new security admin.
     */
    event SecurityAdminSet(address indexed securityAdmin);

    /**
     * @notice Emitted when the risk admin is set.
     * @param riskAdmin The new risk admin.
     */
    event RiskAdminSet(address indexed riskAdmin);

    /**
     * @notice Emitted when the operator is set.
     * @param operator The new operator.
     */
    event OperatorSet(address indexed operator);

    /* ============================================================ */
    /* ======================== Errors ============================ */
    /* ============================================================ */

    /// @notice Thrown when the caller is not the security admin.
    error NotSecurityAdmin();

    /// @notice Thrown when the caller is not the risk admin.
    error NotRiskAdmin();

    /// @notice Thrown when the caller is not the operator.
    error NotOperator();

    /// @notice Thrown when the caller is neither the operator nor the risk admin.
    error NotOperatorOrRiskAdmin();

    /// @notice Thrown when a role is set to address(0).
    error ZeroRoleAddress();

    /// @notice Thrown on renounceOwnership, which would freeze every owner function.
    error RenounceDisabled();

    /* ============================================================ */
    /* ==================== Mutative Functions ==================== */
    /* ============================================================ */

    /**
     * @notice Sets the security admin. Owner only.
     * @param securityAdmin The new security admin; not zero.
     */
    function setSecurityAdmin(address securityAdmin) external;

    /**
     * @notice Sets the risk admin. Owner only.
     * @param riskAdmin The new risk admin; not zero.
     */
    function setRiskAdmin(address riskAdmin) external;

    /**
     * @notice Sets the operator. Owner only.
     * @param operator The new operator; not zero.
     */
    function setOperator(address operator) external;

    /* ============================================================ */
    /* ===================== View Functions ======================= */
    /* ============================================================ */

    /**
     * @notice The security admin.
     * @return The security admin address.
     */
    function securityAdmin() external view returns (address);

    /**
     * @notice The risk admin.
     * @return The risk admin address.
     */
    function riskAdmin() external view returns (address);

    /**
     * @notice The operator.
     * @return The operator address.
     */
    function operator() external view returns (address);
}
