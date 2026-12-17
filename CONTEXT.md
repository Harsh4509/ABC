# Ostium V3 contracts

The V3 protocol contracts and the tooling that deploys and upgrades them.

## Deployments

**Deployment**:
One running copy of the V3 system on a chain: its proxies, collateral token, LP and role holders. A deployment is created once and afterwards only upgraded.
_Avoid_: environment, instance

**sepolia**:
The deployment on Arbitrum Sepolia that partners use to test the gateway. It tracks the `main` branch.
_Avoid_: main deployment, partner deployment, prod testnet

**sepolia-staging**:
The internal deployment on Arbitrum Sepolia. It tracks the `stage` branch and shares nothing with sepolia except the chain.
_Avoid_: stage deployment, staging environment

**Live commit**:
The commit whose build matches what a deployment runs right now.
_Avoid_: deployed version, current release

**Promotion**:
Merging `stage` into `main`, which carries everything tested on sepolia-staging to sepolia. It is the only way code reaches `main`.
_Avoid_: release, sync, hotfix

**Fresh deployment**:
Replacing a deployment with a new one at new addresses. Only a change that breaks storage layout or needs a new proxy calls for one.
_Avoid_: redeploy, reset

**Migration**:
A one-off, numbered change a plain upgrade cannot deliver, such as a reinitializer call, new wiring or a role change. It makes calls only. Each deployment applies each migration once.
_Avoid_: upgrade script, patch

**Dry run**:
A full simulation of a deployment's pending upgrades and migrations against its current on-chain state, with nothing sent.
_Avoid_: rehearsal, test deploy

## Roles

**Owner**:
The timelock. It owns every contract and every ProxyAdmin, so it upgrades, rewires contracts, adds keepers, signers and withdrawal payers, sets the bundle freshness and rotates the other roles. Ownership cannot be renounced.
_Avoid_: admin, governance, dev

**Security admin**:
The highest-threshold multisig, for critical calls that cannot wait for the timelock: lifting a halt, editing the halter list, adjusting accruals and setting the LP equity freshness.
_Avoid_: dev, emergency admin, guardian

**Risk admin**:
The manual multisig for market configuration: listing, status, risk params, the liquidation penalty, caps, size rules, the per-account market cap, the cancel delay and pausing deposits.
_Avoid_: gov, guardian, curator

**Operator**:
The automated caller for frequent operations: accrual pushes, splits, pausing markets and risk params before a market closes. It is trusted with every function it holds.
_Avoid_: manager, keeper, bot

Each contract stores its own copy of the three named roles and the owner sets them, so a rotation is one call per contract. One address may hold several roles, as on the testnets; the deploy config refuses that once a role is configured.

## Margin

**Margin ratio**:
One of IMR, MMR or BMR: a market's requirement written as a share of position notional. Always ordered BMR ≤ MMR ≤ IMR.
_Avoid_: margin fraction, threshold

**IMR**:
The initial margin ratio. Equity must cover it to open or add risk. It is the one margin ratio set directly, and it sets the market's maximum leverage as 1 / IMR.
_Avoid_: initial margin fraction, leverage setting

**Leverage cap**:
The fixed bounds on IMR, 1x to 500x leverage, so IMR is never above 100% or below 0.2%. Changing them takes an upgrade.
_Avoid_: max leverage param, IMR limit

**MMR**:
The maintenance margin ratio. Below it an account can be partially liquidated. Always IMR × MMR factor.
_Avoid_: liquidation threshold, maintenance fraction

**BMR**:
The backstop margin ratio. Below it the account is seized in full. Always IMR × BMR factor.
_Avoid_: backstop threshold, seizure ratio

**MMR factor**:
A market's MMR as a share of its IMR, from 0.1 to 1. The floor keeps maintenance from being set far below initial margin.
_Avoid_: MMR ratio, maintenance multiplier

**BMR factor**:
A market's BMR as a share of its IMR, from 0.05 up to the MMR factor. The floor keeps the backstop firing while the account still has equity.
_Avoid_: BMR ratio, backstop multiplier

## Pricing

**Quote**:
What the pricing engine signs for one market in a bundle: its mark, its exec price when the market is filled or reduced, its fx, its signed fill and its session.
_Avoid_: price entry, bundle entry, market price

**Quote currency**:
The currency a market's prices are in, such as yen for the Nikkei. Marks, exec prices and entry prices are in it; cash, margin and accruals are in USD.
_Avoid_: denomination, price currency

**fx**:
The USD value of one unit of a market's quote currency, signed in each quote. PnL and notional convert at the current quote's fx, never at the fx of the position's entry; a USD-quoted market's fx is one.
_Avoid_: rate, FX rate, conversion rate, quanto rate

**Signed fill**:
The size and side a quote's exec price was quoted for. A trade fills exactly it and a liquidation reduces by exactly it, so a liquidation plan is the set of quotes that carry one.
_Avoid_: fill size, keeper fill, reduction plan

## Positions

**Base units**:
A position's size at the listing scale: the stored size times 1e18 over its split snapshot. A split leaves it unchanged until the record's next settle, so open interest is kept in base units and is never rescaled.
_Avoid_: raw units, listing units, pre-split size

**Book**:
A market's open interest per side and its traders' unrealized price PnL in the quote currency, over its live position records, with the applied mark and fx it was last valued at. Every touch moves it, and the book value, by the record's footprint after minus before, so both always equal the records.
_Avoid_: aggregate, market totals, OI book

**Book value**:
The LP's unrealized value in USD over every market's book at the marks and fx last applied and the live accrual indices, kept as a running total that is exact after every touch and every push. Its freshness is whatever the applied marks' freshness is; the accrual term never lags.
_Avoid_: vault uPnL, LP PnL, T

**Accrual index**:
A market's cumulative cash per base unit on one side, positive crediting the holder. Funding, roll, borrow and dividend entries each add into it; nothing accrues between pushes. A position settles base units × (index − its snapshot).
_Avoid_: accumulator, tracker, financing index, dividend index, funding index

**Entry**:
One pushed charge to one market: a funding, roll, borrow or dividend amount, each with its own event carrying the index deltas it produced. Every amount is signed so that positive increases the holder's balance. Each kind is bounded by the market's accrual cap.
_Avoid_: accrual, charge, push (for the amount itself)

**Accrual cap**:
A market's bound on one entry of each kind, a fraction of a USD price: funding rate, funding markup and borrow rate against the entry's own USD price, roll and dividend against the applied mark in USD. Set at listing and by the risk admin, each under a global ceiling constant in the registry. A breach reverts the batch.
_Avoid_: fat-finger guard, limit, rate cap (for the struct)

**Funding**:
An entry that charges a rate times the unit's USD price to both sides with opposite signs, the rate being the long side's, plus a markup that reduces both sides.
_Avoid_: funding boundary, funding interval, financing

**Roll**:
A symmetric entry: one amount per unit added to the long index and subtracted from the short index.
_Avoid_: carry, rollover, futures roll

**Borrow**:
An entry on shorts only: a non-positive rate times the unit's USD price, added to the short index.
_Avoid_: borrow fee, short fee, financing, interest

**Dividend**:
An entry with one amount per unit per side, the long amount at least zero and the two amounts summing to at most zero.
_Avoid_: carry, distribution, yield

**Adjustment**:
A security admin correction to a market's accrual indices: a signed amount per side added to each index as is, with no split scaling and no accrual cap, tagged with the entry kind it corrects (or none) and a message for traders. Negating a past entry's emitted index deltas reverses it exactly. Only positions open across both the entry and the adjustment are made whole.
_Avoid_: correction entry, refund, override

**Applied mark**:
The mark and fx the registry holds for a market, the mark kept multiplied by the split factor of that moment, with its bundle timestamp. A touch priced against a bundle applies its own market's and a keeper push applies that of every market in its bundle; an older mark than the stored one is skipped together with its fx. Applying revalues the market's book, and the next touch is valued against it.
_Avoid_: pushed price, stored price, last mark

## LP equity

**Pricing round**:
The bundles a keeper pushed to LPEquity since the last one completed or was abandoned. It is complete once every listed market was counted, and it is abandoned when a bundle would stretch its timestamps past the window.
_Avoid_: batch, epoch, snapshot

**Freshness floor**:
The oldest bundle timestamp of the current round, once it is complete. Every applied mark behind the book value is at least this fresh, and a withdrawal needs it to be no older than max age.
_Avoid_: completeAt, round time, certification time

**LP equity**:
The LP account's ledger balance plus the book value, floored to wad. It is what the LP may withdraw against, down to zero even when that takes the LP account's balance negative, and it never gates a deposit.
_Avoid_: vault equity, vault NAV, pool value

## Sessions

**Session**:
A market's trading state, carried on every mark the pricing engine signs: open, closing or closed. It is a per-tick fact, not the listing lifecycle.
_Avoid_: market status, closed flag, market state

**Closing**:
The window before a close. The market still trades, liquidates and backstops, but its unrealized gains no longer fund new risk.
_Avoid_: pre-close, closing period, soft close

**Closed**:
A market in which nothing fills. Its legs are valued at the frozen mark and the live fx, their maintenance margin is held in the reserve, and their unrealized gains fund no new risk.
_Avoid_: frozen market, halted, paused

**Frozen mark**:
The last mark before a close, which the pricing engine keeps signing for as long as the market is closed.
_Avoid_: last-close price, stale mark, settlement price

**Reserve**:
The sum of the closed legs' maintenance margin, held aside while they are frozen and never seized by a backstop.
_Avoid_: closed MMR, held margin, frozen margin

**Free equity**:
Equity minus the reserve. The liquidation and backstop gates compare it against the open legs' thresholds.
_Avoid_: restricted equity, net equity, available equity

**Closed gains**:
The sum, leg by leg, of each closing or closed leg's positive price gain. Pending accrual is never part of it: it is determined cash the LP already owes and a realize settles it in any session, so it is spendable like the balance, whatever its sign. Adding risk and withdrawing count equity minus closed gains against the full-book IMR.
_Avoid_: frozen profit, unrealized closed profit, netted gains

**Realize**:
A trader-signed intent, executed by a keeper, that settles one position's pending cashflow into the subaccount's balance without touching its size. It needs no price bundle and is equity-neutral, so neither the session nor the margin state gates it; a paused market refuses it like a trade. Pinned to the position's epoch and revocable by invalidating its lane.
_Avoid_: claim, harvest, collect accruals, settle (for the intent)

## Halt

**Halt**:
A keeper door's state in which it refuses every keeper call, and also withdrawal payouts on the account door and the LP's withdrawals on the LP equity door. Each of the four doors (trade, account, liquidation, LP equity) halts on its own; halting all four stops the deployment. A halt is separate from a market's status or session and stays until the security admin lifts it.
_Avoid_: global pause, emergency stop, kill switch, freeze, lockdown

**Halter**:
An address allowed to halt a door. There are several, and the deploy makes each named role one. Only listed halters can halt, and none of them can lift a halt.
_Avoid_: pauser, guardian (a distinct role), emergency admin

## Commission

**Commission**:
What a trader pays on a fill: the fill's USD notional at the exec price times a rate. The keeper sets the rate and the recipients per operation, so tiers, discounts and partner pricing live off chain. Any fill can be charged, opening or closing, and so can a partial liquidation, out of the headroom the liquidation penalty leaves; a rate of zero charges nothing. A backstop liquidation, a force close and a dust close pay none.
_Avoid_: fee, trading fee, opening fee, base fee

**Maximum commission rate**:
The highest rate a signer accepts on any fill of an intent. It is part of the signed intent, so the keeper can charge less but never more.
_Avoid_: fee limit, slippage on fees

**Commission cap**:
A market's ceiling on the rate, set by the risk admin. It may not exceed 0.5%, nor the market's MMR, so a reduce filled at mark always frees at least as much margin as its commission costs. A reduce filled worse than mark can still be refused for an account just above its MMR line, because the margin gate counts the spread as lost equity; the keeper can charge less to let it through.
_Avoid_: base fee, max fee

**Commission share**:
One recipient's part of a commission, as a fraction of it. A commission's shares sum to 100% and name at most four recipients. Each is paid on its main account in the same transaction.
_Avoid_: rebate (paid off chain, never a share), fee split

**Commission recipient**:
A master named in a commission share: Ostium's treasury, a partner, a builder or a referrer. Any master with an open account can be paid, except the LP. The keeper chooses the recipients, so a compromised keeper could redirect commission; the rate is still bounded by the cap and, on a trade, the trader's signed maximum.
_Avoid_: fee wallet, fee account
