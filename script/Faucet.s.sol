// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {CircleUsdcLib} from "./lib/CircleUsdc.sol";
import {DeployConfigLib} from "./lib/DeployConfig.sol";
import {Deployment, DeploymentRegistry} from "./lib/DeploymentRegistry.sol";

/// @title  Faucet
/// @notice Mints mock USDC to an address. Testnet only: the registry must say the collateral token is
///         the mock, and the broadcaster must be its master minter (the deployer).
///         Env: TO (address), AMOUNT_USDC (whole dollars, default 1_000_000).
contract Faucet is Script {
    error NotMockToken();

    function run() external {
        Deployment memory d = DeploymentRegistry.read(DeployConfigLib.deploymentName());
        if (!d.collateralTokenIsMock) revert NotMockToken();
        address to = vm.envAddress("TO");
        uint256 amount = vm.envOr("AMOUNT_USDC", uint256(1_000_000)) * 1e6;

        vm.startBroadcast();
        CircleUsdcLib.mint(d.collateralToken, to, amount);
        vm.stopBroadcast();
        console2.log("minted", amount, "USDC units to", to);
    }
}
