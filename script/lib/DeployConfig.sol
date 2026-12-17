// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

import {
    MAX_BORROW_RATE,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_ROLL_PER_UNIT
} from "src/interfaces/IMarketRegistry.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

/// @notice One market to list. All fractions are already converted to the on-chain 1e18 scale;
///         the JSON expresses them in parts per million (1e6 = 100%) for readability.
struct MarketEntry {
    string symbol;
    string class;
    uint64 imrFraction;
    /// @dev MMR as a share of IMR.
    uint64 mmrFactor;
    /// @dev BMR as a share of IMR.
    uint64 bmrFactor;
    uint64 liqPenaltyRate;
    /// @dev Highest commission rate a trade in the market may be charged; at most its MMR.
    uint64 maxCommission;
    /// @dev Size increment, 1e18 = one base unit; 0 = no step. The JSON gives it as a decimal string.
    uint96 stepSize;
    /// @dev Smallest position a trade may leave open, a multiple of stepSize; 0 = no minimum.
    uint96 minSize;
    uint128 maxOINotionalLong;
    uint128 maxOINotionalShort;
    /// @dev Accrual caps, each a fraction of the mark per push.
    uint64 maxFundingRate;
    uint64 maxFundingMarkup;
    uint64 maxBorrowRate;
    uint64 maxRollPerUnit;
    uint64 maxDivPerUnit;
}

/// @notice Role holders after the deploy. A zero address means "the deployer keeps this role",
///         except for the three named roles, where zero means the owner holds it. Both are the
///         testnet setting.
struct Roles {
    /// @dev Lifts halts, edits halters, corrects accruals, sets LP equity freshness. Zero = owner.
    address securityAdmin;
    /// @dev Lists markets and sets market and risk configuration. Zero = owner.
    address riskAdmin;
    /// @dev Pushes accruals, pauses markets, sets risk params before closes. Zero = owner.
    address operator;
    address lp;
    address pricingSigner;
    address[] keepers;
    /// @dev Addresses that may halt a door, next to the three named roles, which always may.
    address[] halters;
    /// @dev Proposers on the withdrawal timelock, meant to be the approvers' Safe. Empty = the deployer.
    address[] approvers;
    /// @dev Cancellers on the withdrawal timelock, each able to block a payout on its own.
    ///      Empty = the deployer.
    address[] rejecters;
    /// @dev Extra minter on the mock USDC (testnets), next to the deployer. Zero = none.
    address minter;
}

struct Params {
    uint64 maxBundleAge;
    uint64 cancelDelay;
    uint8 maxMarketsPerAccount;
    /// @dev Seconds the withdrawal timelock holds a payout before it may run.
    uint256 withdrawalDelay;
    /// @dev LPEquity: the widest spread of bundle timestamps inside one round, seconds.
    uint64 lpEquityWindow;
    /// @dev LPEquity: the oldest a complete round may be when the LP withdraws, seconds.
    uint64 lpEquityMaxAge;
}

struct DeployConfig {
    string name;
    uint256 chainId;
    /// @dev Final owner of every ProxyAdmin, so the only address that can upgrade. Zero = deployer.
    address admin;
    /// @dev Final owner of the eight logic contracts (wiring, keepers, signers, role setters).
    ///      Zero = same as admin.
    address owner;
    /// @dev Existing collateral token. Zero = deploy the Circle FiatToken mock (testnets only).
    address collateralToken;
    Roles roles;
    Params params;
    MarketEntry[] markets;
}

/// @title  DeployConfigLib
/// @notice Loads script/config/<deployment>.json into a DeployConfig. Every field is read by explicit
///         key so the JSON can be written in any order and with comments-as-keys; struct decoding
///         via abi would require alphabetical keys and silently misalign on a typo.
library DeployConfigLib {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant PPM = 1e6;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PPM_TO_WAD = WAD / PPM;

    error NameMismatch(string configured, string file);
    error ChainMismatch(uint256 configured, uint256 actual);
    error MissingLP();
    error MissingMarkets();
    error InvalidRiskParams(string symbol);
    error InvalidSizeRules(string symbol);
    error NotDecimal(string key, string value);
    error CapAboveCeiling(string symbol);
    error NotPpm(string key, uint256 value);
    error SharedRole(address account);

    /// @notice The deployment every script acts on, from $DEPLOYMENT (e.g. sepolia). The wrappers set it.
    function deploymentName() internal view returns (string memory) {
        return vm.envString("DEPLOYMENT");
    }

    function pathFor(string memory name) internal pure returns (string memory) {
        return string.concat("script/config/", name, ".json");
    }

    /// @notice Loads and validates the config of deployment `name`.
    function load(string memory name) internal view returns (DeployConfig memory c) {
        c = loadUnchecked(pathFor(name));
        if (keccak256(bytes(c.name)) != keccak256(bytes(name))) revert NameMismatch(c.name, name);
        validate(c);
    }

    /// @notice Parses without the chain / LP checks, for tests that lint every shipped config.
    function loadUnchecked(string memory path) internal view returns (DeployConfig memory c) {
        string memory json = vm.readFile(path);

        c.name = vm.parseJsonString(json, ".name");
        c.chainId = vm.parseJsonUint(json, ".chainId");
        c.admin = vm.parseJsonAddress(json, ".admin");
        c.owner = vm.parseJsonAddress(json, ".owner");
        c.collateralToken = vm.parseJsonAddress(json, ".collateralToken");

        c.roles.securityAdmin = vm.parseJsonAddress(json, ".roles.securityAdmin");
        c.roles.riskAdmin = vm.parseJsonAddress(json, ".roles.riskAdmin");
        c.roles.operator = vm.parseJsonAddress(json, ".roles.operator");
        c.roles.lp = vm.parseJsonAddress(json, ".roles.lp");
        c.roles.pricingSigner = vm.parseJsonAddress(json, ".roles.pricingSigner");
        c.roles.keepers = vm.parseJsonAddressArray(json, ".roles.keepers");
        c.roles.halters = vm.parseJsonAddressArray(json, ".roles.halters");
        c.roles.approvers = vm.parseJsonAddressArray(json, ".roles.approvers");
        c.roles.rejecters = vm.parseJsonAddressArray(json, ".roles.rejecters");
        c.roles.minter = vm.parseJsonAddress(json, ".roles.minter");

        c.params.maxBundleAge = uint64(vm.parseJsonUint(json, ".params.maxBundleAge"));
        c.params.cancelDelay = uint64(vm.parseJsonUint(json, ".params.cancelDelay"));
        c.params.maxMarketsPerAccount = uint8(vm.parseJsonUint(json, ".params.maxMarketsPerAccount"));
        c.params.withdrawalDelay = vm.parseJsonUint(json, ".params.withdrawalDelay");
        c.params.lpEquityWindow = uint64(vm.parseJsonUint(json, ".params.lpEquityWindow"));
        c.params.lpEquityMaxAge = uint64(vm.parseJsonUint(json, ".params.lpEquityMaxAge"));

        uint256 marketCount = arrayLength(json, ".markets", ".symbol");
        c.markets = new MarketEntry[](marketCount);
        for (uint256 i; i < marketCount; ++i) {
            string memory k = string.concat(".markets[", vm.toString(i), "]");
            MarketEntry memory m = c.markets[i];
            m.symbol = vm.parseJsonString(json, string.concat(k, ".symbol"));
            m.class = vm.parseJsonString(json, string.concat(k, ".class"));
            m.imrFraction = uint64(ppmToWad(json, string.concat(k, ".imrPpm")));
            m.mmrFactor = uint64(ppmToWad(json, string.concat(k, ".mmrFactorPpm")));
            m.bmrFactor = uint64(ppmToWad(json, string.concat(k, ".bmrFactorPpm")));
            m.liqPenaltyRate = uint64(ppmToWad(json, string.concat(k, ".liqPenaltyPpm")));
            m.maxCommission = uint64(ppmToWad(json, string.concat(k, ".maxCommissionPpm")));
            m.stepSize = uint96(decimalToWad(json, string.concat(k, ".stepSize")));
            m.minSize = uint96(decimalToWad(json, string.concat(k, ".minSize")));
            m.maxOINotionalLong = uint128(vm.parseJsonUint(json, string.concat(k, ".oiCapLongUsd")) * WAD);
            m.maxOINotionalShort = uint128(vm.parseJsonUint(json, string.concat(k, ".oiCapShortUsd")) * WAD);
            m.maxFundingRate = uint64(ppmToWad(json, string.concat(k, ".maxFundingRatePpm")));
            m.maxFundingMarkup = uint64(ppmToWad(json, string.concat(k, ".maxFundingMarkupPpm")));
            m.maxBorrowRate = uint64(ppmToWad(json, string.concat(k, ".maxBorrowRatePpm")));
            m.maxRollPerUnit = uint64(ppmToWad(json, string.concat(k, ".maxRollPpm")));
            m.maxDivPerUnit = uint64(ppmToWad(json, string.concat(k, ".maxDividendPpm")));
        }
    }

    function validate(DeployConfig memory c) internal view {
        if (c.chainId != block.chainid) revert ChainMismatch(c.chainId, block.chainid);
        if (c.roles.lp == address(0)) revert MissingLP();
        if (c.markets.length == 0) revert MissingMarkets();
        validateRoles(c);
        for (uint256 i; i < c.markets.length; ++i) {
            validateRiskParams(c.markets[i]);
        }
    }

    /// @dev The named roles that are configured differ from each other and from the owner, so a
    ///      production config cannot put two roles on one key by accident. A zero role is the
    ///      owner's on purpose, the testnet setting.
    function validateRoles(DeployConfig memory c) internal pure {
        address[4] memory held = [c.owner, c.roles.securityAdmin, c.roles.riskAdmin, c.roles.operator];
        for (uint256 i = 1; i < held.length; ++i) {
            if (held[i] == address(0)) continue;
            for (uint256 j; j < i; ++j) {
                if (held[i] == held[j]) revert SharedRole(held[i]);
            }
        }
    }

    /// @dev Mirrors MarketRegistry's listing checks so a bad config fails before the first
    ///      transaction instead of reverting halfway through a broadcast.
    function validateRiskParams(MarketEntry memory m) internal pure {
        if (!MarginRiskLib.isValid(m.imrFraction, m.mmrFactor, m.bmrFactor)) revert InvalidRiskParams(m.symbol);
        if (m.stepSize != 0 && m.minSize % m.stepSize != 0) revert InvalidSizeRules(m.symbol);
        if (
            m.maxFundingRate > MAX_FUNDING_RATE || m.maxFundingMarkup > MAX_FUNDING_MARKUP
                || m.maxBorrowRate > MAX_BORROW_RATE || m.maxRollPerUnit > MAX_ROLL_PER_UNIT
                || m.maxDivPerUnit > MAX_DIV_PER_UNIT
        ) revert CapAboveCeiling(m.symbol);
    }

    /// @dev Number of objects in a JSON array, found by probing `<array>[i]<probeKey>` until it is absent.
    ///      Foundry's wildcard paths collapse single matches to a scalar, so counting through them is unreliable.
    function arrayLength(string memory json, string memory arrayKey, string memory probeKey)
        private
        view
        returns (uint256 n)
    {
        while (vm.keyExistsJson(json, string.concat(arrayKey, "[", vm.toString(n), "]", probeKey))) ++n;
    }

    /// @dev Parts per million (1e6 = 100%) to wad (1e18 = 100%). Rejects values above 100%.
    function ppmToWad(string memory json, string memory key) private pure returns (uint256) {
        uint256 ppm = vm.parseJsonUint(json, key);
        if (ppm > PPM) revert NotPpm(key, ppm);
        return ppm * PPM_TO_WAD;
    }

    /// @dev The decimal string at `key`, such as "0.0001", on the 1e18 scale.
    function decimalToWad(string memory json, string memory key) private pure returns (uint256) {
        return parseDecimal(key, vm.parseJsonString(json, key));
    }

    /// @dev A decimal string such as "0.0001" to the 1e18 scale, exactly. Digits with at most one
    ///      point, at most 18 fractional digits, and a result that fits a uint96, the registry's
    ///      size type. `key` only names the value in the revert.
    function parseDecimal(string memory key, string memory value) internal pure returns (uint256 wad) {
        bytes memory b = bytes(value);
        uint256 fracDigits;
        bool dot;
        bool digits;
        for (uint256 i; i < b.length; ++i) {
            bytes1 ch = b[i];
            if (ch == ".") {
                if (dot) revert NotDecimal(key, value);
                dot = true;
                continue;
            }
            if (ch < "0" || ch > "9") revert NotDecimal(key, value);
            digits = true;
            if (dot && ++fracDigits > 18) revert NotDecimal(key, value);
            wad = wad * 10 + uint8(ch) - uint8(bytes1("0"));
        }
        if (!digits) revert NotDecimal(key, value);
        wad *= 10 ** (18 - fracDigits);
        if (wad > type(uint96).max) revert NotDecimal(key, value);
    }

    /// @dev Zero in config means the deployer holds the role.
    function orDeployer(address configured, address deployer) internal pure returns (address) {
        return configured == address(0) ? deployer : configured;
    }
}
