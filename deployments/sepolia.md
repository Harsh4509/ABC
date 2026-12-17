# sepolia

The Arbitrum Sepolia deployment partners use to test the gateway. It tracks `main`: after every merge into `main` it is upgraded to the new head, so the head of `main` is what runs here. The contracts are not verified.

Chain 421614, created 2026-10-20 at block 321029430. `sepolia.json` is the machine-readable registry the scripts read. The commit running now is the tag `deployed/sepolia`. Implementation addresses change with every upgrade, so they are not recorded here; `script/status.sh sepolia` reads them from each proxy's EIP-1967 slot.

Explorer: https://sepolia.arbiscan.io

## Contracts

| Contract | Proxy | ProxyAdmin |
| --- | --- | --- |
| MarketRegistry | `0xE40287FA0837e8AFf210B4Ee9BaEF8f8Bd790d68` | `0x6af75e6cBA6936D98Add3aDa264e0Cf4a0A18986` |
| PositionManager | `0xCC5dBc7ccd920121Fba36096c2f4248E63b904d7` | `0x43006572F11042EFcd61caB1b8E4592d13Bebe6A` |
| AccountManager | `0x376C9F90E8ec82C382A4bfD1bB6d906D7E9858f7` | `0xAae375C67062F290F432328C8BfAE9Cf2D30100a` |
| Margin | `0x2a1D34E23156d94052F7715Cb4D603346aFb9F53` | `0x6aB83D97B0D7b631Aa04b2579783208fe4fE0D06` |
| TradeExecutor | `0x81fC1E230DFE7727fBe4AcA7061C8169F1C7B629` | `0x1B5D2A395f96691e62997390dE37De0A460AA9ff` |
| LiquidationExecutor | `0x82dfe92f3954d2A52Ce2fCA6fcC34D4a70D06BE3` | `0x3D9a1E0A8a0d1CDb0987ddC4193Ee7796fbFb742` |
| AccountExecutor | `0x426b43E6f9D108333E52c8BBd962846748647d44` | `0x6b8093B44548E791e8d634aEAcC55cC3a0d93Bc3` |

Collateral is a mock of Circle's FiatToken (USDC, 6 decimals) at `0xb1E216C4871bA045344AA98A1d9533200bA371b3`.

## Accounts and roles

| Account | Address | Holds |
| --- | --- | --- |
| Deployer | `0x8046DD2bE5D79401DCEF0aEacf85159e89EaBb8A` | every ProxyAdmin, USDC master minter and owner, fee wallet |
| Operator | `0x088CC64A352Aa33887AD2634d5948d1A1A99bE24` | owner of all seven contracts, keeper, pricing signer, guardian, fee admin, fee setter, USDC minter |
| Vault | `0xd8B52239f0666A207460095c26fC9845d5295905` | vault account, seeded with 10,000,000 USDC |
| Smoke trader | `0x5feC451e5ee8a088164A3D17AB8d125335851198` | signs intents only |

Upgrades run locally with `script/reconcile.sh sepolia --broadcast` from the head of `main`, using the deployer key (upgrades) and the operator key (market listings, migrations) from the gitignored `.env.sepolia`. The hosted v3-demo keeper also runs on the operator key.

## History

When this deployment was created, the script left ownership with the deployer, and these steps ran by hand. The `owner` and `roles.minter` config fields now do the first two inside the deploy script.

1. `transferOwnership(operator)` on each of the seven proxies, sent by the deployer.
2. `configureMinter(operator, type(uint256).max)` on USDC, sent by the deployer.
3. The operator minted 10,000,000 USDC to the vault, and the vault called `depositFromVault`.
4. `SmokeTrade` ran with the operator as broadcaster. The deposit, open and close all passed.
5. Markets 30 to 34 (HYPE, DOGE, QQQ, VOO, USD/CNH) were appended to the config and listed later.
6. 2026-11-04: the build of `main` at `660e419` matched all seven live implementations byte for byte, and `deployed/sepolia` was set to it.
