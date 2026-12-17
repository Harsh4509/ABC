// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {LiquidationExecutor} from "src/LiquidationExecutor.sol";
import {Margin} from "src/Margin.sol";
import {TradeExecutor} from "src/TradeExecutor.sol";
import {IKeeperBase} from "src/interfaces/IKeeperBase.sol";
import {IMargin, MarketQuote} from "src/interfaces/IMargin.sol";
import {IPricingBase, PriceBundle} from "src/interfaces/IPricingBase.sol";
import {IRoleBase} from "src/interfaces/IRoleBase.sol";

import {MarginTestBase} from "../../base/MarginTestBase.sol";
import {Reduction} from "../../helpers/BundleLib.sol";

/// @notice Input verification: keeper allowlist, EIP-712 bundle signature (incl. domain
///         separation), freshness window, and the admin surface.
contract ExecutorsAuthTest is MarginTestBase {
    using SafeCast for int256;
    using SafeCast for uint256;

    MarketQuote[] internal ps;
    Reduction[] internal plan;

    function setUp() public override {
        super.setUp();
        // liquidatable §2.3 fixture so calls that clear verification hit deeper gates / succeed
        fund(sub, 2000e6);
        setPos(sub, BTC, 1e18, 60_000e18);
        setPos(sub, ETH, 10e18, 3000e18);
        ps.push(pxE(BTC, 58_900e18, 58_870e18));
        ps.push(px(ETH, 2990e18));
        plan.push(red(BTC, -0.6e18));
    }

    function test_RevertWhen_NotKeeper() public {
        PriceBundle memory b = bundle(ps);
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.liquidate(sub, planned(b, plan), _noCommission());
    }

    function test_RevertWhen_NotKeeper_Backstop() public {
        PriceBundle memory b = bundle(ps);
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.backstopLiquidate(sub, b);
    }

    function test_RevertWhen_WrongSigner() public {
        PriceBundle memory b = signedBundleAs(ps, vm.getBlockTimestamp().toUint64(), 0xBAD, address(mr), block.chainid);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_PriceTamperedAfterSigning() public {
        PriceBundle memory b = bundle(ps);
        b.quotes[0].mark = 59_000e18;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_TimestampTamperedAfterSigning() public {
        PriceBundle memory b = bundle(ps);
        b.timestamp -= 1;
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_MalformedSignature() public {
        PriceBundle memory b = bundle(ps);
        b.sig = hex"deadbeef";
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_SignedForOtherChain() public {
        PriceBundle memory b =
            signedBundleAs(ps, vm.getBlockTimestamp().toUint64(), SIGNER_PK, address(mr), block.chainid + 1);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_SignedForOtherContract() public {
        PriceBundle memory b =
            signedBundleAs(ps, vm.getBlockTimestamp().toUint64(), SIGNER_PK, address(0xD00D), block.chainid);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, b);
    }

    function test_RevertWhen_StaleBundle() public {
        PriceBundle memory b = signedBundle(ps, vm.getBlockTimestamp().toUint64() - MAX_BUNDLE_AGE - 1);
        vm.expectRevert(abi.encodeWithSelector(IPricingBase.StaleBundle.selector, uint64(MAX_BUNDLE_AGE + 1)));
        liq(sub, plan, b);
    }

    function test_AgeExactlyMaxAge_Valid() public {
        PriceBundle memory b = signedBundle(ps, vm.getBlockTimestamp().toUint64() - MAX_BUNDLE_AGE);
        liq(sub, plan, b); // succeeds — boundary is inclusive
    }

    function test_RevertWhen_FutureTimestamp() public {
        PriceBundle memory b = signedBundle(ps, vm.getBlockTimestamp().toUint64() + 10);
        vm.expectRevert(
            abi.encodeWithSelector(IPricingBase.FutureBundle.selector, vm.getBlockTimestamp().toUint64() + 10)
        );
        liq(sub, plan, b);
    }

    // ── halt: the door refuses every keeper call until the security admin lifts it ──
    function test_Halt_ByHalter_BlocksKeeperCalls() public {
        liquidationExecutor.setHalter(alice, true);
        vm.expectEmit(address(liquidationExecutor));
        emit IKeeperBase.HaltSet(alice, true);
        vm.prank(alice);
        liquidationExecutor.halt();
        assertTrue(liquidationExecutor.halted());

        PriceBundle memory b = bundle(ps);
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        liquidationExecutor.liquidate(sub, planned(b, plan), _noCommission());
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.Halted.selector);
        liquidationExecutor.backstopLiquidate(sub, b);
    }

    function test_Halt_RevertWhen_OwnerNotListed() public {
        // only the halter list halts: the owner and the named roles halt through it too
        liquidationExecutor.setHalter(address(this), false);
        vm.expectRevert(IKeeperBase.NotHalter.selector);
        liquidationExecutor.halt();
    }

    function test_Halt_RevertWhen_NotHalter() public {
        // a keeper is not a halter: a stolen keeper key cannot halt the door either
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.NotHalter.selector);
        liquidationExecutor.halt();
    }

    function test_Halt_WhenAlreadyHalted_IsNoOp() public {
        liquidationExecutor.halt();
        vm.recordLogs();
        liquidationExecutor.halt();
        assertEq(vm.getRecordedLogs().length, 0, "no HaltSet on a no-op");
        assertTrue(liquidationExecutor.halted());
    }

    /// @dev Stands in for a halter's Safe batch, which reverts whole if any call reverts.
    function haltEveryDoor() external {
        tradeExecutor.halt();
        liquidationExecutor.halt();
    }

    function test_Halt_BatchSucceedsWhenADoorIsAlreadyHalted() public {
        // a watcher halts the trade door first; another halter's halt-everything batch still lands
        tradeExecutor.setHalter(alice, true);
        vm.prank(alice);
        tradeExecutor.halt();

        this.haltEveryDoor();
        assertTrue(tradeExecutor.halted());
        assertTrue(liquidationExecutor.halted());
    }

    function test_Halt_NonKeeperStillSeesNotKeeper() public {
        liquidationExecutor.halt();
        PriceBundle memory b = bundle(ps);
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.liquidate(sub, planned(b, plan), _noCommission());
    }

    function test_Halt_IsPerDoor() public {
        liquidationExecutor.halt();
        assertTrue(liquidationExecutor.halted());
        assertFalse(tradeExecutor.halted(), "the trade door is its own switch");
        tradeExecutor.halt();
        liquidationExecutor.unhalt();
        assertTrue(tradeExecutor.halted());
        assertFalse(liquidationExecutor.halted());
    }

    function test_Unhalt_RestoresDoor() public {
        liquidationExecutor.halt();
        vm.expectEmit(address(liquidationExecutor));
        emit IKeeperBase.HaltSet(address(this), false);
        liquidationExecutor.unhalt();
        assertFalse(liquidationExecutor.halted());
        liq(sub, plan, bundle(ps));
    }

    function test_Unhalt_OnlySecurityAdmin() public {
        // a halter can halt but never lift: the lift is the security admin's alone
        liquidationExecutor.setHalter(alice, true);
        vm.prank(alice);
        liquidationExecutor.halt();
        vm.prank(alice);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        liquidationExecutor.unhalt();

        // not the owner either, once the role is someone else's
        liquidationExecutor.setSecurityAdmin(alice);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        liquidationExecutor.unhalt();
        vm.prank(alice);
        liquidationExecutor.unhalt();
        assertFalse(liquidationExecutor.halted());
    }

    function test_Unhalt_WhenNotHalted_IsNoOp() public {
        vm.recordLogs();
        liquidationExecutor.unhalt();
        assertEq(vm.getRecordedLogs().length, 0, "no HaltSet on a no-op");
        assertFalse(liquidationExecutor.halted());
    }

    function test_SetHalter_OnlySecurityAdmin() public {
        vm.prank(alice);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        liquidationExecutor.setHalter(alice, true);

        liquidationExecutor.setSecurityAdmin(alice);
        vm.expectRevert(IRoleBase.NotSecurityAdmin.selector);
        liquidationExecutor.setHalter(alice, true);
    }

    function test_SetHalter_EmitsEvent() public {
        vm.expectEmit(address(liquidationExecutor));
        emit IKeeperBase.HalterSet(alice, true);
        liquidationExecutor.setHalter(alice, true);
        assertTrue(liquidationExecutor.halters(alice));
    }

    function test_SetHalter_RemovalTakesEffect() public {
        liquidationExecutor.setHalter(alice, true);
        liquidationExecutor.setHalter(alice, false);
        vm.prank(alice);
        vm.expectRevert(IKeeperBase.NotHalter.selector);
        liquidationExecutor.halt();
    }

    // ── upgradeability wiring ──
    function test_Initialize_OnceOnly() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        margin.initialize(alice, address(am), address(pm), address(mr));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        liquidationExecutor.initialize(
            alice, address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE
        );
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        tradeExecutor.initialize(
            alice, address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE, 0
        );
    }

    function test_Implementations_CannotBeInitialized() public {
        // raw implementations are bricked by _disableInitializers — only proxies initialize
        Margin marginImpl = new Margin();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        marginImpl.initialize(alice, address(am), address(pm), address(mr));
        LiquidationExecutor liquidationImpl = new LiquidationExecutor();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        liquidationImpl.initialize(
            alice, address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE
        );
        TradeExecutor tradeImpl = new TradeExecutor();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        tradeImpl.initialize(alice, address(margin), address(am), address(pm), address(mr), signer, MAX_BUNDLE_AGE, 0);
    }

    function test_initialize_whenMarginWiringIsZero_shouldRevert() public {
        address impl = address(new Margin());
        address[3] memory wiring = [address(am), address(pm), address(mr)];
        for (uint256 i; i < wiring.length; ++i) {
            address[3] memory w = wiring;
            w[i] = address(0);
            vm.expectRevert(IMargin.ZeroAddress.selector);
            new ERC1967Proxy(impl, abi.encodeCall(Margin.initialize, (alice, w[0], w[1], w[2])));
        }
    }

    function test_initialize_whenTradeExecutorWiringIsZero_shouldRevert() public {
        address impl = address(new TradeExecutor());
        address[4] memory wiring = [address(margin), address(am), address(pm), address(mr)];
        for (uint256 i; i < wiring.length; ++i) {
            address[4] memory w = wiring;
            w[i] = address(0);
            vm.expectRevert(IPricingBase.ZeroAddress.selector);
            new ERC1967Proxy(
                impl,
                abi.encodeCall(TradeExecutor.initialize, (alice, w[0], w[1], w[2], w[3], signer, MAX_BUNDLE_AGE, 0))
            );
        }
    }

    function test_initialize_whenLiquidationExecutorWiringIsZero_shouldRevert() public {
        address impl = address(new LiquidationExecutor());
        address[4] memory wiring = [address(margin), address(am), address(pm), address(mr)];
        for (uint256 i; i < wiring.length; ++i) {
            address[4] memory w = wiring;
            w[i] = address(0);
            vm.expectRevert(IPricingBase.ZeroAddress.selector);
            new ERC1967Proxy(
                impl,
                abi.encodeCall(LiquidationExecutor.initialize, (alice, w[0], w[1], w[2], w[3], signer, MAX_BUNDLE_AGE))
            );
        }
    }

    // ── admin ──
    function test_SetKeeper_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        liquidationExecutor.setKeeper(alice, true);
    }

    function test_SetKeeper_RemovalTakesEffect() public {
        liquidationExecutor.setKeeper(keeper, false);
        PriceBundle memory b = bundle(ps);
        vm.prank(keeper);
        vm.expectRevert(IKeeperBase.NotKeeper.selector);
        liquidationExecutor.liquidate(sub, planned(b, plan), _noCommission());
    }

    function test_SetKeeper_EmitsEvent() public {
        vm.expectEmit(address(liquidationExecutor));
        emit IKeeperBase.KeeperSet(alice, true);
        liquidationExecutor.setKeeper(alice, true);
    }

    function test_SetPricingSigner_RotationWorks() public {
        uint256 newPk = 0xB0B;
        liquidationExecutor.setPricingSigner(vm.addr(newPk), true);
        liquidationExecutor.setPricingSigner(signer, false);
        // old signer now rejected
        PriceBundle memory old = bundle(ps);
        vm.expectRevert(IPricingBase.BadBundleSignature.selector);
        liq(sub, plan, old);
        // new signer accepted
        PriceBundle memory fresh = signedBundleAs(
            planned(bundle(ps), plan).quotes, vm.getBlockTimestamp().toUint64(), newPk, address(mr), block.chainid
        );
        liqPlanned(sub, fresh);
    }

    /// Multiple pricing-engine signers can be live at once — bundles from ANY allowlisted
    /// signer verify.
    function test_MultiplePricingSigners_AllAccepted() public {
        uint256 secondPk = 0xB0B;
        liquidationExecutor.setPricingSigner(vm.addr(secondPk), true); // signer #1 stays allowlisted
        liq(sub, plan, bundle(ps)); // original signer
        // restore the fixture and liquidate again with the second signer
        setPos(sub, BTC, 1e18, 60_000e18);
        int256 bal = am.balanceOf(sub);
        vm.prank(address(liquidationExecutor));
        am.applyLoss(sub, uint256(bal));
        fund(sub, 2000e6);
        PriceBundle memory second = signedBundleAs(
            planned(bundle(ps), plan).quotes, vm.getBlockTimestamp().toUint64(), secondPk, address(mr), block.chainid
        );
        liqPlanned(sub, second);
    }

    function test_SetPricingSigner_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        liquidationExecutor.setPricingSigner(alice, true);
    }

    function test_SetMaxBundleAge() public {
        vm.expectEmit(address(liquidationExecutor));
        emit IPricingBase.MaxBundleAgeSet(120);
        liquidationExecutor.setMaxBundleAge(120);
        PriceBundle memory b = signedBundle(ps, vm.getBlockTimestamp().toUint64() - 100);
        liq(sub, plan, b); // 100 ≤ 120 now valid
    }
}
