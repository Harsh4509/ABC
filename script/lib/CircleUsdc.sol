// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";

/// @dev The subset of Circle's FiatTokenV2_2 and FiatTokenProxy (AdminUpgradeabilityProxy) the
///      scripts touch. Compiled separately under the `usdc` profile from vendor/usdc (solc 0.6.12),
///      so only the ABI is referenced here.
interface IFiatToken {
    function initialize(
        string memory tokenName,
        string memory tokenSymbol,
        string memory tokenCurrency,
        uint8 tokenDecimals,
        address newMasterMinter,
        address newPauser,
        address newBlacklister,
        address newOwner
    ) external;
    function initializeV2(string calldata newName) external;
    function initializeV2_1(address lostAndFound) external;
    function initializeV2_2(address[] calldata accountsToBlacklist, string calldata newSymbol) external;
    function configureMinter(address minter, uint256 minterAllowedAmount) external returns (bool);
    function mint(address to, uint256 amount) external returns (bool);
    function masterMinter() external view returns (address);
}

interface IFiatTokenProxy {
    function changeAdmin(address newAdmin) external;
}

/// @title  CircleUsdcLib
/// @notice Deploys a byte-identical copy of Arbitrum One USDC (FiatTokenV2_2 behind FiatTokenProxy)
///         for testnets and local chains, initialised the way Circle initialises mainnet, with
///         `controller` as master minter, pauser, blacklister, owner and sole minter.
///
///         Circle's proxy is admin-transparent: its admin cannot call token functions. The deployer
///         creates the proxy (becoming admin) and must therefore move the admin elsewhere before
///         initialising through it. The mock is never upgraded, so the admin goes to `proxyAdmin`,
///         which the caller picks (the system admin on a rehearsal, a dead address on testnet).
library CircleUsdcLib {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    string internal constant IMPL_ARTIFACT = "out-usdc/FiatTokenV2_2.sol/FiatTokenV2_2.json";
    string internal constant PROXY_ARTIFACT = "out-usdc/FiatTokenProxy.sol/FiatTokenProxy.json";
    string internal constant LIB_ARTIFACT = "out-usdc/SignatureChecker.sol/SignatureChecker.json";
    /// @dev solc link placeholder: first 17 bytes of keccak256("contracts/util/SignatureChecker.sol:SignatureChecker"),
    ///      stable as long as vendor/usdc is built as its own project root.
    string internal constant LIB_PLACEHOLDER = "__$715109b5d747ea58b675c6ea3f0dba8c60$__";

    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    error CreateFailed();

    function deployMock(address controller, address proxyAdmin) internal returns (address token) {
        require(proxyAdmin != controller, "CircleUsdcLib: proxy admin cannot be the controller");

        // FiatTokenV2_2 calls the SignatureChecker library externally, so it is deployed and linked first.
        address sigChecker = create(vm.getCode(LIB_ARTIFACT), "");
        address impl = create(linkedImplementationCode(sigChecker), "");
        // Circle locks the bare implementation so nobody can initialise it later.
        IFiatToken(impl).initialize("", "", "", 0, DEAD, DEAD, DEAD, DEAD);
        IFiatToken(impl).initializeV2("");
        IFiatToken(impl).initializeV2_1(DEAD);
        IFiatToken(impl).initializeV2_2(new address[](0), "");

        token = create(vm.getCode(PROXY_ARTIFACT), abi.encode(impl));
        IFiatTokenProxy(token).changeAdmin(proxyAdmin);

        IFiatToken(token).initialize("USD Coin", "USDC", "USD", 6, controller, controller, controller, controller);
        IFiatToken(token).initializeV2("USD Coin");
        IFiatToken(token).initializeV2_1(controller);
        IFiatToken(token).initializeV2_2(new address[](0), "USDC");
        IFiatToken(token).configureMinter(controller, type(uint256).max);
    }

    /// @dev Mint from a configured minter (the controller).
    function mint(address token, address to, uint256 amount) internal {
        IFiatToken(token).mint(to, amount);
    }

    /// @dev vm.getCode refuses unlinked artifacts, so the placeholder is substituted by hand.
    function linkedImplementationCode(address sigChecker) private view returns (bytes memory) {
        string memory hex_ = vm.parseJsonString(vm.readFile(IMPL_ARTIFACT), ".bytecode.object");
        string memory addr = vm.toString(sigChecker);
        bytes memory raw = bytes(addr);
        bytes memory noPrefix = new bytes(40);
        for (uint256 i; i < 40; ++i) {
            noPrefix[i] = raw[i + 2];
        }
        return vm.parseBytes(vm.replace(hex_, LIB_PLACEHOLDER, string(noPrefix)));
    }

    function create(bytes memory creationCode, bytes memory constructorArgs) private returns (address deployed) {
        bytes memory initCode = bytes.concat(creationCode, constructorArgs);
        assembly ("memory-safe") {
            deployed := create(0, add(initCode, 0x20), mload(initCode))
        }
        if (deployed == address(0)) revert CreateFailed();
    }
}
