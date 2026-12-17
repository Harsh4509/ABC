// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Options} from "openzeppelin-foundry-upgrades/Options.sol";

/// @notice Upgrade-validator options that compare a contract in src/ with the same contract in the
///         build info of the live commit, which script/lib/reference-build.sh compiles into its own
///         directory. Renaming a variable or struct member is allowed: the check still rejects any
///         change to a slot's position or type, which is what breaks an upgrade.
library ReferenceBuild {
    function options(string memory buildInfoDir, string memory contractName)
        internal
        pure
        returns (Options memory opts)
    {
        opts.referenceBuildInfoDir = buildInfoDir;
        opts.referenceContract = string.concat(dirShortName(buildInfoDir), ":", contractName);
        opts.unsafeAllowRenames = true;
    }

    /// @dev Last path segment, which is how upgrades-core names a reference build-info directory.
    function dirShortName(string memory path) internal pure returns (string memory) {
        bytes memory b = bytes(path);
        uint256 end = b.length;
        while (end > 0 && b[end - 1] == "/") --end;
        uint256 start = end;
        while (start > 0 && b[start - 1] != "/") --start;
        bytes memory out = new bytes(end - start);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[start + i];
        }
        return string(out);
    }
}
