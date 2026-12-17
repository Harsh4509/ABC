# Provenance: Arbitrum One USDC sources

This directory rebuilds the exact code behind native USDC on Arbitrum One so a
byte-identical copy can be deployed on Arbitrum Sepolia. Nothing in here is
ours. Do not edit the Solidity; if upstream changes, re-vendor and re-verify.

## On-chain contracts (Arbitrum One, chain id 42161)

| Role | Address | Contract |
| --- | --- | --- |
| Token (proxy) | 0xaf88d065e77c8cC2239327C5EDb3A432268e5831 | FiatTokenProxy |
| Implementation | 0x86E721b43d4ECFa71119Dd38c0f938A75Fdb57B3 | FiatTokenV2_2 |
| Linked library | 0x4e7d093ee4d74a01905cf5ca92eb0bf154a53247 | SignatureChecker |
| Proxy admin | 0x2e0a67588cfbcad40f9e4dd76052436190a77a68 | (EOA or multisig, not a contract we vendor) |

The implementation address comes from the ZeppelinOS slot
`keccak256("org.zeppelinos.proxy.implementation")` =
`0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3`;
the admin from `keccak256("org.zeppelinos.proxy.admin")` =
`0x10d6a54a4754c8869d6886b5f5d7fbfa5b4522237ea5c60d11bc4e7a1ff9390b`.

```
cast storage 0xaf88d065e77c8cC2239327C5EDb3A432268e5831 \
  0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3 \
  --rpc-url https://arb1.arbitrum.io/rpc
```

## Verification source

Sourcify, which stores the full standard-json input and the match offsets:

- Implementation: https://sourcify.dev/server/v2/contract/42161/0x86e721b43d4ecfa71119dd38c0f938a75fdb57b3?fields=all
  (runtime and creation "match": code identical, metadata hash differs because Circle compiled from a private absolute path)
- Proxy: https://sourcify.dev/server/v2/contract/42161/0xaf88d065e77c8cC2239327C5EDb3A432268e5831?fields=all
  (runtime and creation "exact_match")

Arbiscan shows the same sources under
https://arbiscan.io/address/0x86e721b43d4ecfa71119dd38c0f938a75fdb57b3#code and
https://arbiscan.io/address/0xaf88d065e77c8cC2239327C5EDb3A432268e5831#code.

Every file in `contracts/` and `lib/` was diffed byte for byte against the
Sourcify source bundle before being committed here. All of them match.

## Upstream

- Repository: https://github.com/circlefin/stablecoin-evm
- Tag: v2.2.0
- Commit: 405efc100c016ed1a437063b6274b4e24ea7b8b1
- License: Apache-2.0 (`LICENSE` in this directory is the upstream file)

`contracts/` is the subset of upstream `contracts/` that FiatTokenV2_2 and
FiatTokenProxy pull in, with the upstream layout and relative imports kept as
they are. Upstream directories not needed here (minting, test, v2/upgrader,
FiatTokenUtil, Migrations) are left out.

The proxy on Arbitrum was deployed in 2022 from the pre-rename "centre-tokens"
repository. Its verified source differs from v2.2.0 only in the license header
comments (MIT then, Apache-2.0 now), which do not affect bytecode. The v2.2.0
files are used for both contracts so there is one upstream to point at.

### OpenZeppelin dependency

Upstream imports `@openzeppelin/contracts` from npm. The two deployments were
compiled against different versions, and the difference is in the bytecode:

- FiatTokenV2_2 (2023): OpenZeppelin Contracts 3.4.2, the version pinned in the
  upstream v2.2.0 `yarn.lock`. `Address.isContract` uses `extcodesize`.
  Files: `lib/openzeppelin-contracts-3.4.2/contracts/{math/SafeMath.sol,
  utils/Address.sol, token/ERC20/IERC20.sol, token/ERC20/SafeERC20.sol}`.
- FiatTokenProxy (2022): OpenZeppelin Contracts 3.1.0. `Address.isContract`
  uses `extcodehash`. File: `lib/openzeppelin-contracts-3.1.0/contracts/utils/Address.sol`.

Both sets were taken from the matching tags of
https://github.com/OpenZeppelin/openzeppelin-contracts and are identical to
the files in the Sourcify bundles. Their MIT `LICENSE` files sit next to them.

`foundry.toml` maps the single `@openzeppelin/contracts/` import prefix to the
right version with context remappings: files under `contracts/upgradeability/`
resolve to 3.1.0, everything else to 3.4.2. The Solidity files are untouched.

## Compiler settings

Taken from the verified metadata of both contracts (they match):

| Setting | Value |
| --- | --- |
| solc | 0.6.12+commit.27d51765 |
| optimizer | enabled, 10,000,000 runs |
| evmVersion | istanbul |
| metadata.bytecodeHash | ipfs |
| viaIR | off |
| libraries | FiatTokenV2_2 links `contracts/util/SignatureChecker.sol:SignatureChecker` |

The artifacts produced here do not pin the library address. FiatTokenV2_2's
`bytecode.object` contains the placeholder
`__$715109b5d747ea58b675c6ea3f0dba8c60$__` (first 17 bytes of
`keccak256("contracts/util/SignatureChecker.sol:SignatureChecker")`) at two
positions; `linkReferences` in the artifact lists them. A deployer must deploy
SignatureChecker first and substitute its address before deploying the
implementation. `vm.getCode` refuses unlinked artifacts, so read the JSON and
replace the placeholder instead.

## Rebuild

From the repository root:

```
forge build --root vendor/usdc
```

Artifacts land in `<repo>/out-usdc/` (cache in `<repo>/cache-usdc/`, both
gitignored):

- `out-usdc/FiatTokenProxy.sol/FiatTokenProxy.json`
- `out-usdc/FiatTokenV2_2.sol/FiatTokenV2_2.json` (unlinked, see above)
- `out-usdc/SignatureChecker.sol/SignatureChecker.json`

This is a standalone Foundry project rather than a profile of the root
`foundry.toml`. Forge resolves imports with the root `remappings.txt` first and
ignores remapping contexts when ordering candidates, so the root
`@openzeppelin/contracts/` entry would shadow the two versions vendored here.
A separate root sidesteps that without touching the main build.

## Result of the comparison (2026-10-14, forge 1.7.1)

Compared against `cast code` output from https://arb1.arbitrum.io/rpc and the
creation bytecode recorded by Sourcify, ignoring only the 53-byte CBOR metadata
trailer (`a264697066735822 1220 <32-byte ipfs hash> 64736f6c6343 00060c 0033`):

| Artifact | Compared with | Result |
| --- | --- | --- |
| FiatTokenV2_2 runtime (placeholder filled with 0x4e7d...3247) | code at 0x86E7...57B3 | identical, 23411 bytes + metadata |
| FiatTokenV2_2 creation | Sourcify creation bytecode | identical, 23514 bytes + metadata |
| FiatTokenProxy runtime | code at 0xaf88...5831 | identical, 1799 bytes + metadata |
| FiatTokenProxy creation | Sourcify creation bytecode minus the 32-byte constructor argument | identical, 2105 bytes + metadata |
| SignatureChecker runtime | code at 0x4e7d...3247 | identical except bytes 1..20, which solc fills with the library's own address at deploy time (call protection) |

The metadata hashes differ because they hash the source paths, which were
absolute paths on Circle's machines. That is the only difference.

## How mainnet Arbitrum USDC was set up

Read from the chain on 2026-10-14:

- `name()` "USD Coin", `symbol()` "USDC", `currency()` "USD", `decimals()` 6, `version()` "2"
- `masterMinter()` 0x8aFf09e2259cacbF4Fc4e3E53F3bf799EfEEab36
- `pauser()` 0x36e3b4db327d9e66F5aE5A0200DCdbEF0D2E240B
- `blacklister()` 0xAC5b4946A8C29Eafb42e1742b3AB82e6D5771329
- `owner()` 0xc7a599037fDa4Ff8029df9a042Af6053d061ebc9
- proxy constructor argument (from the creation tx): implementation 0x0f4fb9474303d10905ab86aa8d5a65fe44b6e04a, later upgraded to the V2_2 implementation above

Initialization order, all through the proxy and all from an address that is
not the proxy admin (AdminUpgradeabilityProxy routes admin calls to its own
functions and never to the implementation):

1. `initialize(string,string,string,uint8,address,address,address,address)` with
   ("USD Coin", "USDC", "USD", 6, masterMinter, pauser, blacklister, owner)
2. `initializeV2(string)` with "USD Coin"
3. `initializeV2_1(address)` with a lostAndFound address (receives any balance the token contract itself holds; nothing on a fresh deploy)
4. `initializeV2_2(address[],string)` with ([], "USDC")

Each step requires the previous one (`initialized`, then `_initializedVersion`
1, 2, 3). Minting afterwards: `configureMinter(address,uint256)` from the
masterMinter, then `mint(address,uint256)` from the minter.
