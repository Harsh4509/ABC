// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {AccountManagerTestBase} from "../../base/AccountManagerTestBase.sol";
import {IAccountManager, SubStatus, TransferKind} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

/// @notice The commission ledger: who may be paid, what a valid split is, and how an amount is
///         debited and divided. The rate, the cap and the margin gates live in the executors
///         and are covered in test/unit/TradeExecutor/TradeExecutor.Commission.t.sol and the liquidation tests.
contract AccountManagerCommissionTest is AccountManagerTestBase {
    using AccountLib for address;

    uint64 internal constant WAD = 1e18;

    address internal builder = makeAddr("builder");
    address internal referrer = makeAddr("referrer");
    address internal stranger = makeAddr("stranger");
    bytes32 internal sub;

    function setUp() public override {
        super.setUp();
        _openAccount(builder);
        _openAccount(referrer);

        _deposit(alice, 1000e6);
        sub = alice.toAccount(_openSub(alice));
        vm.prank(tradeExecutor);
        manager.moveFor(alice.mainOf(), sub, 1000e6);
    }

    /* ============================================================ */
    /* ===================== Who may be paid ====================== */
    /* ============================================================ */

    function test_chargeCommission_whenRecipientHasNoAccount_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, stranger));
        _charge(sub, 1e6, _sharesTo(stranger));

        // one recipient with no account poisons an otherwise valid split, wherever it sits
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, stranger));
        _charge(sub, 1e6, _split(treasury, 0.9e18, stranger, 0.1e18));

        assertEq(manager.balanceOf(stranger.mainOf()), 0);
        assertEq(uint8(manager.subStatusOf(stranger.mainOf())), uint8(SubStatus.NONE), "no account opened");
    }

    function test_chargeCommission_whenRecipientIsTheZeroAddress_shouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, address(0)));
        _charge(sub, 1e6, _sharesTo(address(0)));
    }

    /// A deposit is enough to be paid: the master's main opens with its first deposit.
    function test_chargeCommission_whenRecipientOpenedAnAccountByDepositing_shouldPayIt() public {
        _deposit(bob, 1e6);

        _charge(sub, 10e6, _sharesTo(bob));

        assertEq(manager.balanceOf(bob.mainOf()), 11e6);
    }

    /// A trader can be a recipient too: the commission lands on its main, not a subaccount.
    function test_chargeCommission_whenRecipientAlsoTrades_shouldPayItsMainOnly() public {
        uint96 nextBefore = manager.nextSubId(alice);

        _charge(sub, 10e6, _sharesTo(alice));

        assertEq(manager.balanceOf(alice.mainOf()), 10e6);
        assertEq(manager.balanceOf(sub), 990e6);
        assertEq(manager.nextSubId(alice), nextBefore, "no subaccount opened");
    }

    /// The LP has an open main but may never be paid: it has no withdrawal path, so the
    /// commission would be stuck as LP capital.
    function test_chargeCommission_whenLPIsNamed_shouldRevert() public {
        assertEq(uint8(manager.subStatusOf(lp.mainOf())), uint8(SubStatus.OPEN));

        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, lp));
        _charge(sub, 10e6, _split(treasury, 0.5e18, lp, 0.5e18));
    }

    function test_chargeCommission_whenAmountIsZero_shouldStillValidateRecipients() public {
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.InvalidCommissionRecipient.selector, stranger));
        _charge(sub, 0, _sharesTo(stranger));
    }

    /* ============================================================ */
    /* ================ chargeCommission: access ================== */
    /* ============================================================ */

    function test_chargeCommission_whenCallerNotAnExecutorThatCharges_shouldRevert() public {
        IAccountManager.CommissionShare[] memory shares = _sharesTo(treasury);
        address[3] memory callers = [accountExecutor, owner, alice];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(IAccountManager.NotTradeOrLiquidationExecutor.selector);
            vm.prank(callers[i]);
            manager.chargeCommission(sub, 1e6, shares);
        }
    }

    function test_chargeCommission_whenLiquidationExecutorCharges_shouldPay() public {
        vm.prank(liquidationExecutor);
        manager.chargeCommission(sub, 1e6, _sharesTo(treasury));

        assertEq(manager.balanceOf(treasury.mainOf()), 1e6);
    }

    function test_chargeCommission_whenAccountNotOpen_shouldRevert() public {
        bytes32 unopened = bob.mainOf();
        vm.expectRevert(abi.encodeWithSelector(IAccountManager.AccountNotActive.selector, bob, uint96(0)));
        _charge(unopened, 1e6, _sharesTo(treasury));
    }

    /* ============================================================ */
    /* ================ chargeCommission: shares ================== */
    /* ============================================================ */

    function test_chargeCommission_whenNoShares_shouldRevert() public {
        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        _charge(sub, 1e6, new IAccountManager.CommissionShare[](0));
    }

    function test_chargeCommission_whenMoreSharesThanTheMaximum_shouldRevert() public {
        uint256 count = manager.MAX_COMMISSION_RECIPIENTS() + 1;
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](count);
        for (uint256 i; i < count; ++i) {
            shares[i] = IAccountManager.CommissionShare({recipient: treasury, share: WAD / uint64(count)});
        }

        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        _charge(sub, 1e6, shares);
    }

    function test_chargeCommission_whenAShareIsZero_shouldRevert() public {
        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        _charge(sub, 1e6, _split(treasury, WAD, partner, 0));
    }

    function test_chargeCommission_whenSharesDoNotSumToOneHundredPercent_shouldRevert() public {
        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        _charge(sub, 1e6, _split(treasury, 0.5e18, partner, 0.5e18 - 1));

        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        _charge(sub, 1e6, _split(treasury, 0.5e18, partner, 0.5e18 + 1));

        assertEq(manager.balanceOf(sub), 1000e6, "nothing moved");
    }

    /* ============================================================ */
    /* =============== chargeCommission: payment ================== */
    /* ============================================================ */

    function test_chargeCommission_whenOneRecipient_shouldPayItTheWholeAmount() public {
        vm.expectEmit(true, true, true, true, address(manager));
        emit LedgerTransfer(sub, treasury.mainOf(), TransferKind.COMMISSION, 25e6);
        _charge(sub, 25e6, _sharesTo(treasury));

        assertEq(manager.balanceOf(sub), 975e6);
        assertEq(manager.balanceOf(treasury.mainOf()), 25e6);
        _assertLedgerAndEscrow(1000e6);
    }

    /// Ostium charges 5 bps and a builder 1 bps on top: of a 600 commission Ostium takes 500
    /// and the builder 100.
    function test_chargeCommission_whenSplitBetweenOstiumAndABuilder_shouldPayEachItsShare() public {
        IAccountManager.CommissionShare[] memory shares = _split(builder, 166_666_666_666_666_666, treasury, 0);
        shares[1].share = WAD - shares[0].share; // 5/6

        uint256 paid = _charge(sub, 600e6, shares);

        assertEq(manager.balanceOf(builder.mainOf()), 99_999_999, "the builder's sixth, rounded down");
        assertEq(manager.balanceOf(treasury.mainOf()), 500_000_000, "Ostium's five sixths, rounded down");
        assertEq(paid, 599_999_999);
        assertEq(manager.balanceOf(sub), 400e6 + 1, "the dust stays with the trader");
    }

    function test_chargeCommission_whenSplitLeavesARemainder_shouldLeaveItWithTheTrader() public {
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](3);
        shares[0] = IAccountManager.CommissionShare({recipient: partner, share: WAD / 3});
        shares[1] = IAccountManager.CommissionShare({recipient: builder, share: WAD / 3});
        shares[2] = IAccountManager.CommissionShare({recipient: treasury, share: WAD - 2 * (WAD / 3)});

        uint256 paid = _charge(sub, 100, shares);

        assertEq(manager.balanceOf(partner.mainOf()), 33);
        assertEq(manager.balanceOf(builder.mainOf()), 33);
        assertEq(manager.balanceOf(treasury.mainOf()), 33);
        assertEq(paid, 99);
        assertEq(manager.balanceOf(sub), 1000e6 - 99, "the trader pays only the parts");
    }

    function test_chargeCommission_whenAtTheMaximumRecipientCount_shouldPayAll() public {
        _openAccount(stranger);
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](4);
        shares[0] = IAccountManager.CommissionShare({recipient: treasury, share: 0.4e18});
        shares[1] = IAccountManager.CommissionShare({recipient: partner, share: 0.3e18});
        shares[2] = IAccountManager.CommissionShare({recipient: builder, share: 0.2e18});
        shares[3] = IAccountManager.CommissionShare({recipient: stranger, share: 0.1e18});

        _charge(sub, 100e6, shares);

        assertEq(manager.balanceOf(treasury.mainOf()), 40e6);
        assertEq(manager.balanceOf(partner.mainOf()), 30e6);
        assertEq(manager.balanceOf(builder.mainOf()), 20e6);
        assertEq(manager.balanceOf(stranger.mainOf()), 10e6);
    }

    function test_chargeCommission_whenAPartRoundsToZero_shouldSkipItsTransfer() public {
        // 100 units split 0.1%/99.9%: the partner's floor is zero
        vm.recordLogs();
        _charge(sub, 100, _split(partner, 0.001e18, treasury, 0.999e18));

        assertEq(vm.getRecordedLogs().length, 1, "one LedgerTransfer, for the treasury only");
        assertEq(manager.balanceOf(treasury.mainOf()), 99);
        assertEq(manager.balanceOf(partner.mainOf()), 0);
        assertEq(manager.balanceOf(sub), 1000e6 - 99);
    }

    function test_chargeCommission_whenAmountIsZero_shouldMoveNothing() public {
        vm.recordLogs();
        _charge(sub, 0, _sharesTo(treasury));

        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(manager.balanceOf(sub), 1000e6);
    }

    /* ============================================================ */
    /* ============ chargeCommission: never forgiven ============== */
    /* ============================================================ */

    /// A commission is not clamped at the balance. Clamping would let an account that keeps its
    /// cash at zero and trades on unrealized profit pay nothing.
    function test_chargeCommission_whenAmountExceedsBalance_shouldDebitInFullAndPayInFull() public {
        _charge(sub, 1400e6, _sharesTo(treasury));

        assertEq(manager.balanceOf(sub), -400e6);
        assertEq(manager.balanceOf(treasury.mainOf()), 1400e6);
        _assertLedgerAndEscrow(1000e6);
    }

    function test_chargeCommission_whenBalanceAlreadyNegative_shouldDeepenTheDebt() public {
        vm.prank(tradeExecutor);
        manager.applyLoss(sub, 1030e6); // -30
        assertEq(manager.balanceOf(sub), -30e6);

        _charge(sub, 5e6, _split(treasury, 0.8e18, partner, 0.2e18));

        assertEq(manager.balanceOf(sub), -35e6);
        assertEq(manager.balanceOf(treasury.mainOf()), 4e6);
        assertEq(manager.balanceOf(partner.mainOf()), 1e6);
    }

    /* ============================================================ */
    /* ========================= Fuzz ============================= */
    /* ============================================================ */

    /// For any amount and any valid split over one to four recipients, Ostium's treasury always
    /// one of them: every recipient gets exactly its floored share, the payer is debited exactly
    /// the sum of the parts, which is returned, the dust left with the payer is under one unit
    /// per recipient, and the ledger total does not move.
    function testFuzz_chargeCommission_shouldFloorEveryPartAndLeaveTheDustWithThePayer(
        uint128 amountRaw,
        uint256 countSeed,
        uint64[4] memory shareSeeds
    ) public {
        uint256 amount = bound(uint256(amountRaw), 0, uint256(uint128(type(int128).max)));
        IAccountManager.CommissionShare[] memory shares = _randomSplit(bound(countSeed, 1, 4), shareSeeds);

        uint256 paid = _charge(sub, amount, shares);

        uint256 total;
        for (uint256 i; i < shares.length; ++i) {
            uint256 part = uint256(manager.balanceOf(shares[i].recipient.mainOf()));
            assertEq(part, amount * shares[i].share / WAD, "a recipient got other than its floored share");
            total += part;
        }
        assertEq(paid, total, "the returned amount is not the sum of the parts");
        assertLe(paid, amount, "paid more than the amount");
        assertLt(amount - paid, shares.length, "the dust reached a unit per recipient");
        assertEq(manager.balanceOf(sub), int256(1000e6) - int256(paid), "not debited exactly the parts");
        _assertLedgerAndEscrow(1000e6);
    }

    /// Any split whose shares do not sum to exactly 100% is refused, whatever the amount.
    function testFuzz_chargeCommission_whenSharesDoNotSumToOneHundredPercent_shouldRevert(
        uint128 amount,
        uint64 firstShare,
        uint64 secondShare
    ) public {
        // shares up to type(uint64).max pay up to ~18.4x the amount each before the sum check,
        // and both parts must fit the int128 ledger for that check to be reached
        amount = uint128(bound(amount, 0, uint256(uint128(type(int128).max)) / 40));
        firstShare = uint64(bound(firstShare, 1, type(uint64).max));
        secondShare = uint64(bound(secondShare, 1, type(uint64).max));
        vm.assume(uint256(firstShare) + secondShare != WAD);

        vm.prank(tradeExecutor);
        vm.expectRevert(IAccountManager.InvalidCommissionShares.selector);
        manager.chargeCommission(sub, amount, _split(treasury, firstShare, partner, secondShare));
    }

    /* ============================================================ */
    /* ======================== Helpers =========================== */
    /* ============================================================ */

    function _charge(bytes32 account, uint256 amount, IAccountManager.CommissionShare[] memory shares)
        internal
        returns (uint256)
    {
        vm.prank(tradeExecutor);
        return manager.chargeCommission(account, amount, shares);
    }

    /// @dev A valid split over `count` distinct recipients, Ostium's treasury always among them
    ///      at a random position: random nonzero shares that sum to exactly 100%.
    function _randomSplit(uint256 count, uint64[4] memory seeds)
        internal
        view
        returns (IAccountManager.CommissionShare[] memory shares)
    {
        address[3] memory others = [partner, builder, referrer];
        uint256 treasuryAt = seeds[0] % count;

        shares = new IAccountManager.CommissionShare[](count);
        uint256 next;
        for (uint256 i; i < count; ++i) {
            shares[i].recipient = i == treasuryAt ? treasury : others[next++];
        }
        // each later entry leaves at least 1 wei per entry before it; the first takes the rest
        uint256 left = WAD;
        for (uint256 i = count - 1; i > 0; --i) {
            shares[i].share = uint64(bound(seeds[i], 1, left - i));
            left -= shares[i].share;
        }
        shares[0].share = uint64(left);
    }

    function _split(address first, uint64 firstShare, address second, uint64 secondShare)
        internal
        pure
        returns (IAccountManager.CommissionShare[] memory shares)
    {
        shares = new IAccountManager.CommissionShare[](2);
        shares[0] = IAccountManager.CommissionShare({recipient: first, share: firstShare});
        shares[1] = IAccountManager.CommissionShare({recipient: second, share: secondShare});
    }
}
