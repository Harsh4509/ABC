// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";

import {AccountManager} from "src/AccountManager.sol";
import {AccountIntent, AccountOpKind} from "src/interfaces/IAccountExecutor.sol";
import {MarginMode} from "src/interfaces/IAccountManager.sol";
import {FundingIntent, OrderType, RealizeIntent, TimeInForce, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {AccountIntentLib} from "src/libraries/AccountIntentLib.sol";
import {IntentLib} from "src/libraries/IntentLib.sol";

import {Deploy} from "script/Deploy.s.sol";
import {SmokeTrade} from "script/SmokeTrade.s.sol";
import {CircleUsdcLib} from "script/lib/CircleUsdc.sol";
import {DeployConfig, DeployConfigLib} from "script/lib/DeployConfig.sol";
import {Deployment} from "script/lib/DeploymentRegistry.sol";
import {IntentSigning} from "script/lib/IntentSigning.sol";

/// @dev TradeIntent with its enums as uint8, for fuzzing.
struct RawTradeIntent {
    address signer;
    bytes32 account;
    uint16 marketId;
    uint64 version;
    uint128 sAtCreation;
    int256 sizeDelta;
    bool reduceOnly;
    bool allowPartial;
    uint8 orderType;
    uint192 triggerPrice;
    uint192 priceBound;
    uint64 notBefore;
    uint64 validUntil;
    uint8 timeInForce;
    uint64 maxCommissionRate;
    uint256 reserved;
    bytes32 reservedData;
    uint256 nonce;
}

/// @dev Exposes the calldata-only struct hashes of src/libraries.
contract IntentHashHarness {
    function hashAccountIntent(AccountIntent calldata o) external pure returns (bytes32) {
        return AccountIntentLib.hashIntent(o);
    }

    function hashTradeIntent(TradeIntent calldata o) external pure returns (bytes32) {
        return IntentLib.hashTrade(o);
    }

    function hashFundingIntent(FundingIntent calldata o) external pure returns (bytes32) {
        return IntentLib.hashFunding(o);
    }

    function hashRealizeIntent(RealizeIntent calldata o) external pure returns (bytes32) {
        return IntentLib.hashRealize(o);
    }
}

/// @notice The off-chain signing in script/lib/IntentSigning.sol has to track the on-chain intent
///         hashing, and SmokeTrade has to track the doors' rules. Neither is used by the protocol
///         tests, so a struct or nonce change can break them unnoticed until a testnet deploy.
contract IntentSigningTest is Test {
    IntentHashHarness internal harness = new IntentHashHarness();

    function testFuzz_accountIntentHashMatchesContracts(
        address signer,
        uint8 kind,
        uint8 mode,
        bytes32 account,
        uint256 amount,
        address delegate,
        bool allowed,
        uint64 delegateUntil,
        uint64 validUntil,
        uint256 nonce
    ) public view {
        AccountIntent memory o = AccountIntent({
            signer: signer,
            kind: AccountOpKind(bound(kind, 0, uint8(type(AccountOpKind).max))),
            mode: MarginMode(bound(mode, 0, uint8(type(MarginMode).max))),
            account: account,
            amount: amount,
            delegate: delegate,
            allowed: allowed,
            delegateUntil: delegateUntil,
            validUntil: validUntil,
            nonce: nonce
        });
        assertEq(IntentSigning.hashAccountIntent(o), harness.hashAccountIntent(o));
    }

    /// @dev Fuzzes a uint8 twin of TradeIntent: a fuzzed struct with enum fields can carry an
    ///      out-of-range enum, which fails ABI decoding before the test body runs.
    function testFuzz_tradeIntentHashMatchesContracts(RawTradeIntent memory r) public view {
        TradeIntent memory o = TradeIntent({
            signer: r.signer,
            account: r.account,
            marketId: r.marketId,
            version: r.version,
            sAtCreation: r.sAtCreation,
            sizeDelta: r.sizeDelta,
            reduceOnly: r.reduceOnly,
            allowPartial: r.allowPartial,
            orderType: OrderType(bound(r.orderType, 0, uint8(type(OrderType).max))),
            triggerPrice: r.triggerPrice,
            priceBound: r.priceBound,
            notBefore: r.notBefore,
            validUntil: r.validUntil,
            timeInForce: TimeInForce(bound(r.timeInForce, 0, uint8(type(TimeInForce).max))),
            maxCommissionRate: r.maxCommissionRate,
            reserved: r.reserved,
            reservedData: r.reservedData,
            nonce: r.nonce
        });
        assertEq(IntentSigning.hashTradeIntent(o), harness.hashTradeIntent(o));
    }

    function testFuzz_fundingIntentHashMatchesContracts(FundingIntent memory o) public view {
        assertEq(IntentSigning.hashFundingIntent(o), harness.hashFundingIntent(o));
    }

    function testFuzz_realizeIntentHashMatchesContracts(RealizeIntent memory o) public view {
        assertEq(IntentSigning.hashRealizeIntent(o), harness.hashRealizeIntent(o));
    }
}

/// @notice Runs script/SmokeTrade.s.sol end to end on an in-process deployment shaped like the
///         testnets: the operator owns the logic, signs prices, keeps and mints the mock USDC.
///         Needs FOUNDRY_PROFILE=deploy, like the other deploy tests, and skips otherwise.
contract SmokeTradeTest is Test {
    function test_smokeTradeRunsOnAFreshDeployment() public {
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("")))) != keccak256("deploy")) {
            vm.skip(true, "needs FOUNDRY_PROFILE=deploy");
            return;
        }
        (address operator, uint256 operatorPk) = makeAddrAndKey("operator");
        (, uint256 traderPk) = makeAddrAndKey("trader");

        DeployConfig memory cfg = DeployConfigLib.load("anvil");
        cfg.owner = operator;
        cfg.roles.pricingSigner = operator;
        cfg.roles.minter = operator;
        cfg.roles.keepers = new address[](1);
        cfg.roles.keepers[0] = operator;

        Deploy deployer = new Deploy();
        Deployment memory d = deployer.deploy(cfg, address(deployer));

        // seeded like a testnet LP, so it can pay the trader's profit on the close
        AccountManager am = AccountManager(d.accountManager.proxy);
        uint256 seed = 1_000_000e6;
        vm.prank(operator);
        CircleUsdcLib.mint(d.collateralToken, cfg.roles.lp, seed);
        vm.startPrank(cfg.roles.lp);
        IERC20(d.collateralToken).approve(address(am), seed);
        am.depositFromLP(seed);
        vm.stopPrank();

        // reverts on any failed step, and at the end if the position is still open
        new SmokeTrade().smoke(d, traderPk, operatorPk);
    }
}
