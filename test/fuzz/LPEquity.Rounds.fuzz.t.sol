// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LPEquity} from "src/LPEquity.sol";
import {ILPEquity} from "src/interfaces/ILPEquity.sol";
import {MarketQuote, Session} from "src/interfaces/IMargin.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {FullStackTestBase} from "../base/FullStackTestBase.sol";
import {grantAllRoles} from "../helpers/AdminCalls.sol";
import {deployProxy} from "../helpers/Proxies.sol";

/// @notice LPEquity rounds against a reference model: a random run of mark pushes, each over a
///         random subset of four markets at a random age within the bundle limit, moves the
///         round exactly as the model does. A round opens on the first push, after a complete
///         round, or when a bundle would stretch its timestamps past the window; it completes
///         once every listed market was marked in it; a complete round certifies from its oldest
///         bundle, never wider than the window.
contract LPEquityRoundsFuzzTest is FullStackTestBase {
    uint64 internal constant WINDOW = 30;
    uint64 internal constant MAX_AGE = 300;
    uint256 internal constant STEPS = 16;

    LPEquity internal lpEquity;
    uint16[4] internal ids;

    // the reference model
    ILPEquity.Round internal ref;
    mapping(uint16 => uint64) internal refSeen;

    function setUp() public override {
        super.setUp();
        ids = [MKT, MKT2, _listMarket(), _listMarket()];
        lpEquity = LPEquity(
            deployProxy(
                address(new LPEquity()),
                makeAddr("proxyAdmin"),
                abi.encodeCall(
                    LPEquity.initialize,
                    (address(this), address(am), address(marketRegistry), signer, MAX_BUNDLE_AGE, WINDOW, MAX_AGE)
                )
            )
        );
        grantAllRoles(address(lpEquity), address(this));
        lpEquity.setKeeper(keeper, true);
        marketRegistry.setLPEquity(address(lpEquity));
        am.setLPEquity(address(lpEquity));
    }

    function testFuzz_pushMarks_shouldMoveTheRoundAsTheModelDoes(uint256[STEPS] memory seeds) public {
        for (uint256 k; k < STEPS; ++k) {
            uint256 seed = seeds[k];
            uint256 mask = seed & 15;
            if (mask == 0) mask = 1 << (seed >> 4 & 3);
            vm.warp(vm.getBlockTimestamp() + (seed >> 16) % 50);
            uint64 ts = uint64(vm.getBlockTimestamp() - (seed >> 8) % (MAX_BUNDLE_AGE + 1));

            PriceBundle memory b = _signQuotesAt(_quotes(mask), ts);
            vm.prank(keeper);
            lpEquity.pushMarks(b);
            _model(mask, ts);

            ILPEquity.Round memory got = lpEquity.currentRound();
            string memory label = string.concat("step ", vm.toString(k));
            assertEq(got.id, ref.id, string.concat(label, ": id"));
            assertEq(got.oldest, ref.oldest, string.concat(label, ": oldest"));
            assertEq(got.newest, ref.newest, string.concat(label, ": newest"));
            assertEq(got.covered, ref.covered, string.concat(label, ": covered"));
            assertEq(got.complete, ref.complete, string.concat(label, ": complete"));
            assertEq(lpEquity.completeAt(), ref.complete ? ref.oldest : 0, string.concat(label, ": completeAt"));
            assertLe(got.newest - got.oldest, WINDOW, string.concat(label, ": wider than the window"));
            assertLe(got.covered, marketRegistry.listedCount(), string.concat(label, ": covered beyond listed"));
        }
    }

    function _model(uint256 mask, uint64 ts) internal {
        bool opens = ref.id == 0 || ref.complete;
        if (!opens) {
            uint64 lo = ts < ref.oldest ? ts : ref.oldest;
            uint64 hi = ts > ref.newest ? ts : ref.newest;
            opens = hi - lo > WINDOW;
        }
        if (opens) {
            ref = ILPEquity.Round({id: ref.id + 1, oldest: ts, newest: ts, covered: 0, complete: false});
        } else {
            if (ts < ref.oldest) ref.oldest = ts;
            if (ts > ref.newest) ref.newest = ts;
        }
        for (uint256 i; i < 4; ++i) {
            if (mask & (1 << i) == 0) continue;
            if (refSeen[ids[i]] != ref.id) {
                refSeen[ids[i]] = ref.id;
                ++ref.covered;
            }
        }
        if (ref.covered == 4) ref.complete = true;
    }

    function _quotes(uint256 mask) internal view returns (MarketQuote[] memory q) {
        uint256 n;
        for (uint256 i; i < 4; ++i) {
            if (mask & (1 << i) != 0) ++n;
        }
        q = new MarketQuote[](n);
        uint256 k;
        for (uint256 i; i < 4; ++i) {
            if (mask & (1 << i) == 0) continue;
            q[k++] = MarketQuote({marketId: ids[i], mark: MARK, exec: 0, fx: 1e18, fillDelta: 0, session: Session.OPEN});
        }
    }
}
