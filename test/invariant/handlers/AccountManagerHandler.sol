// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {AccountManager} from "src/AccountManager.sol";
import {IAccountManager, MarginMode, SubStatus, WithdrawalStatus} from "src/interfaces/IAccountManager.sol";
import {AccountLib} from "src/libraries/AccountLib.sol";

import {MockERC20} from "../../mocks/MockERC20.sol";

/// @notice Drives the ledger through every door with the roles the three executors will hold.
contract AccountManagerHandler is Test {
    using AccountLib for address;
    using AccountLib for bytes32;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    AccountManager public immutable manager;
    MockERC20 public immutable token;
    address public immutable tradeExecutor;
    address public immutable accountExecutor;
    address public immutable liquidationExecutor;
    address public immutable lp;
    address public immutable treasury;
    address public immutable partner;

    address[2] internal actors;
    uint256[2] internal keys;
    bytes32[] internal accounts;
    mapping(bytes32 => bool) internal known;
    mapping(bytes32 => bool) internal closed;
    mapping(bytes32 => MarginMode) public modeAtOpen;
    mapping(address => bytes32[]) internal actorSubs;
    mapping(address => uint256) public openedCount;
    mapping(address => bool) public mainOpened;

    uint256 internal constant MAX_SETTLE = 1_000_000e6;

    uint256 public externalInflows;
    uint256 public externalOutflows;
    // every request id the handler made, in order
    bytes32[] public withdrawalIds;
    // request id ⇒ the terminal status the handler drove it to, NONE while open
    mapping(bytes32 => WithdrawalStatus) public settled;

    constructor(
        AccountManager manager_,
        MockERC20 token_,
        address tradeExecutor_,
        address accountExecutor_,
        address liquidationExecutor_,
        address lp_,
        address[2] memory recipients_,
        address[2] memory actors_,
        uint256[2] memory keys_
    ) {
        manager = manager_;
        token = token_;
        tradeExecutor = tradeExecutor_;
        accountExecutor = accountExecutor_;
        liquidationExecutor = liquidationExecutor_;
        lp = lp_;
        treasury = recipients_[0];
        partner = recipients_[1];
        actors = actors_;
        keys = keys_;
        _remember(lp_.mainOf());
        _remember(recipients_[0].mainOf());
        _remember(recipients_[1].mainOf());
    }

    // ── account executor ──
    function deposit(uint256 actorSeed, uint256 amountSeed) external {
        (address actor, uint256 pk) = _actorAndKey(actorSeed);
        uint256 balance = token.balanceOf(actor);
        if (balance == 0) return; // a deposit must be nonzero
        uint256 amount = bound(amountSeed, 1, balance);
        uint256 deadline = vm.getBlockTimestamp() + 1;
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, actor, address(manager), amount, token.nonces(actor), deadline));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash)));
        vm.prank(accountExecutor);
        manager.depositWithOptionalPermit(actor, actor.mainOf(), amount, abi.encode(deadline, v, r, s));
        _noteMainOpened(actor);
        externalInflows += amount;
    }

    function requestWithdrawal(uint256 actorSeed, uint256 amountSeed) external {
        (address actor,) = _actorAndKey(actorSeed);
        if (!mainOpened[actor]) return;
        int256 bal = manager.balanceOf(actor.mainOf());
        if (bal <= 0) return;
        uint256 amount = bound(amountSeed, 1, uint256(bal));
        bytes32 id = keccak256(abi.encode("withdrawal", withdrawalIds.length));
        vm.prank(accountExecutor);
        manager.requestWithdrawalFor(actor.mainOf(), amount, id);
        withdrawalIds.push(id);
    }

    function payWithdrawal(uint256 idSeed) external {
        bytes32 id = _withdrawalId(idSeed);
        if (id == bytes32(0)) return;
        IAccountManager.WithdrawalRequest memory r = manager.withdrawalOf(id);
        if (r.status != WithdrawalStatus.PENDING) return;
        // a negative LP leaves the escrow short of the requests
        if (manager.totalDeposits() < r.amount) return;
        vm.prank(accountExecutor);
        manager.payWithdrawal(id);
        externalOutflows += r.amount;
        settled[id] = WithdrawalStatus.PAID;
    }

    function openSubaccount(uint256 actorSeed, uint256 modeSeed) external {
        (address actor,) = _actorAndKey(actorSeed);
        if (openedCount[actor] >= 12) return;
        MarginMode mode = modeSeed % 2 == 0 ? MarginMode.CROSS : MarginMode.ISOLATED;
        vm.prank(accountExecutor);
        uint96 subId = manager.openSubaccountFor(actor, mode);
        _noteMainOpened(actor); // opening a sub opens main, and with it the first sub
        _noteSubOpened(actor, actor.toAccount(subId), mode);
    }

    function closeSubaccount(uint256 actorSeed, uint256 subSeed) external {
        (address actor,) = _actorAndKey(actorSeed);
        bytes32[] storage subs = actorSubs[actor];
        if (subs.length == 0) return;
        bytes32 sub = subs[subSeed % subs.length];
        if (manager.subStatusOf(sub) != SubStatus.OPEN) return;
        if (manager.balanceOf(sub) < 0) return; // closing refuses a negative balance
        vm.prank(accountExecutor);
        manager.closeSubaccount(sub); // the mock position manager reports no positions: close sweeps
        closed[sub] = true;
        _noteMainOpened(actor);
    }

    // ── LP ──
    function depositFromLP(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 0, token.balanceOf(lp));
        vm.prank(lp);
        manager.depositFromLP(amount);
        externalInflows += amount;
    }

    // ── trade executor ──
    function moveFor(uint256 actorSeed, uint256 fromSeed, uint256 toSeed, uint256 amountSeed) external {
        (address actor,) = _actorAndKey(actorSeed);
        bytes32[] memory live = _liveAccountsOf(actor);
        if (live.length < 2) return;
        bytes32 from = live[fromSeed % live.length];
        bytes32 to = live[toSeed % live.length];
        int256 bal = manager.balanceOf(from);
        if (bal < 0) return;
        uint256 amount = bound(amountSeed, 0, uint256(bal));
        vm.prank(tradeExecutor);
        manager.moveFor(from, to, amount);
    }

    // ── liquidation executor ──
    function seizeToLP(uint256 actorSeed, uint256 subSeed, uint256 amountSeed) external {
        (address actor,) = _actorAndKey(actorSeed);
        bytes32[] storage subs = actorSubs[actor];
        if (subs.length == 0) return;
        bytes32 sub = subs[subSeed % subs.length];
        if (manager.subStatusOf(sub) != SubStatus.OPEN) return;
        int256 bal = manager.balanceOf(sub);
        if (bal < 0) return;
        uint256 amount = bound(amountSeed, 0, uint256(bal));
        vm.prank(liquidationExecutor);
        manager.seizeToLP(sub, amount);
    }

    function writeOffDebtIfFlat(uint256 accountSeed) external {
        bytes32 sub = _activeSub(accountSeed);
        if (sub == bytes32(0)) return;
        vm.prank(liquidationExecutor);
        manager.writeOffDebtIfFlat(sub); // the mock position manager reports no positions
    }

    // ── settlement (trade or liquidation executor): the executors only settle subaccounts ──
    function applyProfit(uint256 accountSeed, uint256 amountSeed, bool byLiquidation) external {
        bytes32 sub = _activeSub(accountSeed);
        if (sub == bytes32(0)) return;
        // never capped by the LP's balance: the LP may go negative
        uint256 amount = bound(amountSeed, 0, MAX_SETTLE);
        vm.prank(byLiquidation ? liquidationExecutor : tradeExecutor);
        manager.applyProfit(sub, amount);
    }

    function applyLoss(uint256 accountSeed, uint256 amountSeed) external {
        bytes32 sub = _activeSub(accountSeed);
        if (sub == bytes32(0)) return;
        uint256 amount = bound(amountSeed, 0, _lossCap(sub));
        vm.prank(tradeExecutor);
        manager.applyLoss(sub, amount);
    }

    /// @dev A commission split between the two recipients at a fuzzed ratio; like a loss it may
    ///      exceed the subaccount's balance.
    function chargeCommission(uint256 accountSeed, uint256 amountSeed, uint256 shareSeed) external {
        bytes32 sub = _activeSub(accountSeed);
        if (sub == bytes32(0)) return;
        uint256 amount = bound(amountSeed, 0, _lossCap(sub));
        uint64 treasuryShare = uint64(bound(shareSeed, 1, 1e18 - 1));
        IAccountManager.CommissionShare[] memory shares = new IAccountManager.CommissionShare[](2);
        shares[0] = IAccountManager.CommissionShare({recipient: treasury, share: treasuryShare});
        shares[1] = IAccountManager.CommissionShare({recipient: partner, share: uint64(1e18) - treasuryShare});
        vm.prank(tradeExecutor);
        manager.chargeCommission(sub, amount, shares);
    }

    // ── views for the invariants ──
    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    function accountAt(uint256 index) external view returns (bytes32) {
        return accounts[index];
    }

    function actorAt(uint256 index) external view returns (address) {
        return actors[index];
    }

    function wasClosed(bytes32 account) external view returns (bool) {
        return closed[account];
    }

    function subsOf(address actor) external view returns (bytes32[] memory) {
        return actorSubs[actor];
    }

    // ── internals ──
    function withdrawalCount() external view returns (uint256) {
        return withdrawalIds.length;
    }

    /// @dev An existing request id, or zero when there is none.
    function _withdrawalId(uint256 seed) internal view returns (bytes32) {
        uint256 count = withdrawalIds.length;
        return count == 0 ? bytes32(0) : withdrawalIds[seed % count];
    }

    function _actorAndKey(uint256 seed) internal view returns (address, uint256) {
        uint256 i = seed % actors.length;
        return (actors[i], keys[i]);
    }

    function _noteMainOpened(address actor) internal {
        if (!mainOpened[actor] && manager.subStatusOf(actor.mainOf()) == SubStatus.OPEN) {
            mainOpened[actor] = true;
            _remember(actor.mainOf());
            _noteSubOpened(actor, actor.toAccount(AccountLib.toSubId(MarginMode.CROSS, 1)), MarginMode.CROSS); // opened with the main
        }
    }

    function _noteSubOpened(address actor, bytes32 sub, MarginMode mode) internal {
        actorSubs[actor].push(sub);
        openedCount[actor] += 1;
        modeAtOpen[sub] = mode;
        _remember(sub);
    }

    function _liveAccountsOf(address actor) internal view returns (bytes32[] memory live) {
        bytes32[] storage subs = actorSubs[actor];
        live = new bytes32[](subs.length + 1);
        uint256 n;
        if (mainOpened[actor]) live[n++] = actor.mainOf();
        for (uint256 i; i < subs.length; ++i) {
            if (manager.subStatusOf(subs[i]) == SubStatus.OPEN) live[n++] = subs[i];
        }
        assembly {
            mstore(live, n)
        }
    }

    /// @dev An OPEN subaccount of either actor, or zero when there is none.
    function _activeSub(uint256 seed) internal view returns (bytes32) {
        uint256 n = accounts.length;
        uint256 start = seed % n;
        for (uint256 i; i < n; ++i) {
            bytes32 candidate = accounts[(start + i) % n];
            if (!candidate.isMain() && manager.subStatusOf(candidate) == SubStatus.OPEN) return candidate;
        }
        return bytes32(0);
    }

    /// @dev Up to twice a positive balance, so losses both fit and overshoot it.
    function _lossCap(bytes32 account) internal view returns (uint256) {
        int256 bal = manager.balanceOf(account);
        return bal > 0 ? uint256(bal) * 2 : MAX_SETTLE;
    }

    function _remember(bytes32 account) internal {
        if (known[account]) return;
        known[account] = true;
        accounts.push(account);
    }
}
