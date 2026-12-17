// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LPEquity} from "src/LPEquity.sol";
import {PriceBundle} from "src/interfaces/IPricingBase.sol";

import {grantAllRoles} from "../helpers/AdminCalls.sol";
import {deployProxy} from "../helpers/Proxies.sol";
import {FullStackTestBase} from "./FullStackTestBase.sol";

/// @notice Shared base for LPEquity on the full stack: two listed markets, the LP funded with
///         1,000,000, alice trading, and the LP door deployed and wired.
abstract contract LPEquityTestBase is FullStackTestBase {
    uint64 internal constant WINDOW = 30;
    uint64 internal constant MAX_AGE = 300;

    LPEquity internal lpEquity;
    address internal rando = makeAddr("rando");

    function setUp() public virtual override {
        super.setUp();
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
        lpEquity.setHalter(address(this), true);
        marketRegistry.setLPEquity(address(lpEquity));
        am.setLPEquity(address(lpEquity));
    }

    function _push(PriceBundle memory b) internal {
        vm.prank(keeper);
        lpEquity.pushMarks(b);
    }
}
