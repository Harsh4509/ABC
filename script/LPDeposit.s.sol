// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {AccountManager} from "src/AccountManager.sol";

import {DeployConfigLib} from "./lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry} from "./lib/DeploymentRegistry.sol";

/// @title  LPDeposit
/// @notice Deposits collateral from the LP's wallet into its AccountManager main account, the
///         counterparty buffer for every trade. Must be broadcast by the LP address itself (the
///         ledger only accepts depositFromLP from it). Env: AMOUNT_USDC (whole dollars).
contract LPDeposit is Script {
    error NotLP(address sender, address lp);

    function run() external {
        Deployment memory d = DeploymentRegistry.read(DeployConfigLib.deploymentName());
        AccountManager am = AccountManager(d.accountManager.proxy);
        uint256 amount = vm.envUint("AMOUNT_USDC") * 1e6;

        vm.startBroadcast();
        (, address sender,) = vm.readCallers();
        if (sender != am.lp()) revert NotLP(sender, am.lp());
        IERC20(d.collateralToken).approve(address(am), amount);
        am.depositFromLP(amount);
        vm.stopBroadcast();
        console2.log("LP deposited", amount, "USDC units");
    }
}
