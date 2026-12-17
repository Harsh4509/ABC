// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {PriceBundle} from "src/interfaces/IPricingBase.sol";
import {OrderType, SignedTradeIntent, TimeInForce, TradeIntent} from "src/interfaces/ITradeExecutor.sol";
import {LaneState, NonceLib} from "src/libraries/NonceLib.sol";

import {FullStackTestBase} from "../../base/FullStackTestBase.sol";

/// @notice Invariant handler for the trade door's sequencing: one trader signs GTC limits and
///         IOC markets on a handful of lanes, several queued per lane, and the keeper fills them
///         in random slices while splits rescale the market, the keeper cancels through
///         sequences and the trader cancels whole lanes. A ghost record per intent tracks what
///         it filled, measured exactly in the units it was signed in.
contract TradeLaneHandler is FullStackTestBase {
    uint256 internal constant LANES = 4;
    uint256 internal constant MAX_INTENTS = 64;

    struct Ghost {
        TradeIntent intent;
        bytes32 digest;
        uint256 fills;
        // Σ fillUnits × sAtCreation / sNow, scaled by 1e18 and rounded down per fill: the exact
        // intent-unit amount filled, never above the true value
        uint256 filledExactE18;
        bool done; // the lane moved past it
    }

    Ghost[] internal _ghosts;
    mapping(uint192 => uint64) public nextToSign; // per lane, the next seq the trader signs
    mapping(uint192 => uint64) public lastNext; // per lane, the lane's next seq last observed
    mapping(uint192 => bool) public seenInvalid; // per lane, the lane was observed canceled

    uint64 public expectedOpSeq;
    bool public violated;
    string public violationReason;

    uint256 public fillsDone;
    uint256 public partialFills;
    uint256 public splitsDone;
    uint256 public cancelsDone;

    constructor() {
        setUp();
        _fund(alice, 10_000_000e6);
        _fundSub(5_000_000e6);
        expectedOpSeq = tradeExecutor.opSeq();
    }

    /* ============================================================ */
    /* ========================= Views ============================ */
    /* ============================================================ */

    function ghostCount() external view returns (uint256) {
        return _ghosts.length;
    }

    function ghost(uint256 i) external view returns (Ghost memory) {
        return _ghosts[i];
    }

    function laneIds() external pure returns (uint192[] memory ids) {
        ids = new uint192[](LANES);
        for (uint256 i; i < LANES; ++i) {
            ids[i] = uint192(1000 + i);
        }
    }

    function trader() external view returns (address) {
        return alice;
    }

    function door() external view returns (address) {
        return address(tradeExecutor);
    }

    /* ============================================================ */
    /* ======================== Actions =========================== */
    /* ============================================================ */

    /// @notice The trader signs a new intent at the next unsigned seq of a lane.
    function sign(uint256 laneSeed, uint256 sizeSeed, bool buy, bool gtc) external {
        if (_ghosts.length >= MAX_INTENTS) return;
        uint192 lane = uint192(1000 + laneSeed % LANES);
        uint64 seq = nextToSign[lane];
        if (seq < tradeExecutor.nextSeq(alice, lane)) seq = tradeExecutor.nextSeq(alice, lane);
        nextToSign[lane] = seq + 1;

        uint128 sNow = marketRegistry.splitFactorOf(MKT);
        int256 size = int256(bound(sizeSeed, 1, 5e18));
        TradeIntent memory o = _intent(buy ? size : -size);
        o.sAtCreation = sNow;
        o.allowPartial = true;
        if (gtc) {
            o.orderType = OrderType.LIMIT;
            o.timeInForce = TimeInForce.GTC;
            o.priceBound = buy ? type(uint192).max / 1e20 : 1;
        }
        o.nonce = NonceLib.pack(lane, seq);
        Ghost storage g = _ghosts.push();
        g.intent = o;
        g.digest = _digestOf(o);
    }

    /// @notice The keeper fills a slice of the intent at the head of a lane, when one is signed.
    function fillHead(uint256 laneSeed, uint256 sliceSeed) external {
        uint192 lane = uint192(1000 + laneSeed % LANES);
        uint64 head = tradeExecutor.nextSeq(alice, lane);
        for (uint256 i; i < _ghosts.length; ++i) {
            uint256 n = _ghosts[i].intent.nonce;
            if (NonceLib.getLane(n) == lane && NonceLib.getSeq(n) == head) {
                this.fill(i, sliceSeed);
                return;
            }
        }
    }

    /// @notice The keeper fills a slice of one intent at the current split scale.
    function fill(uint256 intentSeed, uint256 sliceSeed) external {
        if (_ghosts.length == 0) return;
        uint256 i = intentSeed % _ghosts.length;
        Ghost storage g = _ghosts[i];
        TradeIntent memory o = g.intent;
        uint192 lane = NonceLib.getLane(o.nonce);
        uint128 sNow = marketRegistry.splitFactorOf(MKT);

        // what the intent has left, from the door's own progress when it holds the lane
        LaneState memory ls = tradeExecutor.laneOf(alice, lane);
        uint256 progress = tradeExecutor.inProgress(alice, lane) == g.digest ? ls.filled : 0;
        uint256 size = SignedMath.abs(o.sizeDelta);
        uint256 left = progress >= size ? 0 : Math.mulDiv(size - progress, sNow, o.sAtCreation);
        uint256 slice = left == 0 ? bound(sliceSeed, 1, 1e18) : bound(sliceSeed, 1, left);

        uint192 px = uint192(uint256(MARK) * 1e18 / sNow);
        PriceBundle memory b = _withFill(_bundle({mark: px, exec: px}), o, slice);
        SignedTradeIntent memory si = _signAs(TRADER_PK, o);
        vm.prank(keeper);
        try tradeExecutor.executeTradeIntent(si, b, 0, _noCommission()) {
            ++fillsDone;
            ++expectedOpSeq;
            if (g.done) _flag("a finished intent filled again");
            if (seenInvalid[lane]) _flag("an intent filled on a canceled lane");
            if (NonceLib.getSeq(o.nonce) != ls.next) _flag("an intent filled out of its lane's order");
            if (slice > left) _flag("a fill exceeded what the intent had left");
            g.fills += 1;
            g.filledExactE18 += Math.mulDiv(slice * 1e18, o.sAtCreation, sNow);
            if (slice < left) ++partialFills;
        } catch {}
        _observe();
    }

    /// @notice The operator splits the market.
    function split(uint8 which) external {
        uint128 s = marketRegistry.splitFactorOf(MKT);
        uint256[4] memory ratios = [uint256(2e18), 0.5e18, 3e18, 1e18 / uint256(3) + 1];
        uint256 ratio = ratios[which % 4];
        // keep the factor within a range that leaves prices and sizes meaningful
        uint256 next = uint256(s) * ratio / 1e18;
        if (next < 1e15 || next > 1e21) return;
        marketRegistry.pushSplit(MKT, ratio);
        ++splitsDone;
        _observe();
    }

    /// @notice The keeper cancels a lane through some seq.
    function keeperCancel(uint256 laneSeed, uint64 seqSeed) external {
        uint192 lane = uint192(1000 + laneSeed % LANES);
        uint64 seq = uint64(bound(seqSeed, 0, nextToSign[lane] + 1));
        _keeperCancel(alice, NonceLib.pack(lane, seq));
        ++cancelsDone;
        _observe();
    }

    /// @notice The trader cancels a whole lane; it takes effect after the cancel delay.
    function invalidate(uint256 laneSeed) external {
        uint192 lane = uint192(1000 + laneSeed % LANES);
        vm.prank(alice);
        try tradeExecutor.invalidateLane(lane) {} catch {}
        _observe();
    }

    function warp(uint256 secondsSeed) external {
        vm.warp(vm.getBlockTimestamp() + bound(secondsSeed, 1, 20));
        _observe();
    }

    /* ============================================================ */
    /* ======================== Internals ========================= */
    /* ============================================================ */

    /// @dev Reads every lane after an action: next never moves back, a canceled lane stays
    ///      canceled, and an intent whose seq the lane passed is done for good.
    function _observe() internal {
        for (uint256 k; k < LANES; ++k) {
            uint192 lane = uint192(1000 + k);
            LaneState memory ls = tradeExecutor.laneOf(alice, lane);
            if (ls.next < lastNext[lane]) _flag("a lane's next seq moved back");
            lastNext[lane] = ls.next;
            bool invalid = ls.invalidFrom != 0 && vm.getBlockTimestamp() >= ls.invalidFrom;
            if (seenInvalid[lane] && !invalid) _flag("a canceled lane came back");
            if (invalid) seenInvalid[lane] = true;
            bytes32 held = tradeExecutor.inProgress(alice, lane);
            if ((held != bytes32(0)) != (ls.filled != 0)) _flag("inProgress disagrees with the lane's progress");
        }
        for (uint256 i; i < _ghosts.length; ++i) {
            Ghost storage g = _ghosts[i];
            uint192 lane = NonceLib.getLane(g.intent.nonce);
            if (tradeExecutor.nextSeq(alice, lane) > NonceLib.getSeq(g.intent.nonce)) g.done = true;
        }
    }

    function _flag(string memory reason) internal {
        if (!violated) {
            violated = true;
            violationReason = reason;
        }
    }
}
