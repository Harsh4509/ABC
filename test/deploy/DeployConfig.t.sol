// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {DeployConfig, DeployConfigLib, MarketEntry} from "script/lib/DeployConfig.sol";
import {
    MAX_BORROW_RATE,
    MAX_DIV_PER_UNIT,
    MAX_FUNDING_MARKUP,
    MAX_FUNDING_RATE,
    MAX_ROLL_PER_UNIT
} from "src/interfaces/IMarketRegistry.sol";
import {MarginRiskLib} from "src/libraries/MarginRiskLib.sol";

contract DeployConfigTest is Test {
    function test_loadsAnvilConfig() public view {
        DeployConfig memory c = DeployConfigLib.load("anvil");
        assertEq(c.chainId, 31_337);
        assertEq(c.roles.lp, 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC);
        assertEq(c.roles.keepers.length, 0);
        assertEq(c.roles.halters.length, 0);
        assertEq(c.roles.approvers.length, 0);
        assertEq(c.roles.rejecters.length, 0);
        assertEq(c.params.withdrawalDelay, 10 minutes);
        assertEq(c.params.maxBundleAge, 5 minutes);
        assertEq(c.params.cancelDelay, 1 minutes);
        assertEq(c.params.maxMarketsPerAccount, 32);
        assertEq(c.params.lpEquityWindow, 30 seconds);
        assertEq(c.params.lpEquityMaxAge, 5 minutes);
        assertEq(c.markets.length, 29);
        assertEq(c.markets[0].symbol, "BTC/USD");
        assertEq(c.markets[0].imrFraction, 0.024e18);
        assertEq(c.markets[0].mmrFactor, 0.5e18);
        assertEq(c.markets[0].bmrFactor, 0.175e18);
        assertEq(c.markets[0].maxOINotionalLong, 10_000_000e18);
        assertEq(c.markets[0].maxFundingRate, 0.01e18);
        assertEq(c.markets[0].maxFundingMarkup, 0.001e18);
        assertEq(c.markets[0].maxBorrowRate, 0.01e18);
        assertEq(c.markets[0].maxRollPerUnit, 0.01e18);
        assertEq(c.markets[0].maxDivPerUnit, 0.05e18);
        assertEq(c.markets[0].stepSize, 0.00001e18);
        assertEq(c.markets[0].minSize, 0.0001e18);
        assertEq(c.markets[6].symbol, "EUR/USD");
        assertEq(c.markets[6].stepSize, 1e18);
        assertEq(c.markets[6].minSize, 10e18);
    }

    /// @dev Every shipped config must parse and satisfy the registry's own bounds, so a bad edit
    ///      fails here instead of mid-broadcast.
    function test_allConfigsParseAndSatisfyRegistryBounds() public {
        string[3] memory names = ["anvil", "sepolia", "sepolia-staging"];
        uint256[3] memory chains = [uint256(31_337), 421_614, 421_614];
        for (uint256 i; i < names.length; ++i) {
            vm.chainId(chains[i]);
            DeployConfig memory c = DeployConfigLib.loadUnchecked(string.concat("script/config/", names[i], ".json"));
            assertEq(c.chainId, chains[i], names[i]);
            assertEq(c.name, names[i], "name matches the file");
            assertGe(c.params.withdrawalDelay, 1 minutes, "rejecters get a window");
            assertLe(c.params.withdrawalDelay, 7 days, "payouts do not stall");
            assertGe(c.markets.length, 20, "at least 20 markets");
            assertLe(c.params.cancelDelay, 1 hours, "within TradeExecutor.MAX_CANCEL_DELAY");
            assertGt(c.params.cancelDelay, 0, "a canceled lane still lets in-flight fills land");
            assertGt(c.params.maxMarketsPerAccount, 0, names[i]);
            assertGt(c.params.lpEquityWindow, 0, names[i]);
            assertGe(c.params.lpEquityMaxAge, c.params.lpEquityWindow, "a round can be fresh enough to use");
            for (uint256 j; j < c.markets.length; ++j) {
                MarketEntry memory m = c.markets[j];
                assertGt(m.stepSize, 0, m.symbol);
                assertGt(m.minSize, 0, m.symbol);
                assertEq(m.minSize % m.stepSize, 0, m.symbol);
                assertTrue(MarginRiskLib.isValid(m.imrFraction, m.mmrFactor, m.bmrFactor), m.symbol);
                assertLe(m.liqPenaltyRate, 0.05e18, m.symbol);
                assertLe(m.maxCommission, 0.01e18, m.symbol);
                assertLe(m.maxCommission, MarginRiskLib.derive(m.imrFraction, m.mmrFactor), m.symbol);
                assertLe(m.maxFundingRate, MAX_FUNDING_RATE, m.symbol);
                assertLe(m.maxFundingMarkup, MAX_FUNDING_MARKUP, m.symbol);
                assertLe(m.maxBorrowRate, MAX_BORROW_RATE, m.symbol);
                assertLe(m.maxRollPerUnit, MAX_ROLL_PER_UNIT, m.symbol);
                assertLe(m.maxDivPerUnit, MAX_DIV_PER_UNIT, m.symbol);
            }
        }
    }

    /// @dev sepolia-staging shares nothing with sepolia but the chain: no role holder, LP, owner
    ///      or minter in common, so internal testing never moves state partners see.
    function test_validate_whenRiskParamsOutOfBounds_shouldRevertNamingTheMarket() public {
        DeployConfig memory c = DeployConfigLib.loadUnchecked("script/config/anvil.json");
        vm.chainId(c.chainId);
        this.validate(c); // shipped config passes

        c.markets[1].mmrFactor = 0.09e18; // below the 0.1 floor
        vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.InvalidRiskParams.selector, c.markets[1].symbol));
        this.validate(c);
    }

    function test_validate_whenMinSizeIsOffStep_shouldRevertNamingTheMarket() public {
        DeployConfig memory c = DeployConfigLib.loadUnchecked("script/config/anvil.json");
        vm.chainId(c.chainId);
        c.markets[2].minSize = c.markets[2].stepSize * 3 / 2;
        vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.InvalidSizeRules.selector, c.markets[2].symbol));
        this.validate(c);
    }

    function test_parseDecimal_readsExactWadValues() public pure {
        assertEq(DeployConfigLib.parseDecimal("k", "0.00001"), 1e13);
        assertEq(DeployConfigLib.parseDecimal("k", "1"), 1e18);
        assertEq(DeployConfigLib.parseDecimal("k", "12.5"), 12.5e18);
        assertEq(DeployConfigLib.parseDecimal("k", "0"), 0);
        assertEq(DeployConfigLib.parseDecimal("k", ".5"), 0.5e18);
        assertEq(DeployConfigLib.parseDecimal("k", "0.000000000000000001"), 1);
    }

    function test_parseDecimal_rejectsMalformedValues() public {
        string[6] memory bad = ["", ".", "1.2.3", "-1", "1e5", "0.0000000000000000001"];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.NotDecimal.selector, "k", bad[i]));
            this.parseDecimal("k", bad[i]);
        }
        vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.NotDecimal.selector, "k", "79228162515"));
        this.parseDecimal("k", "79228162515"); // above uint96 on the 1e18 scale
    }

    function parseDecimal(string memory key, string memory value) external pure returns (uint256) {
        return DeployConfigLib.parseDecimal(key, value);
    }

    function test_validate_whenNamedRolesShareAnAddress_shouldRevert() public {
        DeployConfig memory c = DeployConfigLib.loadUnchecked("script/config/anvil.json");
        vm.chainId(c.chainId);
        address key = makeAddr("key");

        // zero roles are the owner's on purpose
        c.owner = key;
        this.validate(c);

        c.roles.operator = key;
        vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.SharedRole.selector, key));
        this.validate(c);

        c.roles.operator = makeAddr("operator");
        c.roles.riskAdmin = makeAddr("operator");
        vm.expectRevert(abi.encodeWithSelector(DeployConfigLib.SharedRole.selector, c.roles.operator));
        this.validate(c);

        c.roles.riskAdmin = makeAddr("riskAdmin");
        c.roles.securityAdmin = makeAddr("securityAdmin");
        this.validate(c);
    }

    function validate(DeployConfig memory c) external view {
        DeployConfigLib.validate(c);
    }

    function test_stagingSharesNoAccountWithSepolia() public view {
        DeployConfig memory a = DeployConfigLib.loadUnchecked("script/config/sepolia.json");
        DeployConfig memory b = DeployConfigLib.loadUnchecked("script/config/sepolia-staging.json");
        address[] memory sepolia = accounts(a);
        address[] memory staging = accounts(b);
        for (uint256 i; i < sepolia.length; ++i) {
            for (uint256 j; j < staging.length; ++j) {
                if (sepolia[i] != address(0)) assertTrue(sepolia[i] != staging[j], "shared account");
            }
        }
        assertEq(a.collateralToken, address(0), "sepolia mock USDC is deployed by the script");
        assertEq(b.collateralToken, address(0), "staging gets its own mock USDC");
    }

    function accounts(DeployConfig memory c) internal pure returns (address[] memory out) {
        uint256 k = c.roles.keepers.length;
        uint256 h = c.roles.halters.length;
        uint256 a = c.roles.approvers.length;
        uint256 r = c.roles.rejecters.length;
        out = new address[](8 + k + h + a + r);
        out[0] = c.admin;
        out[1] = c.owner;
        out[2] = c.roles.securityAdmin;
        out[3] = c.roles.riskAdmin;
        out[4] = c.roles.operator;
        out[5] = c.roles.lp;
        out[6] = c.roles.pricingSigner;
        out[7] = c.roles.minter;
        for (uint256 i; i < k; ++i) {
            out[8 + i] = c.roles.keepers[i];
        }
        for (uint256 i; i < h; ++i) {
            out[8 + k + i] = c.roles.halters[i];
        }
        for (uint256 i; i < a; ++i) {
            out[8 + k + h + i] = c.roles.approvers[i];
        }
        for (uint256 i; i < r; ++i) {
            out[8 + k + h + a + i] = c.roles.rejecters[i];
        }
    }
}
