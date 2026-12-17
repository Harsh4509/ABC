// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

/// @notice The parts of one deployment that never change across upgrades. Written once to
///         deployments/<name>.json by Deploy and read by every follow-up script.
///
///         Implementation addresses are deliberately absent: they change with every upgrade and
///         live in each proxy's EIP-1967 slot. Which commit a deployment runs is the git tag
///         `deployed/<name>`, moved by the pipeline after each successful upgrade.
struct Deployment {
    string name;
    uint256 chainId;
    uint256 deployedAt;
    /// @dev Block of the deploy's first transaction, where log scans start. The forge script cannot
    ///      know it (block.number on Arbitrum is the L1 block), so script/deploy.sh fills it in from the
    ///      broadcast receipts. Zero until then.
    uint256 startBlock;
    /// @dev Free text from $DEPLOY_NOTE, e.g. which fork this is. Empty on real chains.
    string note;
    address deployer;
    address admin;
    address collateralToken;
    bool collateralTokenIsMock;
    ProxySet accountManager;
    ProxySet marketRegistry;
    ProxySet positionManager;
    ProxySet margin;
    ProxySet tradeExecutor;
    ProxySet liquidationExecutor;
    ProxySet accountExecutor;
    /// @dev The LP's equity door. Zero in a registry written before it was deployed.
    ProxySet lpEquity;
    /// @dev The TimelockController that pays withdrawals out; not upgradeable. Zero in a registry
    ///      written before it existed.
    address withdrawalTimelock;
}

struct ProxySet {
    address proxy;
    address proxyAdmin;
}

library DeploymentRegistry {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    string private constant ROOT = "deployment";

    /// @notice The eight upgradeable contracts, in deploy order. Every name is also its artifact.
    function names() internal pure returns (string[8] memory) {
        return [
            "MarketRegistry",
            "PositionManager",
            "AccountManager",
            "Margin",
            "TradeExecutor",
            "LiquidationExecutor",
            "AccountExecutor",
            "LPEquity"
        ];
    }

    function pathFor(string memory name) internal pure returns (string memory) {
        return string.concat("deployments/", name, ".json");
    }

    function exists(string memory name) internal view returns (bool) {
        return vm.exists(pathFor(name));
    }

    function write(Deployment memory d) internal {
        string memory contracts = "contracts";
        vm.serializeString(contracts, "AccountManager", proxySet("AccountManager", d.accountManager));
        vm.serializeString(contracts, "MarketRegistry", proxySet("MarketRegistry", d.marketRegistry));
        vm.serializeString(contracts, "PositionManager", proxySet("PositionManager", d.positionManager));
        vm.serializeString(contracts, "Margin", proxySet("Margin", d.margin));
        vm.serializeString(contracts, "TradeExecutor", proxySet("TradeExecutor", d.tradeExecutor));
        vm.serializeString(contracts, "LiquidationExecutor", proxySet("LiquidationExecutor", d.liquidationExecutor));
        vm.serializeString(contracts, "AccountExecutor", proxySet("AccountExecutor", d.accountExecutor));
        string memory contractsJson = vm.serializeString(contracts, "LPEquity", proxySet("LPEquity", d.lpEquity));

        vm.serializeString(ROOT, "name", d.name);
        vm.serializeUint(ROOT, "chainId", d.chainId);
        vm.serializeUint(ROOT, "deployedAt", d.deployedAt);
        vm.serializeUint(ROOT, "startBlock", d.startBlock);
        vm.serializeString(ROOT, "note", d.note);
        vm.serializeAddress(ROOT, "deployer", d.deployer);
        vm.serializeAddress(ROOT, "admin", d.admin);
        vm.serializeAddress(ROOT, "collateralToken", d.collateralToken);
        vm.serializeBool(ROOT, "collateralTokenIsMock", d.collateralTokenIsMock);
        vm.serializeAddress(ROOT, "withdrawalTimelock", d.withdrawalTimelock);
        string memory json = vm.serializeString(ROOT, "contracts", contractsJson);
        vm.createDir("deployments", true);
        vm.writeJson(json, pathFor(d.name));
    }

    function read(string memory name) internal view returns (Deployment memory d) {
        string memory json = vm.readFile(pathFor(name));
        d.name = vm.parseJsonString(json, ".name");
        d.chainId = vm.parseJsonUint(json, ".chainId");
        d.deployedAt = vm.parseJsonUint(json, ".deployedAt");
        d.startBlock = vm.parseJsonUint(json, ".startBlock");
        d.note = vm.keyExistsJson(json, ".note") ? vm.parseJsonString(json, ".note") : "";
        d.deployer = vm.parseJsonAddress(json, ".deployer");
        d.admin = vm.parseJsonAddress(json, ".admin");
        d.collateralToken = vm.parseJsonAddress(json, ".collateralToken");
        d.collateralTokenIsMock = vm.parseJsonBool(json, ".collateralTokenIsMock");
        d.accountManager = readProxySet(json, "AccountManager");
        d.marketRegistry = readProxySet(json, "MarketRegistry");
        d.positionManager = readProxySet(json, "PositionManager");
        d.margin = readProxySet(json, "Margin");
        d.tradeExecutor = readProxySet(json, "TradeExecutor");
        d.liquidationExecutor = readProxySet(json, "LiquidationExecutor");
        d.accountExecutor = readProxySet(json, "AccountExecutor");
        if (vm.keyExistsJson(json, ".contracts.LPEquity")) d.lpEquity = readProxySet(json, "LPEquity");
        if (vm.keyExistsJson(json, ".withdrawalTimelock")) {
            d.withdrawalTimelock = vm.parseJsonAddress(json, ".withdrawalTimelock");
        }
    }

    /// @notice Proxy set of a contract by name, for scripts that take CONTRACT=<Name>.
    function setOf(Deployment memory d, string memory name) internal pure returns (ProxySet memory) {
        bytes32 h = keccak256(bytes(name));
        if (h == keccak256("AccountManager")) return d.accountManager;
        if (h == keccak256("MarketRegistry")) return d.marketRegistry;
        if (h == keccak256("PositionManager")) return d.positionManager;
        if (h == keccak256("Margin")) return d.margin;
        if (h == keccak256("TradeExecutor")) return d.tradeExecutor;
        if (h == keccak256("LiquidationExecutor")) return d.liquidationExecutor;
        if (h == keccak256("AccountExecutor")) return d.accountExecutor;
        if (h == keccak256("LPEquity")) return d.lpEquity;
        revert(string.concat("DeploymentRegistry: unknown contract ", name));
    }

    function proxySet(string memory key, ProxySet memory p) private returns (string memory) {
        string memory obj = string.concat("proxySet.", key);
        vm.serializeAddress(obj, "proxy", p.proxy);
        return vm.serializeAddress(obj, "proxyAdmin", p.proxyAdmin);
    }

    function readProxySet(string memory json, string memory key) private pure returns (ProxySet memory p) {
        string memory k = string.concat(".contracts.", key);
        p.proxy = vm.parseJsonAddress(json, string.concat(k, ".proxy"));
        p.proxyAdmin = vm.parseJsonAddress(json, string.concat(k, ".proxyAdmin"));
    }
}
