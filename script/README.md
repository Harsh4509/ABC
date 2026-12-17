# Deploying V3

A deployment is one running copy of the system: eight proxies, a collateral token, an LP and the role holders. Each has a name, and the name picks its config (`script/config/<name>.json`), its registry (`deployments/<name>.json`) and, for the testnets, the branch it runs.

| Deployment | Chain | Branch | Who uses it |
| --- | --- | --- | --- |
| `sepolia` | Arbitrum Sepolia | `main` | partners testing the gateway |
| `sepolia-staging` | Arbitrum Sepolia | `stage` | internal testing |
| `anvil` | local | none | the deploy tests and local runs |

A deployment is created once. After that it is only upgraded, and the proxies keep their addresses. The one exception is a change that breaks storage layout, which needs a fresh deployment (below).

## Deploying

Each testnet deployment runs the head of its branch. Merging does not deploy: after a merge, whoever merged deploys from their machine.

```
git checkout main && git pull
script/reconcile.sh sepolia --broadcast           # or: stage and sepolia-staging
```

`--broadcast` refuses to run unless the tree is clean and HEAD is the remote head of the deployment's `branch` (from its config). It fetches the remote `deployed/<name>` tag, dry runs, sends, then points the tag at HEAD, pushes it, and prints the live implementations. If it fails partway, run it again: the next plan holds whatever is still pending.

Code reaches `main` only by promotion. Features merge into `stage` and get deployed to sepolia-staging. A `stage` → `main` PR then carries them to `main`, and its merger deploys sepolia. Promotion PRs use merge commits, not squash, so `stage` and `main` keep one history.

`.github/workflows/deploy.yml` holds no keys. It runs two checks:

- **Dry run**, on every PR into `main` or `stage`. It runs the test suite on the via-IR build, then simulates the upgrade the merge would cause against the deployment's current state. It fails on a failing test, a storage-layout break and anything else that would revert.
- **Promotion source**, on PRs into `main`. It fails unless the PR comes from `stage`.

### What a run does

`script/reconcile.sh` runs `script/Reconcile.s.sol`, which plans and executes in one forge process:

1. **Upgrades.** For each of the eight contracts it compares the runtime bytecode built from this checkout with the live implementation's code. The build has no metadata hash, so equal bytecode means equal source. Only the contracts that differ get upgraded. A merge that touches only tests or docs sends nothing.
2. **Migrations.** Files in `script/migrations/` that the live commit does not contain run once, in order (below).
3. **Markets.** Config entries beyond the registry's `nextMarketId` get listed.

Every storage-layout validation runs before the first transaction, against the build of the live commit (`deployed/<name>`), so a break leaves the deployment untouched. Renaming a variable or struct member passes; moving a slot or changing its type is a break.

Everything else in the config, such as risk parameters and commission caps of listed markets and role holders, is set once at deploy time. Change it on chain by hand (`cast send`) and mirror it in the config.

### Other commands

```
script/reconcile.sh sepolia            # dry run, no keys
script/status.sh sepolia               # live commit and implementations, as Markdown
```

These work from any checkout. Run `git fetch --tags --force` first so the local `deployed/<name>` tags match the remote.

### Keys

Each deployment's keys live in its own gitignored file, `.env.sepolia` or `.env.sepolia-staging`: `DEPLOYER_PRIVATE_KEY` owns the eight ProxyAdmins and sends upgrades, and `OPERATOR_PRIVATE_KEY` owns the eight logic contracts and sends migrations. Market listings go out from the registry's risk admin, which is the operator key on both testnets; a deployment with a separate risk admin needs that key passed to the run as well. Both files also hold the LP and smoke-trader keys. `.env` holds the shared settings such as RPC URLs; the wrappers never read a key from it. Variables already set in the shell win over both files.

The hosted v3-demo keeper also sends from the sepolia operator key, so a deploy that lists markets or runs a migration can collide with it on a nonce. The keeper retries; re-run the deploy if it was the one that failed.

## Migrations

A migration is a one-off change a plain upgrade cannot deliver: a reinitializer call, new wiring, a role change. Add it in the same PR as the code that needs it:

```
script/migrations/0001-reinit-margin.s.sol    contract Migration0001 is Migration
```

The four digits set the order, and the contract name repeats them. `migrate(Deployment)` sends its own transactions inside `vm.startBroadcast(owner(d))` or `vm.startBroadcast(proxyAdminOwner(d))`. It runs after the same run's upgrades and in the same simulation, so the PR's dry run exercises it against the upgraded code. If a broadcast fails halfway the migration can run a second time, so check on-chain state before acting where that matters.

A deployment has applied a migration once its live commit contains the file. A fresh deployment therefore starts with every existing migration applied. Never edit or renumber a migration that has run.

Migrations make calls only. A new contract needs a new proxy, whose address the pipeline cannot commit, so it needs a fresh deployment like a layout break.

## LP equity

`LPEquity` is the LP's only way out. Keepers push signed bundles of marks with `pushMarks`. A round completes once every listed market has a mark from inside `lpEquityWindow`, and the LP can then call `withdraw` against its equity until the round is `lpEquityMaxAge` old. The LP deposits straight into `AccountManager` with `depositFromLP` and never goes through this door.

The LP cannot trade. `AccountManager` refuses to open a subaccount for it, every trade needs one, and `setLP` refuses an address that has ever opened a subaccount.

## Fresh deployments

Needed to create a deployment, and after a change that breaks storage layout. The PR's dry run fails with "needs a fresh deployment of <name>". The flow keeps the PR blocked until the new deployment exists, so the branch never holds code its deployment cannot run:

1. Fund the deployer, operator and LP of the deployment. The deploy costs about 0.003 ETH on Arbitrum Sepolia.
2. On the PR branch, with a clean tree:

   ```
   script/deploy.sh sepolia-staging                    # dry run
   ALLOW_REDEPLOY=true script/deploy.sh sepolia-staging --broadcast
   ```

   `ALLOW_REDEPLOY` is needed only when the registry already exists. The script deploys and wires everything, LPEquity included, lists every market, hands the named roles to their configured holders and ownership of the logic contracts to the configured `owner`, adds `roles.minter` to the mock USDC, writes `deployments/<name>.json` with its `startBlock`, and points `deployed/<name>` at HEAD and pushes it.

3. Seed the LP. The LP key signs the deposit itself:

   ```
   set -a; source .env; source .env.sepolia-staging; set +a
   DEPLOYMENT=sepolia-staging TO=$LP_ADDRESS AMOUNT_USDC=10000000 FOUNDRY_PROFILE=deploy \
     forge script script/Faucet.s.sol --rpc-url $ARBITRUM_SEPOLIA_RPC_URL --private-key $OPERATOR_PRIVATE_KEY --broadcast
   DEPLOYMENT=sepolia-staging AMOUNT_USDC=10000000 FOUNDRY_PROFILE=deploy \
     forge script script/LPDeposit.s.sol --rpc-url $ARBITRUM_SEPOLIA_RPC_URL --private-key $LP_PRIVATE_KEY --broadcast
   ```

4. Run the smoke trade (below).
5. Update `deployments/<name>.md` and commit both registry files into the PR. The dry run now finds nothing to do, and the PR can merge.
6. After the merge, run `script/reconcile.sh <name> --broadcast` from the branch head. It sends nothing and moves the tag onto the branch.

For a layout break on a promotion, sepolia-staging gets its fresh deployment on the `stage` PR first. sepolia gets its own when the promotion PR hits the same failure. Tell partners before sepolia's addresses change.

## Config conventions

Fractions are parts per million, so `imrPpm: 24000` is 2.4%. The loader converts to the 1e18 scale the registry stores and refuses anything above 100%. A market sets IMR directly and MMR and BMR as shares of it: `mmrFactorPpm: 500000` makes MMR half of IMR. IMR must be between 2000 and 1000000 (500x to 1x leverage), `mmrFactorPpm` between 100000 and 1000000, and `bmrFactorPpm` between 50000 and `mmrFactorPpm`. The loader checks these bounds, the same ones the registry enforces, before anything is broadcast. OI caps are whole USD. The accrual caps bound one pushed entry of each kind as a fraction of the mark: `maxFundingRatePpm`, `maxFundingMarkupPpm` and `maxBorrowRatePpm` against the entry's own mark price, `maxRollPpm` and `maxDividendPpm` against the market's stored mark. The loader refuses a cap above the registry's ceiling. The entries themselves are pushed by the operator after listing.

`admin` owns the ProxyAdmins, so it is the only address that can upgrade. `owner` gets the eight logic contracts at the end of the deploy. Zero `owner` means the same as `admin`, and zero `admin` means the deployer. The testnets keep the ProxyAdmins with the deployer and give the logic contracts to the operator key.

`roles.securityAdmin`, `roles.riskAdmin` and `roles.operator` hold the named roles on all eight contracts. The security admin lifts halts, edits the halter list, adjusts accruals and sets the LP equity freshness. The risk admin lists markets and sets market configuration. The operator pushes accruals and splits, pauses markets and sets risk params before a market closes. A zero role means the owner holds it, which is the testnet setting, so one key runs everything there. The loader refuses a config where two configured roles, or a role and the owner, share an address. The deployer holds every role while it wires and lists markets, then hands them over before it hands over ownership. To rotate a role later, the owner calls `setSecurityAdmin`, `setRiskAdmin` or `setOperator` on each of the eight contracts, and the security admin swaps the old holder's halter entry with `setHalter`.

Each market also sets `stepSize` and `minSize`, as decimal strings in base units: `"stepSize": "0.00001"` for BTC is 1e13 on chain. `minSize` must be a multiple of `stepSize`. The shipped configs use the power of ten nearest $1 of notional as the step and ten steps as the minimum. Signed sizes must sit on the step, and `closeDust` closes positions below the minimum. Change them on chain with `setSizeRules` from the risk admin.

`params.maxBundleAge` is the oldest a signed price bundle may be on the trade, liquidation and LP equity doors. `params.cancelDelay` is how long a trader's lane cancel waits on the trade door, so a fill the keeper priced before the cancel can still land. `params.lpEquityWindow` is the widest spread of bundle timestamps in one LPEquity round, and `params.lpEquityMaxAge` is the oldest a complete round may be when the LP withdraws. All four are seconds.

Market entries are append-only. Entry `i` is market id `i + 1`, and Reconcile relies on that to work out what is already on chain. To change the risk params of listed markets, call `setRiskParams` on the registry from the risk admin or operator key with `cast send`. It takes an array of `(marketId, imr, mmrFactor, bmrFactor)` entries, so one call covers every market that closes together; editing a config entry changes nothing on chain.

`roles.halters` lists extra addresses that may halt an executor door, such as outside monitors. The deploy also makes the security admin, the risk admin and the operator halters. Only listed halters can halt, and only the security admin can lift a halt. Each of the four doors (`TradeExecutor`, `AccountExecutor`, `LiquidationExecutor`, `LPEquity`) halts on its own: `halt()` from a halter makes every keeper call on that door revert with `Halted` until the security admin calls `unhalt()`. On the account door it also stops withdrawal payouts, which come from the timelock and not from a keeper. On `LPEquity` it stops mark pushes and LP withdrawals. Stopping the deployment is `halt()` on all four, batched from the Safe or sent back to back from an EOA. Halt the trade and liquidation doors together unless you have a reason not to, since a trader who cannot close but can be liquidated is the usual complaint. `invalidateLane` stays open through a halt on both the trade and account doors, so traders can still cancel.

Withdrawals pay out through an OpenZeppelin `TimelockController` that the deploy creates and records as `withdrawalTimelock` in the registry. It is a plain contract, not a proxy. A WITHDRAW intent only requests a withdrawal: the amount leaves the main balance and waits in escrow under an id, the EIP-712 digest of the signed intent. To pay it, a proposer schedules `executeWithdrawal(id)` on `AccountExecutor` through the timelock, one operation per withdrawal, with the id as the salt and no predecessor. `roles.approvers` are the proposers, meant to be one Safe whose signers check each request independently. `roles.rejecters` are the cancellers, and each one can cancel a scheduled payout on its own until it runs. Proposers can cancel too. `params.withdrawalDelay` is how many seconds the timelock holds a payout before it is ready. Execution is open to anyone, so once a payout is ready any address can run it, and an executor can run several in one transaction. Empty role lists mean the deployer. The admin role goes to `admin`, which can grant and revoke roles directly, so a compromised rejecter key cannot cancel its own removal. `AccountExecutor` only accepts payouts from its withdrawal payers, which the owner sets with `setWithdrawalPayer`. The deploy makes the timelock the only withdrawal payer. A cancelled request stays escrowed. To overturn a false rejection, deploy a second timelock without the rejecters as cancellers, make it a withdrawal payer, and schedule the same id there. A rejection that stands means something was exploited, and the funds stay escrowed until an upgrade settles them. A halt on the account door stops payouts as well as new requests. A payout that hits the halt reverts and stays ready in the timelock.

`test/deploy/DeployConfig.t.sol` loads every shipped config, checks it against the registry's bounds, and checks that sepolia-staging shares no account with sepolia, so a bad edit fails `forge test` instead of a broadcast.

## Setup

```
npm ci                           # @openzeppelin/upgrades-core, the validator
forge build --root vendor/usdc   # only needed when the config deploys the mock USDC
cp .env.example .env             # RPC URLs; keys go in .env.<deployment>
```

Node 24 and jq are in the nix shell. The scripts run under `FOUNDRY_PROFILE=deploy`: ffi, AST and build info for the validator, and `via_ir` for the bytecode that ships. The wrappers run `forge clean` first, because stale build info makes the validator see duplicate contracts. They then run the test suite on that build, outside `test/deploy`, and stop if a test fails. Development and the main CI job stay on the faster legacy pipeline.

## Implementation rules

Every implementation's `constructor() { _disableInitializers(); }` carries `@custom:oz-upgrades-unsafe-allow constructor`, and parent initializers are called in linearized order. The validator requires both; keep them in new versions.

## Smoke trade

`SmokeTrade.s.sol` runs one full trade on a deployed system. It is the quickest way to prove an environment works before pointing a frontend at it. It mints USDC to a trader, opens a cross subaccount and deposits through the account door, opens 0.1 BTC through the trade door against a bundle signed by the pricing signer, and closes it at a slightly higher mark. The broadcaster plays keeper, pricing signer and USDC minter, which on the testnets is the operator. The trader key only signs intents. On a fork whose latest block is old, send any transaction first so the bundle timestamp lands inside `maxBundleAge`.

```
set -a; source .env; source .env.sepolia; set +a
DEPLOYMENT=sepolia FOUNDRY_PROFILE=deploy forge script script/SmokeTrade.s.sol \
  --rpc-url $ARBITRUM_SEPOLIA_RPC_URL --broadcast
```

It signs and sends with `OPERATOR_PRIVATE_KEY` and `TRADER_PRIVATE_KEY` from the env file. `MARKET_ID`, `MARK`, `POSITION_SIZE` and `DEPOSIT_USDC` override the defaults (BTC, 110,000, 0.1, 10,000 USDC).

`lib/IntentSigning.sol` holds the off-chain hashing for trade intents, account intents, price bundles and the USDC permit. A backend or frontend signing the same objects can check itself against it.

## Files

- `Deploy.s.sol` creates a deployment; `Reconcile.s.sol` upgrades one to this checkout; `Faucet.s.sol`, `LPDeposit.s.sol`, `SmokeTrade.s.sol` seed and exercise one.
- `deploy.sh`, `reconcile.sh`, `status.sh` wrap them (profiles, clean builds, reference layout, signer rules). `lib/common.sh` and `lib/reference-build.sh` are shared by the wrappers.
- `lib/DeployConfig.sol` loads and validates a config; `lib/DeploymentRegistry.sol` reads and writes `deployments/<name>.json`; `lib/CircleUsdc.sol` deploys and links the USDC copy; `lib/IntentSigning.sol` signs intents, bundles and permits off-chain.
- `migrations/Migration.sol` is the base of every migration.
- `deployments/anvil.json` is gitignored.
