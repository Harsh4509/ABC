# sepolia-staging

The internal Arbitrum Sepolia deployment. It tracks `stage`: after every merge into `stage` it is upgraded to the new head, and changes are tested here before a promotion carries them to `main` and sepolia. It shares no account, token or contract with sepolia. The contracts are not verified.

Chain 421614, redeployed fresh on 2026-11-13 at block 328793764 from `stage` at `3317975`. `sepolia-staging.json` is the machine-readable registry the scripts read. The commit running now is the tag `deployed/sepolia-staging`. `script/status.sh sepolia-staging` reads the current implementations from each proxy's EIP-1967 slot.

Explorer: https://sepolia.arbiscan.io

## Contracts

| Contract | Proxy | ProxyAdmin |
| --- | --- | --- |
| MarketRegistry | `0xbC2998baCa66ad5e4Ef73d3B6474D05ebD2630ef` | `0xC530c2271F707776022bFcBAfF28161742311040` |
| PositionManager | `0xf50F254749fCD25EE2DBA6D7A62b6eDcC6Cdad34` | `0x4e1FF7152771F27e7D60cB7905483D88099fcDa0` |
| AccountManager | `0xb151AaB8829a219Bc9699818DE96244543393151` | `0xe2db290aa140Ed8672B4b4903cf06543f07bbA16` |
| Margin | `0x60F1a7910eCe41213bbf845E37a2a1fB24496223` | `0x57898bE031D4aebaD363A9e9Ea3a34B27299029D` |
| TradeExecutor | `0x159491FC3b5529A728642901568D6b3e3422b43C` | `0x62B6736529a7321376503922025a238a94a0e1a1` |
| LiquidationExecutor | `0xD8D3e8f1D9a24C8Ba08e52Baf880333FF35AF0c5` | `0x01a139CfEEb29370461733668bF1BE98c5E382E7` |
| AccountExecutor | `0x129AC5673098F670c49Dd05c9416bf99D94aE149` | `0xA397ba2082f6F09cee9808Cd0CfEfe9df680d2a1` |

Collateral is its own mock of Circle's FiatToken (USDC, 6 decimals) at `0x252c91AFFF34b76903D5Db38FBf804666a392AB8`, built from `vendor/usdc`.

## Accounts and roles

| Account | Address | Holds |
| --- | --- | --- |
| Deployer | `0x2041f189Bfe07c42d36743272C82d91695756Ab1` | every ProxyAdmin, USDC master minter and owner, fee wallet |
| Operator | `0xCf3738aBD44F5e0A69fF162dDd4b242aAA4cC5b9` | owner of all seven contracts, keeper, pricing signer, guardian, fee admin, fee setter, USDC minter |
| Vault | `0x1B7cA3D51B1DCBEd0dDd4B3F2F503d39960cf541` | vault account, seeded with 10,000,000 USDC |
| Smoke trader | `0x970Ff5C2012162F6A23f177C50e7ef530f5554AE` | signs intents only |

Upgrades run locally with `script/reconcile.sh sepolia-staging --broadcast` from the head of `stage`, using the deployer key (upgrades) and the operator key (market listings, migrations) from the gitignored `.env.sepolia-staging`.

## History

1. 2026-11-10: `script/deploy.sh sepolia-staging --broadcast` from `main` at `ef55fd0`. It deployed and wired the seven proxies and the USDC mock, listed all 34 markets, gave the logic contracts to the operator and made it a USDC minter. The deploy cost about 0.001 ETH.
2. The operator minted 10,000,000 USDC to the vault, and the vault called `depositFromVault`.
3. `SmokeTrade` ran with the operator as broadcaster: deposit 10,000 USDC, open 0.1 BTC at 110,110, close. All passed.
4. 2026-11-13: `stage` at `3317975` broke storage layout against the live commit `77bdd9c`. AccountManager slot 16 went from `grants` (bool) to `delegations` (uint64), and TradeExecutor slot 101 went from `_nonces` to the `_lanes` structs. So the deployment was recreated with `ALLOW_REDEPLOY=true script/deploy.sh sepolia-staging --broadcast`, which deployed new proxies, ProxyAdmins and USDC mock. The old contracts and the old mock at `0x3AfB16888Fc9bc56f11974fE4F543A5A9C6d69ce` are abandoned. The deploy cost about 0.0007 ETH.
5. The vault was seeded again with 10,000,000 USDC, and `SmokeTrade` passed: deposit 10,000 USDC, open 0.1 BTC at 110,110, close.
