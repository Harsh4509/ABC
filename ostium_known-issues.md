# Ostium - Known Issues

_29 confirmed findings from the prior triage. Reporters anonymized._

_Severities are AI-assigned and do not set the severity of a similar finding of your own - known issues are triaged separately during judging and may land at a different severity._

---

#### H-01: An in-flight pre-split LP mark push lands after pushSplit, overstates LP equity by the split ratio and lets the LP withdraw collateral that backs user deposits
**Location:** `MarketRegistry:_applyMark:614-633`  
**Severity:** High | **Confidence:** 85%

**Root Cause:**
A split changes only the unit of a market's positions and prices, so a price signed under the old unit must not be applied under the new one. The audit brief accepts that bundles do not commit to a split factor because splits are pushed while the market is closed, keepers discard pre-split bundles, and the pricing service signs the new scale only once the split is on chain. None of this covers a push already broadcast: the LP door applies CLOSED quotes, a keeper cannot recall a sent transaction, and the bundle was signed correctly before the split.

```solidity
// MarketRegistry.sol:_applyMark:620-622
if (mark.timestamp < marketState.markAt) return false;

uint192 newMarkValue = (mark.price * marketState.splitFactor).toUint192();
```

```solidity
// LPEquity.sol:withdraw:141-145
int256 equity_ = equity();
uint256 cap = _withdrawable(equity_);
if (amount > cap) revert ExceedsWithdrawable(amount, cap);

accountManager.withdrawFromLP(amount);
```

The brief also lets the LP withdraw up to its equity; that assumes the equity is correct, and here it is wrong by the split ratio.

**Impact:**
With the sepolia release parameters, a 10:1 NVDA/USD split against $900,000 of net trader short exposure overstates LP equity by $8.1M. An LP with $5.0M of real equity can withdraw all $5.41M held by AccountManager, leaving all $410,000 of user deposits unbacked and their withdrawals unpayable. The window is narrow (stale push after the split, LP withdrawal before the next pushMarks and within 300 s) and the LP is trusted, so High rather than Critical.

**Exploit Path:**
**Preconditions:** A pushMarks bundle signed before a split lands after it, within maxBundleAge (300 s) and not older than markAt, and covers every listed market. The market has net short (forward split) or net long (reverse split) exposure, and the LP withdraws more than its fair equity before the next pushMarks or the round's 300 s expiry.

Setup (sepolia release: maxBundleAge = lpEquityMaxAge = 300 s): the LP deposited $5,000,000. User deposits total $410,000: A $100,000, B $250,000, C $60,000; C's deposit is the margin for a 5,000 NVDA short at $180 ($900,000, the only open interest) and is counted once. NVDA is CLOSED at $180, split factor 1.

1. At T a keeper broadcasts a full pushMarks bundle with NVDA at $180.

2. At T+2 s pushSplit(NVDA, 10e18) lands; split factor 10, markValue still $180.

3. At T+3 s the bundle lands and stores $180 × 10 = $1,800. pnlDelta = −5,000 × $1,620 = −$8,100,000, so LP equity = $5,000,000 + $8,100,000 = $13,100,000 and the round completes.

4. free = $5,410,000; the LP withdraws it. AccountManager holds $0, the LP balance is −$410,000.

5. The next push at $18 stores $180 and reverses the gain. A's $100,000 withdrawal reverts with InsufficientLiquidity: all $410,000 of user deposits are unbacked. (In a 2:1 split with $5,160,000 of user deposits, the shortfall is $900,000, 17.4%.)

**Recommendation:**
```solidity
// MarketRegistry: ++basisEpoch[marketId] in pushSplit, pushDividend and pushRoll
// PriceLib.hashBundle: each quote hash commits to its market's epoch
if (epochs[i] != 0) hashes[i] = keccak256(abi.encode(hashes[i], epochs[i]));
// PricingBase._verifyBundle: epochs[i] = marketRegistry.basisEpoch(bundle.quotes[i].marketId)
```

LP defence in depth:

```solidity
// pushMarks, for every quote (applied or skipped):
// if (timestamp >= lastSessionAt[px.marketId]) {
//     lastSession[px.marketId] = px.session; lastSessionAt[px.marketId] = timestamp;
// }
// withdraw() and withdrawable():
uint256 cap = _withdrawable(equity() - _closedBookGains());
// _closedBookGains(): sum over listed markets with lastSession != OPEN of the
// positive LP share CashLib.toUsd(-unrealizedPnl, fx) / BOOK_SCALE
```

---

---

#### H-02: Pre-split price bundles stay valid for maxBundleAge after a split, letting an in-flight backstop overstate LP equity
**Location:** `src/LiquidationExecutor.sol:backstopLiquidate:110-151`  
**Severity:** High | **Confidence:** 80%

**Root Cause:**
Bundle prices are valid only at the split scale in force when signed, so after pushSplit every door should reject earlier bundles; _verifyBundle checks only signature and age, so they remain usable for maxBundleAge.

The audit brief's known behaviour section describes the gap and relies on three mitigations: splits are pushed only while the market is closed, keepers discard pre-split bundles, and the pricing service signs the new scale only once the split is on chain. None covers a transaction already in flight: the last OPEN bundle is still fresh when a split is pushed shortly after the close, and a keeper cannot discard a bundle inside a submitted transaction. Keeper-built doors carry no trader intent, and resting orders fill on the bundle current when they trigger, so the 5-30 s validity window of market orders bounds neither.

On the backstop door the wrongly scaled loss becomes debt that a CLOSED leg keeps from being written off, and LPEquity counts the matching credit until that market reopens. On the force-close door the stale price is paid out in cash, since a wound-down market can only be swept on an OPEN quote.

**Impact:**
A backstopLiquidate already submitted on the last OPEN bundle cannot be discarded by the keeper; if it lands after a 10:1 NVDA split, it closes a $900,000 short at the pre-split mark and credits the LP $8.69M where the fair loss is $59,000. Because the account keeps a leg in a CLOSED market, the trader's $8.63M debt is not written off and LPEquity reports about $13.69M instead of about $5.06M. An LP withdrawal against the reported amount takes all USDC held by AccountManager, leaving user deposits unbacked once the CLOSED market reopens and the debt is written off against the LP. The force-close door reaches the same order of magnitude ($8.91M paid in cash at the NVDA open-interest cap after a 10:1 split), and the trade door up to about $9M across resting orders after a 1:10 reverse split, depending on the partial fills the pricing service signs.

**Exploit Path:**
**Preconditions:** A split is pushed within maxBundleAge (300 s) of the market's last OPEN bundle, i.e. shortly after a session close. A keeper-built backstopLiquidate or force close on that bundle is included after the split (keeper retry, batching or sequencer backlog), or a resting order fires on it. Intent expiry does not bound keeper-built calls or resting orders. For the backstop impact, the account holds a leg in a market CLOSED at that moment, and the LP withdraws its reported withdrawable equity before that market reopens. The force-close impact needs only a market wound down (PAUSED or REDUCE_ONLY) into that close.

Setup (sepolia): maxBundleAge 300 s; NVDA IMR 3%, BMR 0.525%. LP $5,000,000; two users hold $100,000 and $250,000. A trader with $60,000 holds 1 JP225 (CLOSED, ~$260) and is short 5,000 NVDA at $180.

Step 1 (T): NVDA prints $191.80 OPEN in bundle B. Loss 5,000 x $11.80 = $59,000, equity ~$1,000 < BMR 0.525% x $959,000 = $5,035: BACKSTOP. The keeper submits backstopLiquidate(account, B).

2. NVDA closes at T+1; a 10:1 split is pushed at T+61; new-scale prices ($19.18) are signed from T+91.

Step 3 (T+101): B (101 s old) is accepted. The leg is rescaled to 50,000 short at $18 and closed at $191.80: loss 50,000 x $173.80 = $8,690,000 (fair: 50,000 x $1.18 = $59,000).

4. trader balance $60,000 - $8,690,000 = -$8,630,000, not written off (JP225 leg open). LP account $13,690,000; LPEquity ~$13.69M vs fair ~$5.06M ($5M + the $59,000 loss + the ~$1,000 a correct backstop would seize).

5. AccountManager holds $5,410,000 (LP $5,000,000 + users $350,000 + trader $60,000). The LP withdraws all of it.

6. at JP225 reopen the debt is written off: $13,690,000 - $5,410,000 - $8,630,000 = -$350,000. The users' $350,000 of deposits is unbacked; over a weekend closure, new deposits are exposed too (up to $8.63M).

Force-close door: a force close of a wound-down NVDA market built on the last OPEN print ($180) that lands after a split of ratio r settles each position at r times its value, moving (r - 1) x N x $180 in cash. With 5,500 shares, just under the $1,000,000 NVDA open-interest cap at $180, 10:1 credits a long 9 x 5,500 x $180 = $8,910,000; with the LP's $5,000,000 and $1,000,000 each from the long and an idle user, the long can withdraw all $7,000,000 held by AccountManager while NVDA is closed; a short on the other side loses all its collateral. 2:1 at the cap pays $990,000. A 1:10 reverse split runs the other way: shorts at the cap gain 0.9 x 5,500 x $180 = $891,000, the long loses all of its $100,000 collateral, the LP loses $891,000 - $100,000 = $791,000, and delisting makes it final. If a swept short also holds a CLOSED leg, its loss beyond collateral stays as debt, so on a balanced book LPEquity shows no change: with 10:1, 1,000 shares per side, $50,000 of short collateral and $2,000,000 of idle deposits, the long receives $1,620,000 and, after the LP withdraws its reported $5,000,000, depositors are short $1,570,000 when the closed market reopens. Without the closed leg, depositors are paid in full.

Trade door, both directions: market orders carry a 5-30 s validity window, but resting limit, stop, stop-loss and take-profit orders stay valid until they trigger (validUntil may be 0; GTC orders carry their remainder), so one firing on the last OPEN bundle is bounded only by maxBundleAge. After 10:1, such a sell (an order that allows partial fills) fills new shares at $180: the LP pays $162,000 per 1,000 shares ($891,000 for 5,500 if that side of the book is otherwise empty), and the limit does not stop it because it is rescaled while the signed exec price is not. An honest resting stop buy that allows partial fills pays $180 for $18 shares (-$162,000 per 1,000). A leveraged buyer needs no second market: with $10,000 of collateral the 1,000-share buy carries $152,000 of debt beyond collateral, which stays open while NVDA, its only leg, is CLOSED and which LPEquity counts; if the LP withdraws more than about 97% of its reported $5,162,000, depositors are short by the excess. After 1:10, a partial fill, signed by the pricing service, of at most a tenth of a resting buy prices $1,800 shares at $180: 550 of 5,500 take 550 x $1,620 = $891,000 from the LP. The open-interest cap is checked at the stale price, so it sees a tenth of each fill: ten resting buys of 5,500 shares on separate accounts, each partially filled 550 at $180, take 10 x 550 x $1,620 = $8,910,000, more than the LP's $5,000,000, so $3,910,000 of depositors' USDC is paid out at reopen without any LP withdrawal. This needs the pricing service to sign partials of at most a tenth of each order, as a pro-rata split of the cap's headroom does once triggered demand exceeds ten times that headroom.

The same window also mis-sizes the backstop's closed-leg reserve, and an in-flight multi-leg liquidation plan moves at most leg x (1 - 1/r) between trader and LP, bounded by the account's liquidation band.

**Recommendation:**
Bind a per-market basis epoch into each quote's signed hash and check it in the shared bundle check:
```solidity
// MarketRegistry: ++basisEpoch[marketId] in pushSplit, pushDividend and pushRoll
mapping(uint16 marketId => uint64) public basisEpoch;
// PricingBase._verifyBundle: recover against the current epochs, so a bundle signed
// before a push no longer recovers to an allowed signer
for (uint256 i; i < epochs.length; ++i) epochs[i] = marketRegistry.basisEpoch(bundle.quotes[i].marketId);
address signer = PriceLib.recover(bundle, PriceLib.domainSeparator(address(marketRegistry)), epochs);
// PriceLib.hashBundle: each quote hash commits to its epoch
if (epochs[i] != 0) hashes[i] = keccak256(abi.encode(hashes[i], epochs[i]));
```

---

---

#### H-03: Dividend or roll pushed out of step with the ex-dividend or next-contract price misstates LP and trader equity, and can liquidate either side
**Location:** `src/MarketRegistry.sol:pushDividend:312-330`  
**Severity:** High | **Confidence:** 80%

**Root Cause:**
When a dividend or roll is charged through the accrual index, the market's value should move to the ex-dividend or next-contract price at the same time.

`src/MarketRegistry.sol:pushDividend:312-330` (and `pushRoll:275-289`) settle the payment into the book at once through `src/MarketRegistry.sol:_settleBook:680-683`:
```solidity
if (accrualGain != 0) bookValue -= accrualGain;
```

The mark changes only in `src/MarketRegistry.sol:_applyMark:614-633`, which stores whatever mark the next bundle signs; while the market is closed, that is the frozen close. `src/LPEquity.sol:equity:167-170` adds bookValue to the LP's balance, and `src/LPEquity.sol:withdraw:134-147` pays out against it. On the trader side, `src/Margin.sol:_accumulateLeg:226-252` adds the pending accrual at the frozen mark and leaves it out of closedGains, so `src/Margin.sol:withdrawable:124-133` releases it.

On the paying side, the debit enters equity at once while the frozen mark is unchanged, and the state check compares free equity net of the closed legs' reserve against the open legs' BMR:

`src/Margin.sol:state:166-202`
```solidity
s.freeEquity = s.equity - s.reserve.toInt256();
...
else if (s.freeEquity >= s.bmrOpen.toInt256()) s.state = MarginState.LIQUIDATABLE;
else s.state = MarginState.BACKSTOP;
```

`src/TradeExecutor.sol:_applyFunding:720-726` refuses any funding in BACKSTOP, and `src/LiquidationExecutor.sol:backstopLiquidate:110-151` seizes the balance above the reserve after closing the open legs.

**Impact:**
While the market is closed, LPEquity.equity() overstates the LP by D × the paying side's net open interest. An honest LP that withdraws its reported equity in that window takes value the open hands back to traders, and depositors bear the shortfall: with a $999,900 NVDA net short and a 1% dividend, an idle depositor's $100,000 withdrawal is $9,999 short. A 1% JP225 roll (¥400 at fx 0.0065 = $2.60 per unit) against a 19,230-unit net short at the $5M cap overstates LP equity by $49,998, and capped events on six markets at their OI caps in one closed window by $697,753 (shorts paying 1% rolls on WTI, 71,000 × $0.70 = $49,700, BRENT, 67,000 × $0.74 = $49,580, and JP225, $49,998, and 5% dividends on US500, 830 × $300 = $249,000, GER40, 231 × €1,000 × 1.08 = $249,480, and NVDA, 5,555 × $9 = $49,995).

Longs can withdraw the credited dividend against the frozen mark when it exceeds the market's IMR fraction: a $900,000 NVDA long (5,000 at $180) on a $28,000 deposit realizes a capped 5% dividend ($45,000) and withdraws $46,000 down to IMR; at the $171 ex-dividend open its equity is −$18,000, which the LP absorbs as bad debt.

The paying side's debit counts in full at once while the frozen mark gives nothing back. With the higher BACKSTOP threshold that applies while a leg is closed (reported separately), this puts a solvent cross account with a 24/7 leg into BACKSTOP on a fresh bundle: margin-in and reduce intents are refused, and the backstop seizes everything above the closed legs' reserve, ignoring the pending debit (the backstop's handling of closed legs is reported separately). The ex-dividend open cancels the debit, so the seizure is a pure loss to the LP: $13,318 (47% of equity) for a $999,900 NVDA short with a 10.5 BTC long on a 1% dividend, and $26,863 for a $5M JP225 short on a 0.5% dividend. Smaller dividends cause an ordinary liquidation instead, costing the penalty and commission on the open leg (about $3,500). A roll pushed while a futures market is closed, for example in the daily break, does the same to the side that pays it (longs in contango, shorts in backwardation) if the pricing service reopens on the next contract: a $4.9M WTI long with a 10-BTC leg and $100,000 of equity loses the $26,500 above its reserve to a 0.5% roll.

In the opposite order, a push that lands after the ex-dividend open lets the first print mark the long side down before the credit, so a long that was sound at the close can be liquidated on a fresh, honest bundle; the units closed before the push never receive the dividend, and the LP keeps it. A 12,400 HYG long (MMR 1%, BMR 0.35%) with $10,315 of equity at a $79.23 close (1.05% of notional) opens $0.38 lower, at $78.85, below maintenance; the smallest restoring liquidation sells 5,293 units, which miss the $0.38, so the trader ends $2,011 (19.5% of equity) worse off and the LP gains it. Below BMR the account is backstopped instead: a 5,500 NVDA long with $15,614 of equity at a $177.44 close (1.6% of notional) loses all of it to a $2.16 dividend. If pushes predictably land after the open, a 5,500-share NVDA long bought on the ex-dividend print and sold after a late $1.80 push collects $9,900 from the LP ($9,311 after commission), and a short covering on that print avoids paying it. A roll does the same to its receiving side when the pricing service switches to the next contract before the roll lands.

**Exploit Path:**
**Preconditions:** The operator pushes a dividend or roll while the market is closed (for example pre-market on the ex-date), and the pricing service keeps signing the unadjusted frozen mark until the open. LP impact: traders are net on the paying side, and the LP withdraws more than its equity net of the overstatement before the open. Long-side impact: the dividend exceeds the market's IMR fraction. Paying-side impact: a cross account holds the paying leg and a 24/7 leg, close enough to maintenance that the debit takes free equity below the open legs' BMR. Receiving-side impact: the push lands after the first ex-dividend or next-contract print, and a keeper liquidates a receiving-side account, with equity within about the dividend of maintenance, in between.

Setup (release configuration). NVDA/USD has IMR 3%, MMR 1.5% and a $1M OI cap per side. Carol deposits $30,100 and shorts 5,555 NVDA at $180 ($999,900, IMR $29,997). She is the only NVDA position, so traders are net short 5,555 units. Bob holds $100,000 idle on his main account. The LP's reported equity is E, all of it in its balance.

1. NVDA closes at $180, and the pricing service keeps signing the frozen $180 mark with session CLOSED.

2. Before the open on the ex-date, the operator pushes a $1.80 (1%) dividend. _accrualGain is 5,555 × −$1.80 = −$9,999, so _settleBook raises bookValue by $9,999 and LPEquity.equity() reads E + $9,999.

3. An LP pricing round on the frozen $180 marks changes no price; withdrawable() returns E + $9,999, and the LP withdraws it.

4. NVDA opens ex-dividend at $178.20. Carol's unrealized PnL moves by +$9,999, and the LP's equity falls from $0 to −$9,999.

5. Carol buys back at $178.20, her price gain offsetting the dividend, and withdraws her $30,100. AccountManager now holds E + $130,100 − (E + $9,999) − $30,100 = $90,001, so Bob's $100,000 withdrawal cannot be paid. Had the dividend been pushed with the first $178.20 mark, the LP would have withdrawn E and Bob would be paid in full.

Paying side. BTC/USD has IMR 2.4%, MMR 1.2%, BMR 0.42%. A trader deposits $53,938 into one subaccount, shorts 5,555 NVDA at $180 ($999,900) and buys 10.5 BTC at $95,000 (IMR $29,997 + $23,940 = $53,937).

1. BTC falls to $92,559.81, so equity is $53,938 − 10.5 × $2,440.19 = $28,316. NVDA is closed at $180; the reserve is 1.5% × $999,900 = $14,998.50 and free equity $13,317.50, above the BTC leg's MMR of 1.2% × $971,878 = $11,662.54 (BMR $4,081.89): RESTRICTED.

2. The pre-market $1.80 dividend adds a pending debit of 5,555 × $1.80 = $9,999 at the unchanged frozen mark: equity $18,317, free equity $3,318.50 < $4,081.89: BACKSTOP. With NVDA open, the line would be the full-book BMR of about $9,331, and the account would only be LIQUIDATABLE.

3. The trader cannot deposit or reduce. The keeper backstops on a fresh bundle: BTC is closed at $92,559.81, the balance is $28,316, and the $13,317.50 above the reserve is seized to the LP. The trader keeps $14,998.50 and the NVDA short with the $9,999 debit.

4. NVDA opens ex-dividend at $178.20; the short gains $9,999, which cancels the debit, and the trader ends with $14,998.50. Had the frozen mark been signed ex-adjusted at $178.20, equity would have stayed $28,316 and the account RESTRICTED: the trader loses $13,318 (47% of equity), and the LP gains it.

With a 19,230-unit JP225 short at ¥40,000 (fx 0.0065, $260 per unit, $4,999,800, reserve 1.25% = $62,497.50), 10.5 BTC and equity $89,361, a 0.5% dividend ($1.30 per unit, $24,999) leaves free equity of $1,864.50, below the BTC BMR, and the trader loses $89,361 − $62,497.50 = $26,863.

**Recommendation:**
Preferred: the pricing-service rule in the recommendation, which removes all four cases.

On-chain alternative (partial: it protects LP equity only, and trader margin, with it the paying-side backstop, still reads the signed quote): reprice the stored mark on the push, and hold it until an OPEN mark arrives:
```solidity
// MarketRegistry.pushDividend / pushRoll, after charging the index
int256 newMarkValue = int256(uint256(st.markValue)) - perUnitUsd * 1e18 / int256(uint256(st.fx)) * int256(uint256(st.splitFactor));
int256 netBase = int256(uint256(st.openInterestLong)) - int256(uint256(st.openInterestShort));
_setUnrealizedPnl(st, st.unrealizedPnl + netBase * (newMarkValue - int256(uint256(st.markValue))), st.fx);
st.markValue = uint256(newMarkValue).toUint192();
st.markAt = uint64(block.timestamp);
holdExMark[marketId] = true;

// LPEquity.pushMarks: a frozen mark never overwrites the ex mark
if (!marketRegistry.holdExMark(px.marketId) || px.session == Session.OPEN) {
    if (marketRegistry.applyMark(px.marketId, _markOf(px, timestamp))) marketRegistry.releaseExMark(px.marketId);
}
```

---

---

#### M-01: Reverse or non-integer splits make pre-split stop-loss intents unfillable because the whole signed size is step-checked
**Location:** `TradeExecutor.sol:_sizeFill:488; TradeExecutor.sol:_requireSignedOnStep:541-545`  
**Severity:** Medium | **Confidence:** 90%

**Root Cause:**
An intent signed before a split should stay executable after it: every intent records sAtCreation, and the trade door converts its size and price bound to the current split scale. Each fill should then satisfy the market's step size at the current scale.

The trade door instead re-checks the intent's whole signed size after converting it to the current split factor:

```solidity
// TradeExecutor._sizeFill, src/TradeExecutor.sol:488
if (fill.sizeBefore + fill.delta != 0) _requireSignedOnStep(intent, fill.sNow, stepSize);

// TradeExecutor._requireSignedOnStep, src/TradeExecutor.sol:541-545
if (stepSize == 0 || intent.sizeDelta == CLOSE_ALL) return;
uint256 signedSize = _toCurrentUnits(SignedMath.abs(intent.sizeDelta), intent.sAtCreation, sNow);
if (signedSize % stepSize != 0) revert SignedSizeOffStep(signedSize, stepSize);
```

For a 4,999.01 NVDA stop and a 1:10 reverse split, signedSize is 499.901 NVDA against a 0.01 step, so the intent cannot fill at any fill size. For a protective stop-loss this means the position is unprotected from the moment the stop should fire until the step size is rescaled, and the trader bears the full price move in between. Because the split factor is rounded down on every push, a split and its inverse leave the factor just below 1e18, and the converted size of an older intent is then off by a few wei; only a step of 0 or a wei-level step, which removes the size rule for the whole market, lets it fill.

The revert until the step size moves is intended behaviour. It is still rated Medium because the intent most exposed to it is a protective stop-loss: the stop is frozen exactly while the price moves through it, the trader cannot fix it by signing on the old step, and the loss grows with every dollar of the move until a privileged role reacts.

**Impact:**
A partial stop-loss signed before a split stops protecting the position. In the scenario below (5,000 NVDA long, $900,000 notional, 1:10 reverse split), a stop for 4,999.01 NVDA at $170 cannot fill; each $1 the price falls before the step size is rescaled costs the trader another $4,999.01, i.e. $9,998.02, $49,990.10 and $84,983.17 if the step is rescaled at $168, $160 and $153 respectively. After a split round trip (for example 1:3 followed by 3:1) the affected intents stay unfillable until the trader signs new ones, unless the risk admin drops the market's step size to 0 or a wei-level value.

**Exploit Path:**
**Preconditions:** An intent that does not close the whole position (a partial stop-loss, take-profit or resting limit order) was signed before a split whose ratio maps its size off the market's unchanged step size, or before a split and its inverse. The price reaches the intent's trigger before the risk admin rescales the step size.

Setup: NVDA/USD with the release configuration (stepSize 0.01, minSize 0.1, long open-interest cap $1,000,000). The trader is long 5,000 NVDA at $180 ($900,000 notional) and signs an SL_MARKET, reduce-only stop-loss with allowPartial = true for sizeDelta = -4,999.01 NVDA with trigger $170 (4,999.01 is a multiple of 0.01).

1. While the market is closed, the operator calls pushSplit(NVDA, 0.1e18), a 1:10 reverse split. The split factor becomes 0.1e18, the position becomes 500 NVDA, prices scale by 10 (mark $1,800, stop level $1,700), and stepSize stays 0.01.

2. After the open the price falls through $1,700. The keeper submits the stop with fillDelta = -499.901 NVDA (or the on-step -499.90). _requireSignedOnStep computes 4,999.01 x 0.1 = 499.901 NVDA; 499.901 mod 0.01 = 0.001, so every attempt reverts with SignedSizeOffStep.

3. Without the split the stop would have sold 4,999.01 NVDA at $170, a loss of 4,999.01 x ($180 - $170) = $49,990.10.

4. The risk admin calls setSizeRules(NVDA, 0.001, 0.01). The next fill of -499.901 NVDA succeeds at the current price. If that price is $1,680 ($168 pre-split), the extra loss is 499.901 x ($1,700 - $1,680) = $9,998.02; at $1,600 ($160) it is 499.901 x $100 = $49,990.10; at $1,530 ($153) it is 499.901 x $170 = $84,983.17.
Step 5 (round trip): on a market that went through pushSplit(NVDA, 333,333,333,333,333,333) and later pushSplit(NVDA, 3e18), the split factor is 333,333,333,333,333,333 x 3 = 999,999,999,999,999,999. A 100 NVDA intent signed at 1e18 converts to 100e18 x 999,999,999,999,999,999 / 1e18 = 99,999,999,999,999,999,900 wei, which leaves a remainder of 0.01e18 - 100 wei against the 0.01 step, so it reverts at any fill size unless the risk admin sets NVDA's step size to 0 or to a wei-level value such as 100 wei, which removes the step rule for every NVDA trader.

**Recommendation:**
Remove the signed-size check at line 488; the fill's own step is already enforced downstream:

```solidity
// TradeExecutor._sizeFill, src/TradeExecutor.sol:488 - delete
- if (fill.sizeBefore + fill.delta != 0) _requireSignedOnStep(intent, fill.sNow, stepSize);

// PositionManager._requireSizeRules, src/PositionManager.sol:378-383 - unchanged, still applies
if (newSize == 0) return;
(uint96 stepSize, uint96 minSize) = marketRegistry.sizeRulesOf(marketId);
if (stepSize != 0 && SignedMath.abs(sizeDelta) % stepSize != 0) {
    revert SizeOffStep(marketId, sizeDelta, stepSize);
}
```

The pricing service must sign fills on the current step (499.90 NVDA in the scenario). A remainder below one step after such a fill is dropped: an IOC intent completes after one fill, and _progressAfter treats a GTC remainder below one step as complete, as it does today. For intents with allowPartial = false, _requireFillUnits must also accept the converted size rounded down to the step.

---

---

#### M-02: Version-0 CLOSE_ALL intents close later positions and reverse their signed price bound
**Location:** `TradeExecutor:_fillableNow:513; TradeExecutor:executeTradeIntent:139`  
**Severity:** Medium | **Confidence:** 90%

**Root Cause:**
An exit should apply only to the position it was signed for. When that position is closed by other means, the exit should lapse rather than act on the next position, and the price limit the trader signed should keep its meaning.

The trade door instead sizes and sides a CLOSE_ALL fill from the live position, and skips the epoch check for version = 0:

```solidity
// TradeExecutor.executeTradeIntent, src/TradeExecutor.sol:139
if (intent.version != 0) _requireLiveVersion(intent.account, intent.marketId, intent.version);

// TradeExecutor._fillableNow, src/TradeExecutor.sol:513
if (intent.sizeDelta == CLOSE_ALL) return (SignedMath.abs(sizeBefore), sizeBefore < 0);

// TradeExecutor._requireWithinBound, src/TradeExecutor.sol:677
if (buys ? execAtSigning > worstAtSigning : execAtSigning < worstAtSigning) {
    revert PriceOutsideBand(exec, intent.priceBound);
}
```

A sell-limit exit with priceBound = $96,000 written for a long therefore becomes a buy-limit at $96,000 for a later short and fills immediately at any lower price. The keeper and pricing service act honestly throughout: the intent is genuine and correctly signed, and the defect is that its meaning changes with the account's later positions.

**Impact:**
An old exit closes a later position the trader intended to hold, with its signed price bound reversed: a sell limit at or above $96,000 is executed as a buy at or below $96,000. In the scenario below, a 2 BTC short opened at $90,000 is bought back at $93,000 by an old exit, crystallizing a $6,000 loss the trader had chosen to carry plus $111.60 of commission, $6,111.60 in total. The commission alone scales with size: on a 100 BTC position at $95,000 ($9.5M notional) the 600 ppm cap is $5,700. A later position on the same side is closed in full even when it is larger than the position the exit was signed for.

**Exploit Path:**
**Preconditions:** The trader signed a CLOSE_ALL intent with version = 0 that is still valid (no validUntil, or not yet expired), either partially filled or never filled. The original position was closed by another operation and a new position was opened in the same market. A keeper fills the resting intent with a valid bundle; for the reversed-bound case the new position is on the opposite side and the price is below the old sell bound.

Setup: BTC/USD with the release configuration (maximum commission 600 ppm). The trader's subaccount is long 1 BTC at $95,000 and signs a LIMIT, GTC, allowPartial CLOSE_ALL intent with priceBound = $96,000, version = 0 and maxCommissionRate = 600 ppm.

1. At $96,000 a keeper fills fillDelta = -0.4 BTC. The intent stays in progress with 0.4 BTC filled and keeps its nonce sequence.

2. The trader closes the remaining 0.6 BTC with a separate market order. The position is flat and its epoch advances; the exit cannot fill while flat (fillable = 0) but is not cancelled.

3. At $90,000 the trader opens a new 2 BTC short and holds it as the price rises to $93,000 (unrealized loss 2 x ($93,000 - $90,000) = $6,000).

4. A keeper fills the old exit with fillDelta = +2 BTC at $93,000. _fillableNow returns (2 BTC, buys = true); _requireWithinBound checks $93,000 <= $96,000 for a buy and passes.

5. The short is closed. The trader realizes -$6,000 and pays commission of 2 x $93,000 x 0.0006 = $111.60, a total debit of $6,111.60. If BTC returns to $90,000, the trader is $6,111.60 worse off than if the exit had not executed.
Step 6 (same-side variant): if the new position were a 2 BTC long, the exit would sell all 2 BTC at $96,000 (commission 2 x $96,000 x 0.0006 = $115.20), closing twice the size of the position it was signed for.

**Recommendation:**
Require every CLOSE_ALL intent to pin the position epoch, so the existing check at line 139 rejects it once the position it was signed for is closed:

```solidity
// TradeExecutor.executeTradeIntent, before the version check
if (intent.sizeDelta == CLOSE_ALL && intent.version == 0) revert InvalidIntent();
if (intent.version != 0) _requireLiveVersion(intent.account, intent.marketId, intent.version);
```

Alternatively, store the epoch and side of a CLOSE_ALL intent at its first fill and reject any later fill when either has changed; this covers partially filled exits, while never-filled version-0 exits must then be dropped off chain when their position closes.

---

---

#### M-03: Wide signed liquidation price blocks every liquidation while the backstop is unavailable above BMR, turning a price jump into bad debt
**Location:** `LiquidationExecutor:_finishLiquidation:285-325`  
**Severity:** Medium | **Confidence:** 85%

**Root Cause:**
Every liquidatable account should have at least one executable path that closes or reduces its risk at the current bundle. Normal liquidation and the backstop are meant to cover the whole range below MMR between them.

Normal liquidation realizes the fill at the signed execution price and then requires the account to end restored or strictly healthier. When the liquidation spread is wider than the account's free equity per unit, every plan fails that check by the same margin, whatever its size. The backstop, which closes at the mark and would not be affected by the spread, is gated on BACKSTOP and rejects the account while its free equity is above BMR.

Between BMR and MMR there is therefore a band in which a wide signed liquidation price leaves no on-chain path at all. The account stays open at full size until the pricing service re-signs or the next bundle arrives. A further adverse price move in that interval becomes bad debt of N·Δ − F, which the backstop later writes off against the LP.

**Impact:**
A liquidatable account can be left open with no executable liquidation for as long as the pricing service signs a liquidation price wider than the account's free equity per unit. If the next bundle gaps by Δ per unit, the account ends with bad debt of N·Δ − F (N units, F free equity). For a 100 BTC long ($9.5M notional, within the $10M BTC OI cap) on $250,000 margin this is $35,000 on a 1% jump and $130,000 on a 2% jump. The backstop writes that bad debt off against the LP; with a liquidation at the mark the same account closes with no bad debt.

**Exploit Path:**
**Preconditions:** An account is LIQUIDATABLE (free equity between BMR and MMR) and the pricing service signs its liquidation fill at a spread below the mark of at least free equity / position size. The bad debt requires the next bundle to move against the position by more than that free equity per unit.

Setup: BTC/USD with the sepolia release parameters (IMR 2.4%, MMR 1.2%, BMR 0.42% of notional, liquidation penalty 0.3%, long open-interest cap $10M). Alice deposits 250,000 and opens 100 BTC long at 95,000 ($9.5M notional, within the $10M BTC OI cap).

1. The next bundle marks BTC at 94,050. Equity = 250,000 − 95,000 = 155,000 ≥ MMR 112,860: RESTRICTED.

2. The next bundle marks 93,100. Equity = free equity F = 250,000 − 190,000 = 60,000; MMR = 1.2% × 9,310,000 = 111,720; BMR = 0.42% × 9,310,000 = 39,102: LIQUIDATABLE. Free equity per BTC = 60,000 / 100 = 600 (64 bps of the mark).

3. The pricing service signs the liquidation fill at 1% below the mark, exec = 92,169 (931 per BTC). A full close realizes 100 × (92,169 − 95,000) = −283,100, leaving free equity −33,100: `HealthNotImproved`. Closing 50 BTC leaves 60,000 − 46,550 = 13,450 against MMR 55,860, and 13,450 × 111,720 < 60,000 × 55,860: `HealthNotImproved`. Every plan size fails the same way because 931 > 600. `backstopLiquidate` reverts with `AboveBackstop` because 60,000 ≥ 39,102.

4. The next bundle marks 92,150 (a further 950 per BTC, 1% of the entry price). Equity = 250,000 − 285,000 = −35,000: BACKSTOP. The backstop closes all 100 BTC at 92,150 and the −35,000 balance is written off as bad debt: N·Δ − F = 100 × 950 − 60,000 = 35,000. If the jump is 1,900 per BTC (2%, to 91,200), the bad debt is 190,000 − 60,000 = 130,000.

5. Comparison. Had the liquidation fill been signed at the mark in Step 3, the full close realizes −190,000, leaves 60,000, pays the 27,930 penalty (0.3% × 9,310,000) and Alice keeps 32,070 with no bad debt.

**Recommendation:**
Off chain (pricing service): sign liquidation fills only within the improvement bound, for example

```text
(mark - exec) * |size| < freeEquity   // long; mirrored for a short
```

On-chain fallback: let the backstop act from LIQUIDATABLE when no signed plan can improve health:

```solidity
MarginSnapshot memory before = margin.state(account, bundle.quotes);
- if (before.state != MarginState.BACKSTOP) revert AboveBackstop(before.freeEquity, before.bmrOpen);
+ if (before.state < MarginState.LIQUIDATABLE) revert AboveBackstop(before.freeEquity, before.bmrOpen);
```

Because this seizes all free equity above the reserve, keeper policy should use it only when every normal plan reverts.

---

---

#### M-04: Superseded but still-fresh bundle lets a delayed backstop seize a recovered, re-collateralised account
**Location:** `LiquidationExecutor:backstopLiquidate:110-151`  
**Severity:** Medium | **Confidence:** 86%

**Root Cause:**
Backstop and liquidation should only act on an account at a price at least as recent as the latest mark the protocol has applied; an older bundle should not be able to close a recovered account and seize its balance.

The liquidation door checks only that the bundle is signed and no older than `maxBundleAge`. The registry tracks the newest applied mark per market in `markAt`, but neither `backstopLiquidate` nor `liquidate` consults it. A backstop built on the newest bundle can therefore land minutes later and re-price the account at the old level, including a deposit and new position the trader added at the current price, so the enlarged account is closed at a loss and its balance is seized although every participant acted honestly. A withdrawal in the same window turns the gap into debt, which a leg in a closed market keeps from being written off while LP equity counts it.

**Impact:**
A trader whose account has recovered and who has added margin and size can lose that new margin to a delayed backstop built on an older price. In the scenario below the trader loses $225,000 of cash against a fair equity of $230,000, which is $200,000 (87% of fair equity) more than the same backstop would have taken had it landed on time. The LP receives the difference. No party has to act dishonestly, and the sequencer's in-flight simulation does not refuse the trader's orders.

A second impact needs no new deposit. If the trader instead moves margin out at the recovered price, the delayed backstop realizes the old-price loss against the reduced balance and leaves a negative balance that no on-time ordering creates. If the account also holds a leg in a CLOSED market, the debt is not written off until that market reopens, and LP equity counts it in the meantime as value owed to the LP. An LP withdrawal of its reported equity in that window then leaves depositors' claims unbacked by the debt: $40,793.50 in the second scenario below, after a 2.9% recovery from 92,800 to 95,500. This needs the LP to withdraw nearly all of its reported equity, and a sequencer simulation of the withdrawal that does not apply in-flight backstops first (otherwise the withdrawal fails in simulation and is not submitted). The exposure grows with collateral: with longs of 100 BTC at 95,000, 2,800 ETH at 3,500 and 9,800 SOL at 200 (about $21.3M) on $600,000 of collateral, a 2.6% drop below entry followed within 300 s by a rise to 2.5% above entry lets the trader withdraw the whole $600,000, and the delayed backstop then leaves depositors 2.6% × $21.26M = $552,760 unbacked under the same conditions.

**Exploit Path:**
**Preconditions:** An account enters BACKSTOP and a keeper builds a backstop on the newest bundle; the transaction lands after a newer mark has been applied but within `maxBundleAge` (300 s). For the large loss, the trader deposits margin and adds size in that window. For the depositor exposure, the price recovers above the account's IMR, the trader moves the freed margin out before the backstop lands, the account holds a leg in a CLOSED market, the sequencer's simulation of the withdrawal does not include the in-flight backstop, and the LP withdraws nearly all of its reported equity before that market reopens.

Setup: BTC/USD with the sepolia release parameters (IMR 2.4%, MMR 1.2%, BMR 0.42% of notional, `maxBundleAge` 300 s); fills at the mark with no commission. Alice holds 225,000 USDC in her main account.

1. t = 0. Alice moves 25,000 to an isolated subaccount and opens 10 BTC long at 95,000 ($950,000 notional).

2. t = 10 s. A bundle B1 at 92,800 is signed and pushed. Equity = 25,000 − 10 × 2,200 = 3,000; BMR = 0.42% × 928,000 = 3,897.60, so the account is BACKSTOP. A keeper builds `backstopLiquidate(sub, B1)` on the newest bundle; the transaction is delayed.

3. t = 70 s. BTC recovers and 95,500 is pushed (`markAt` = 70). Equity = 25,000 + 10 × 500 = 30,000 ≥ IMR 2.4% × 955,000 = 22,920: HEALTHY. Alice moves her remaining 200,000 into the subaccount (balance 225,000) and opens 70 BTC more at 95,500. Position 80 BTC, equity = 225,000 + 10 × 500 = 230,000, IMR = 2.4% × 7,640,000 = 183,360: HEALTHY. The sequencer's simulation with the in-flight backstop applied first also passes, so both orders are submitted.

4. t = 130 s. The delayed backstop lands; B1 is 120 s old and is accepted. At 92,800: equity = 225,000 − 10 × 2,200 − 70 × 2,700 = 14,000; BMR = 0.42% × 80 × 92,800 = 31,180.80, so BACKSTOP. All 80 BTC are closed at 92,800 (realized −211,000, balance 14,000), the reserve is 0, and 14,000 is seized. Alice's subaccount and main account are both 0; the LP receives 225,000.

5. Comparison. With the current 95,500 bundle the same call reverts with `AboveBackstop`. Had the backstop landed on time (before the recovery and the top-up), it would have taken the 25,000 subaccount; Alice would then have deposited 200,000, opened 70 BTC and kept an equity of 200,000. Loss beyond the on-time outcome = 225,000 − 25,000 = 200,000, or 87% of her fair equity of 230,000.
Withdrawal instead of top-up (depositors exposed):

6. Bob deposits 250,000 into a subaccount, holds 1 JP225 contract (40,000 JPY at 0.0065 USD/JPY = $260 notional, IMR 2.5%, MMR 1.25%) in a market that is CLOSED for the weekend, and opens 100 BTC long at 95,000 ($9,500,000).

7. t = 10 s. Bundle B2 at 92,800: equity = 250,000 − 100 × 2,200 = 30,000 < BMR 0.42% × 9,280,000 = 38,976: BACKSTOP. A keeper builds `backstopLiquidate(sub, B2)`; the transaction is delayed.

8. t = 70 s. BTC recovers to 95,500 (+2.9%). Equity = 250,000 + 100 × 500 = 300,000; IMR = 2.4% × 9,550,000 + 2.5% × 260 = 229,206.50. Bob moves the free 300,000 − 229,206.50 = 70,793.50 out of the subaccount (balance 179,206.50) and withdraws it.

9. t = 130 s. The delayed backstop lands on B2 (120 s old). BTC is closed at 92,800, realizing −220,000 against 179,206.50: the balance is −40,793.50. The JP225 leg is still open, so the debt is not written off, and LP equity counts the full 220,000 loss although 40,793.50 of it cannot be paid.

10. If the LP withdraws its full reported equity before JP225 reopens, the 40,793.50 is written off at the reopen against an LP balance already paid out, and depositors' claims exceed the USDC held by 40,793.50. Landing on time, the backstop closes BTC before the recovery (balance 30,000), keeps the 3.25 JP225 reserve and seizes 29,996.75, with no debt; on the current 95,500 bundle it reverts with `AboveBackstop`.

**Recommendation:**
Stamp the account on every trader-initiated change and check the stamp on the liquidation door:

```solidity
// AccountManager.moveFor and PositionManager.applyDelta (or one shared registry):
lastChangeAt[account] = uint64(block.timestamp);

// LiquidationExecutor
function _requireNotBeforeAccountChange(bytes32 account, PriceBundle calldata bundle) internal view {
    uint64 changedAt = accountManager.lastChangeAt(account);
    if (bundle.timestamp <= changedAt) revert StaleBundle(changedAt - bundle.timestamp); // equality included: same-second changes
}

function backstopLiquidate(bytes32 account, PriceBundle calldata bundle) external onlyKeeper {
    _verifyBundle(bundle);
    _requireNotBeforeAccountChange(account, bundle);
    MarginSnapshot memory before = margin.state(account, bundle.quotes);
    ...
}
```

Apply the same call right after `_verifyBundle` in `liquidate` and in `_closeAtMark`, which serves `forceClose` and `closeDust`. Do not add the check to `executeTradeIntent` or `executeFundingIntent`.

---

---

#### M-05: Withdrawal payouts are first-come-first-served when escrow is short, so the last payee bears the whole shortfall
**Location:** `AccountManager:payWithdrawal:238-250`  
**Severity:** Medium | **Confidence:** 88%

**Root Cause:**
Pending withdrawal requests should share the available escrow by a common rule. If the escrow cannot cover all of them, the shortfall should not fall entirely on whichever request happens to be executed last.

payWithdrawal checks only the request being paid:

```solidity
// AccountManager.payWithdrawal, src/AccountManager.sol:243-249
(address master, uint256 amount) = (request.master, request.amount);
uint256 deposits = totalDeposits;
if (deposits < amount) revert InsufficientLiquidity(amount, deposits);
pendingWithdrawals -= amount;
totalDeposits = deposits - amount;
emit WithdrawalPaid(id, master, amount);
IERC20(collateralToken).safeTransfer(master, amount);
```

When pending requests exceed totalDeposits, each early payout passes this check and takes its full face value. The escrow left for the remaining requests shrinks by the same amount, and the last request fails although part of its claim is still in escrow. The result is a first-come-first-served bank run among users whose requests were all accepted against valid balances.

**Impact:**
When escrow is short, the last payee bears the entire shortfall rather than a proportional share. In the scenario below, $24,500 of pending requests face $23,000 of escrow: the first two requests are paid in full and the last request of $3,000 receives nothing while $1,500 stays in escrow. A pro-rata rule would pay every requester 93.88% of its claim. The unpaid request can only be paid out of later users' deposits, which moves the shortfall onto them.

**Exploit Path:**
**Preconditions:** The sum of pending withdrawal requests exceeds totalDeposits, which happens when the LP account's negative balance (from paying trader profits) is not covered by the losses it can actually collect. At least two requests are pending and the withdrawal payer executes them one at a time.

Setup: BTC/USD at $95,000. The LP account holds $5,000. Alice deposits $5,000 and Carol $3,000 into subaccounts; Bob deposits $7,000 and Dave $3,000 and do not trade. Trades carry no commission. totalDeposits = 5,000 + 5,000 + 3,000 + 7,000 + 3,000 = $23,000.

1. Alice opens 1 BTC long and Carol 1 BTC short at $95,000. BTC moves to $104,500 before Carol is liquidated.

2. Alice closes and realizes $9,500, paid by the LP account: Alice's balance is 5,000 + 9,500 = $14,500 and the LP's is 5,000 - 9,500 = -$4,500. Carol's open loss of $9,500 exceeds her $3,000 collateral by $6,500, more than the LP's $5,000.

3. Alice requests $14,500, Bob $7,000 and Dave $3,000. pendingWithdrawals = $24,500 while totalDeposits stays $23,000.

4. The withdrawal payer executes Alice (23,000 - 14,500 = $8,500 left), then Bob ($8,500 - 7,000 = $1,500 left), then Dave: $1,500 < $3,000, so payWithdrawal reverts with InsufficientLiquidity(3,000, 1,500).

5. Dave receives $0 of his $3,000. Half of it is still in escrow but cannot be paid because a request is all-or-nothing; the other $1,500 is the system's whole shortfall, borne by Dave alone. Pro rata, each request would be paid 23,000 / 24,500 = 93.88%: Alice $13,612.24, Bob $6,571.43, Dave $2,816.33.

**Recommendation:**
Pay a proportional share when escrow is short and keep the remainder as a claim:

```solidity
// AccountManager.sol, add to the imports
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

// AccountManager.payWithdrawal, replacing lines 244-249
uint256 deposits = totalDeposits;
uint256 pending = pendingWithdrawals;
uint256 payout = deposits >= pending ? amount : Math.mulDiv(amount, deposits, pending);
pendingWithdrawals = pending - amount;
totalDeposits = deposits - payout;
if (amount > payout) accounts[master.mainOf()].balance += (amount - payout).toInt256().toInt128();
emit WithdrawalPaid(id, master, payout);
IERC20(collateralToken).safeTransfer(master, payout);
```

With Alice, Bob and Dave from the scenario, every request receives 93.88% in any execution order. A stricter alternative is to revert while deposits < pending until the LP restores the escrow.

---

---

#### M-06: Backstop seizes balance minus reserve and ignores pending accruals and unrealized losses on CLOSED legs
**Location:** `LiquidationExecutor:backstopLiquidate:110-151`  
**Severity:** Medium | **Confidence:** 88%

**Root Cause:**
The backstop should seize the account's value above the CLOSED-leg reserve, computed the same way as the equity that put the account into BACKSTOP, which counts pending accrual cash and unrealized PnL at the frozen mark in every session, CLOSED legs included.

The implementation instead skips CLOSED legs and seizes the raw balance above the reserve. Positive pending value escapes the seizure, and since realize intents have no deadline and no margin gate, the trader chooses whether it is seized by deciding when to realize. Negative pending value and a frozen unrealized loss are paid afterwards out of the reserve that the documented flow says stays on the subaccount. When the frozen loss exceeds the reserve, the backstop turns an account that was solvent at the bundle's prices into one with negative equity, with no further price move, and LP equity is overstated by the difference until the market reopens.

**Impact:**
With positive pending accruals the LP receives less than the account's free equity: $38,800 less in the first scenario below, and up to roughly the account's BMR (0.42% of open notional, under $42,000 for BTC positions up to the $10M open-interest cap) per backstop. Because realize intents carry no deadline, the trader decides the outcome by submitting the realize before or after the backstop. With negative pending accruals, such as funding charged to a short while its market is closed, the trader is over-seized by the pending amount, up to the CLOSED-leg reserve; if the debit is offset by a later price move, as with a dividend pushed while the market is closed (see the separate finding on dividends or rolls pushed out of step with the ex-dividend or next-contract price), the loss is not limited to the reserve.

A CLOSED leg's frozen loss is treated the same way: the backstop seizes the cash that backs it and keeps only the reserve. When the frozen loss exceeds the reserve, an account that was solvent at the bundle's prices is left with negative equity by the seizure alone, while LP equity still counts the full frozen loss and is overstated by the loss minus the reserve until the market reopens: $11,875 in the third scenario below (a 5,000 NVDA long frozen $25,000 under water), and $77,850 if NVDA instead closes 10% down with $125,000 deposited. An LP withdrawal in that window leaves depositors' claims unbacked by that amount. This needs the LP to withdraw more than its reported equity minus the overstatement, that is, nearly all of it; after a smaller withdrawal the LP alone absorbs the difference when the market reopens.

**Exploit Path:**
**Preconditions:** An account in BACKSTOP has a CLOSED-session leg with nonzero pending accrual cashflow or an unrealized loss at its frozen mark, and at least one other leg that the backstop closes. Pending accruals arise from ordinary operator accrual pushes while the market is closed; frozen losses arise whenever a market closes below a long's entry or above a short's. For depositors to be exposed, the frozen loss must exceed the CLOSED-leg reserve and the LP must withdraw more than its reported equity minus the overstatement, nearly all of it, before the market reopens.

Setup: sepolia release parameters (BTC/USD: IMR 2.4%, BMR 0.42% of notional; NVDA/USD: IMR 3%, MMR 1.5%, funding cap 1% of price per entry); fills at the mark.
Positive pending (LP receives less):

1. Alice deposits 260,000 and opens 100 BTC long at 95,000 ($9.5M) and 5,000 NVDA long at 180 ($900,000).

2. NVDA closes for the weekend with its mark frozen at 180. Accrual entries credit the NVDA long side a total of 45,000 (for example five funding entries at the 1% cap: 5 × 1% × 180 × 5,000).

3. BTC falls to 92,473. Equity = 260,000 − 100 × 2,527 + 0 + 45,000 = 52,300; reserve = 1.5% × 900,000 = 13,500; free equity = 38,800 < BMR 0.42% × 9,247,300 = 38,838.66: BACKSTOP.

4. A keeper backstops. BTC closes at 92,473 (−252,700), balance = 7,300 ≤ reserve 13,500, so nothing is seized.

5. Alice realizes the NVDA accrual; her balance becomes 52,300 and she keeps it. Had she realized before Step 4, the backstop would have closed BTC from 305,000 to 52,300 and seized 52,300 − 13,500 = 38,800, leaving her 13,500. The LP receives 38,800 less.
Negative pending (trader over-seized):

6. Bob deposits 20,000 and opens 1,000 NVDA short at 180 ($180,000) and 4 BTC long at 95,000. NVDA closes for the weekend; three daily funding entries of 0.1% (well under the 1% cap) charge the short 3 × 0.1% × 180 × 1,000 = 540, so the short carries −540 pending. No price move offsets a funding charge. BTC falls to 91,000: equity = 20,000 − 16,000 − 540 = 3,460; reserve = 1.5% × 180,000 = 2,700; free equity 760 < BMR 0.42% × 364,000 = 1,528.80: BACKSTOP.

7. The backstop closes BTC (balance 4,000), keeps 2,700 and seizes 1,300; the −540 then settles against the 2,700 left, leaving 2,160. Counting the accrual, the seizure would have been 4,000 − 540 − 2,700 = 760: Bob is over-seized by 540. At the funding cap the same three entries would charge 5,400, and the over-seizure would stop at the 2,700 reserve.
Unrealized loss on a CLOSED leg (LP equity overstated):

8. Carol deposits 60,000 and opens 5,000 NVDA long at 180 ($900,000) and 10 BTC long at 95,000 ($950,000). NVDA closes for the weekend with its mark frozen at 175: frozen loss 5,000 × 5 = 25,000; reserve = 1.5% × 875,000 = 13,125.

9. BTC falls to 93,150 over the weekend. Equity = 60,000 − 25,000 − 10 × 1,850 = 16,500; free equity = 16,500 − 13,125 = 3,375 < BMR 0.42% × 931,500 = 3,912.30: BACKSTOP.

10. The backstop closes BTC (balance 60,000 − 18,500 = 41,500), keeps 13,125 and seizes 28,375. At unchanged prices Carol's equity is now 13,125 − 25,000 = −11,875. LP equity rises by the 28,375 seized, although the account had only 16,500 of equity to lose: it is overstated by 11,875. The NVDA leg is still open, so nothing is written off.

11. If the LP withdraws its full reported equity before NVDA reopens, the 11,875 not covered by the 13,125 left is written off at the reopen against an LP balance already paid out, and depositors' claims exceed the USDC held by 11,875; after a withdrawal below reported equity minus 11,875, the LP alone absorbs it.

12. With 125,000 deposited and NVDA closing 10% down at 162 (frozen loss 90,000, reserve 1.5% × 810,000 = 12,150), BTC at 92,815 gives equity 125,000 − 90,000 − 21,850 = 13,150 and free equity 1,000 < BMR 0.42% × 928,150 = 3,898.23. The backstop seizes 103,150 − 12,150 = 91,000 and leaves 12,150 − 90,000 = −77,850.

13. Sized on equity, Carol's seizure in Step 10 would be 41,500 − 25,000 − 13,125 = 3,375, her free equity; she would keep 38,125, which covers the frozen loss and the reserve, and LP equity would rise by exactly the 3,375 seized.

**Recommendation:**
Keep the cash that backs the CLOSED legs' net negative value when sizing the seizure, and settle their pending accruals in the loop without closing them:

```solidity
for (uint256 i; i < n; ++i) {
    MarketQuote calldata px = bundle.quotes[i];
    (int256 size,) = positionManager.splitAdjustedPosition(account, px.marketId);
    if (size == 0) continue;
    if (px.session == Session.CLOSED) {
        // the leg rides through, but its pending accrual is brought into the balance
        net += positionManager.settle(account, px.marketId).accrualCashflow;
        continue;
    }
    ++openLegs;
    IPositionManager.DeltaResult memory res =
        positionManager.closeAtMark(account, px.marketId, _markOf(px, bundle.timestamp));
    net += res.accrualCashflow + res.realizedPnl;
}
_settleNet(account, net);
int256 balance = accountManager.balanceOf(account);
uint256 residual;
if (balance > 0) {
    uint256 available = balance.toUint256();
    uint256 kept = ScaleLib.toUnitsCeil(before.reserve);
    // CLOSED legs' value (UPnL + any pending) at the bundle's marks
    int256 closedValue = margin.state(account, bundle.quotes).equity - ScaleLib.toSignedWad(balance);
    if (closedValue < 0) kept += ScaleLib.toUnitsCeil(uint256(-closedValue));
    if (available > kept) residual = available - kept;
}
```

Settling CLOSED-leg accruals requires allowing the liquidation executor to call `PositionManager.settle`, currently `onlyTradeExecutor`. The equity re-read alone already covers the negative-accrual and frozen-loss cases.

---

---

#### M-07: Bundles signed before a dividend or roll push stay valid for 300 s and charge the dividend or roll twice
**Location:** `src/LiquidationExecutor.sol:backstopLiquidate:110-151`  
**Severity:** Medium | **Confidence:** 80%

**Root Cause:**
A quote should be priced on the same basis as the accrual index it is settled with. Once a dividend or roll has been charged through the index, only ex-dividend or next-contract prices should be usable.

Verification checks only the signature and the age:

`src/PricingBase.sol:_verifyBundle:86-94`
```solidity
uint64 age = block.timestamp.toUint64() - bundle.timestamp;
if (age > maxBundleAge) revert StaleBundle(age);
```

`src/MarketRegistry.sol:pushDividend:312-330` and `src/MarketRegistry.sol:pushRoll:275-289` only move the indices and bookValue. `src/Margin.sol:_accumulateLeg:226-252` then adds `upnl` at `px.mark` and `position.pendingCashflow`, and the backstop closes at the same mark:

`src/LiquidationExecutor.sol:backstopLiquidate:110-151`
```solidity
IPositionManager.DeltaResult memory res =
    positionManager.closeAtMark(account, px.marketId, _markOf(px, bundle.timestamp));
net += res.accrualCashflow + res.realizedPnl;
```

`src/LiquidationExecutor.sol:_closeAtMark:196-205`, used by forceClose and closeDust, settles `res.accrualCashflow + res.realizedPnl` at the quote's mark in the same way, and leaves any debt on an account that still holds a closed leg. `src/TradeExecutor.sol:_requireInWindow:348-351` accepts `validUntil == 0` as no expiry, so a resting order has no window of its own.

The audit brief's mitigation for this class of problem covers splits only: splits are pushed only while the market is closed, bundles signed before them are discarded, and the pricing service switches scale once the split is on chain. There is no such rule for dividends or rolls. pushDividend and pushRoll have no session check, and a keeper transaction that has already been submitted cannot be discarded.

**Impact:**
A backstop that the keeper built on a cum-dividend bundle and that lands after the push closes a short at the cum-dividend mark and also charges the dividend. The trader loses the reserve that the backstop should leave for the closed legs, up to min(reserve, D × N): $48,750 in the scenario at the release caps. This also works when the dividend is pushed up to 300 s after the close, because the last OPEN bundle is still valid. A force close of a wound-down market on a cum-dividend bundle moves D × N between the two sides in the same way: ±$49,500 for 5,500 NVDA long and 5,500 NVDA short at $180 with the 5% cap ($9 per share).

When the closed legs' reserve (or, in a force close, the collateral) is smaller than the double charge, the excess stays on the account as trader debt, because a closed leg keeps the account from being written off, and LPEquity counts it as LP value until the closed leg reopens. An LP withdrawal of its reported equity in that window leaves depositors unbacked. Example: a $60,000 deposit, a 5,500 NVDA short and a $260 JP225 leg while Tokyo is closed. The backstop lands with a 5% dividend of $9.25 and leaves a balance of −$45,875, so depositors are short $45,875 after the LP withdraws.

Rolls in contango reach longs the same way, provided the pricing service begins signing the next contract's price once the roll is on chain. Example: $520,000 deposit, long 70,000 WTI at $67 and 66,000 BRENT at $70.90, closed GER40/COIN/TSLA legs with a $105,100 reserve, $300 free equity. Rolls of $0.669 and $0.708 (just under the 1% caps of $0.67 and $0.709) charge $93,558. A pre-roll backstop leaves $11,842, below the $36,785 backstop threshold of those legs when they reopen, and the trader loses the whole reserve. A force close on a pre-roll bundle moves r × N from longs to shorts, up to 1% of notional per side (about $50,000 at a $5M commodity cap).

Through the trade door, a 5,000 NVDA short opened on a $180 cum-dividend quote after a $9 push buys back at $171 and takes $45,000 from the LP. Market orders are limited by their 5–30 s validity window, but resting stop-loss, take-profit and limit orders that fire on a cum-dividend bundle are bounded only by maxBundleAge, and move D × N between the trader and the LP ($9,000 per 1,000 NVDA at the 5% cap).

**Exploit Path:**
**Preconditions:** A dividend or roll is pushed while a bundle signed before it is still within maxBundleAge (300 s), and a keeper transaction or resting order built on that bundle is still in flight, for example a push just after the close. For the backstop impact, the account is in BACKSTOP and holds a leg in a closed market. For the force-close impact, the market is wound down (reduce-only or paused). For the depositor impact, the LP withdraws its reported equity before the closed leg reopens. For rolls, the pricing service begins signing the next contract's price once the roll is on chain. Trade-door market orders need the push inside their 5–30 s window; resting orders do not.

Setup (release configuration). NVDA/USD has IMR 3%, MMR 1.5%, BMR 0.525% and a 5% dividend cap. JP225/JPY has MMR 1.25% and trades at ¥40,000 with fx 0.0065, which is $260 per unit. maxBundleAge is 300 s.

1. A trader deposits $130,000, shorts 5,500 NVDA at $180 and buys 15,000 JP225 ($3,900,000). Tokyo is closed, so the reserve is 1.25% × $3,900,000 = $48,750.

2. NVDA rises to $194. Equity is $130,000 − 5,500 × $14 = $53,000. Free equity of $4,250 is below the BMR of 0.525% × 5,500 × $194 = $5,601.75, so the account is in BACKSTOP. At time T the keeper builds backstopLiquidate on the bundle signed at T (NVDA OPEN, $194).

3. NVDA closes at T+20 s. At T+30 s the operator pushes the capped dividend of 5% × $194 = $9.70, so the short's accrual is −$9.70 × 5,500 = −$53,350.

4. At T+50 s the keeper transaction lands with a 50 s old bundle. Equity reads $130,000 − $77,000 − $53,350 = −$350. The short is closed at $194 with the dividend settled, the balance is −$350, and nothing is kept for the reserve.

5. When JP225 reopens, the account is backstopped again and the LP writes off the $350. The trader ends with $0.

Fair outcome: if the backstop had landed before the push, the balance would have been $53,000, with $4,250 seized and $48,750 kept. The dividend itself does not change the trader's value: at the ex-dividend price of $184.30, equity is $130,000 − $23,650 − $53,350 = $53,000. The trader loses $48,750, which is 100% of the reserve and 37.5% of the deposit, and the LP gains the same amount.

Smaller reserve. A trader deposits $60,000, buys 1 JP225 ($260, reserve 1.25% × $260 = $3.25 while Tokyo is closed) and shorts 5,500 NVDA at $180. NVDA rises to $190: equity is $60,000 − 5,500 × $10 = $5,000, free equity $4,996.75 is below the BMR of 0.525% × 5,500 × $190 = $5,486.25, and the keeper builds backstopLiquidate on that bundle. NVDA eases to $185 and closes, and the operator pushes the capped dividend of 5% × $185 = $9.25 (−$50,875 on the short) within 300 s. The backstop lands and closes the short at $190: the balance is $60,000 − $55,000 − $50,875 = −$45,875. The JP225 leg keeps the debt on the account, and the LP's balance has risen by $105,875 although the trader only ever had $60,000. LPEquity.equity() reports that $105,875, and if the LP withdraws it before Tokyo reopens, AccountManager holds $45,875 less than its depositors' balances. Without the stale backstop, the account's equity at the ex-dividend price of $175.75 would be $60,000 + 5,500 × $4.25 − $50,875 = $32,500, and the trader would keep it.

**Recommendation:**
Bind every quote to a per-market price-basis epoch that splits, dividends and rolls increment:
```solidity
// MarketRegistry: ++basisEpoch[marketId] in pushSplit, pushDividend and pushRoll
mapping(uint16 marketId => uint64) public basisEpoch;

// PricingBase._verifyBundle: recover against the current epochs
for (uint256 i; i < epochs.length; ++i) epochs[i] = marketRegistry.basisEpoch(bundle.quotes[i].marketId);
address signer = PriceLib.recover(bundle, PriceLib.domainSeparator(address(marketRegistry)), epochs);

// PriceLib.hashBundle: each quote hash commits to its epoch
if (epochs[i] != 0) hashes[i] = keccak256(abi.encode(hashes[i], epochs[i]));
```
The pricing service signs with the epoch it priced against. It must also stop signing cum-dividend or old-contract prices once a dividend or roll is on chain for any market, including the next-contract switch for an open market's roll. The epoch check cannot detect that case.

---

---

#### M-08: Session close raises the BACKSTOP line to the closed legs' maintenance margin, so liquidatable mixed accounts are seized instead of liquidated
**Location:** `Margin:state:194-201`  
**Severity:** Medium | **Confidence:** 75%

**Root Cause:**
A session close changes neither an account's equity nor its risk, so it should not decide whether the account is liquidated or seized.

The implementation measures the BACKSTOP line on free equity against the open legs' BMR, with the CLOSED legs' full MMR subtracted as the reserve. At a session close the line rises from the full-book BMR to the closed legs' MMR plus the open legs' BMR, so an account that was LIQUIDATABLE on the last CLOSING print, with equity up to almost three times its full-book BMR, becomes BACKSTOP on the first CLOSED print at identical marks.

The trader then loses 100% of the equity instead of a penalty and commission of at most 0.33% of a stock leg's notional (0.36% on a crypto leg), the LP gains it, and the closed risk stays on the account.

**Impact:**
An account that is LIQUIDATABLE on the last CLOSING print, and could be restored with a margin-in or lose only a liquidation penalty, loses all of its equity at the first CLOSED print. In the first scenario below (5,000 NVDA long plus 0.01 BTC, equity $12,000) the trader keeps $11,689.36 after the smallest restoring liquidation and $9,086.27 after a full liquidation at the maximum penalty and a 0.03% commission, but $0 after the backstop. Three $900,000 stock longs closing together next to a small EUR/USD leg lose an extra $24,807. Mid-band the extra loss is about 0.7% to 1.1% of the closed notional, always 100% of the equity left.

A second route needs no timing around the close: while stock legs are CLOSED, one 24/7 move larger than that leg's MMR − BMR (0.78% for BTC) takes a RESTRICTED account straight to BACKSTOP, where with the stock open it would stay liquidatable, not backstopped, down to a move of about 20%.

The same crossing happens wherever a leg sits in a closed window, not only at the stock close. Commodity daily breaks, such as WTI's and gold's, and the EUR/USD weekend produce the same crossing for accounts that hold a leg in those markets. The crossing also needs no price move on an open leg: a closed leg quoted in another currency keeps moving with the live fx while its index is frozen. An account with $123,000 deposited, 0.01 BTC and 18,846 JP225 bought at ¥40,000 and frozen at ¥39,502 (fx 0.0065) has $61,995 of equity against a $60,486 reserve. A 1.24% rise of the yen lifts the frozen loss and the reserve in USD until equity ($61,239) is below the reserve plus the BTC leg's BMR. The account goes from RESTRICTED straight to BACKSTOP although its equity is 2.86 times its BMR over all legs, while with the JP225 quote still CLOSING the same move leaves it LIQUIDATABLE. The backstop then takes the $61,763 that backs the frozen loss (the closed-leg seizure reported separately), and the trader ends with nothing instead of the $45,069 left after a full liquidation at maximum commission at the reopen.

The LP gains the seized equity; on an adverse reopen its result is the same with or without the seizure, so it buys the LP no protection.

**Exploit Path:**
**Preconditions:** A cross account holds a CLOSED leg and an OPEN or CLOSING leg, with equity between the full-book BMR and the CLOSED legs' MMR plus the open legs' BMR (the whole LIQUIDATABLE band for a stock-heavy account with a small 24/7 leg). An honest keeper uses the newest bundle, as the audit brief asks, and liquidates accounts that became LIQUIDATABLE earlier in the CLOSING window. The base population is accounts that cross into the band within keeper latency of the close, plus the 24/7-move route and closed legs quoted in another currency, which move with live fx. It is wider if the frozen CLOSED mark is a closing-auction print that differs from the last CLOSING print, if an operator margin raise ahead of the close lands late in the CLOSING window, or if a trading halt is quoted as CLOSED with no CLOSING window. The same threshold also amplifies the separate finding on dividends or rolls pushed out of step with the ex-dividend or next-contract price.

Setup: sepolia release parameters, fills at the mark. NVDA/USD, AAPL/USD, MSFT/USD: IMR 3%, MMR 1.5%, BMR 0.525%, penalty 0.3%, commission cap 0.03%. BTC/USD: IMR 2.4%, MMR 1.2%, BMR 0.42%, penalty 0.3%. EUR/USD: MMR 0.5%, BMR 0.175%, penalty 0.3%, commission cap 0.02%.
Close-time route:

1. Alice deposits 30,000 and opens 5,000 NVDA long at 180 and 0.01 BTC long at 95,000.

2. Last CLOSING print: NVDA 176.40, BTC 95,000. Equity = 30,000 − 5,000 × 3.60 = 12,000. Full-book MMR = 1.5% × 882,000 + 1.2% × 950 = 13,241.40; full-book BMR = 0.525% × 882,000 + 0.42% × 950 = 4,634.49: LIQUIDATABLE. A 1,300 margin-in restores it.

3. On this print, liquidating 587 NVDA costs 0.3% × 587 × 176.40 = 310.64 and leaves equity 11,689.36 ≥ MMR 1.5% × 4,413 × 176.40 + 11.40 = 11,688.20: restored, and Alice keeps 11,689.36 through a flat reopen. A full liquidation of both legs at the maximum penalty and a 0.03% commission on both legs (the NVDA cap; the BTC cap is 0.06%) costs 0.33% × 882,950 = 2,913.74 and leaves 9,086.27.

4. First CLOSED print, same marks. Equity 12,000 (2.59 × full-book BMR), reserve 13,230, free equity −1,230 < open BMR 3.99: BACKSTOP. Margin-in and liquidation are refused.

5. The backstop closes 0.01 BTC for 0 and seizes 30,000 − 13,230 = 16,770. Alice's equity is 13,230 − 18,000 = −4,770: she keeps nothing, 11,689.36 or 9,086.27 less than in Step 3, and the NVDA long is untouched. (The seizure exceeding her equity is the separate finding on backstop seizures that ignore CLOSED legs' losses.)

6. If NVDA reopens g ≥ 0.84% lower, 12,000 − 882,000 × g < 4,630.50 × (1 − g): the account is backstopped at the reopen anyway and the LP ends with the same amount as without the seizure.

7. Bob deposits 90,000 and opens 5,000 NVDA at 180, 4,000 AAPL at 225, 2,000 MSFT at 450 ($900,000 each) and 10,000 EUR/USD at 1.08. The stocks close 2.1% lower: equity 90,000 − 56,700 = 33,300, closed notional 2,643,300. CLOSING: MMR 39,703.50, BMR 13,896.23: LIQUIDATABLE; a full liquidation at 0.3% plus a 0.02% commission costs 0.32% × 2,654,100 = 8,493.12. CLOSED: reserve 39,649.50, free −6,349.50: BACKSTOP; 50,350.50 is seized and equity ends at −17,050.50. Extra loss 33,300 − 8,493.12 = 24,806.88 (0.94% of closed notional).

8. Mid-band a stock-only account holds (0.525% + 1.5%) / 2 = 1.01% of closed notional and a maximum-penalty liquidation costs 0.33%: extra loss about 0.7%; with an open leg as large as the closed one, about 1.1%.
Weekend route:

9. Carol deposits 32,000 and opens 5,000 NVDA at 180 and 0.5 BTC at 95,000. NVDA is CLOSED at 177 (loss 15,000, reserve 13,275, BMR 4,646.25). At BTC price P, equity = 0.5 × P − 30,500 and free equity = 0.5 × P − 43,775. LIQUIDATABLE below 43,775 / 0.494 = 88,613; BACKSTOP below 43,775 / 0.4979 = 87,919, a 0.78% band.

10. BTC prints 87,000: equity 13,000, free −275 < 182.70: BACKSTOP. The backstop realizes −4,000 on BTC, keeps 13,275 of 28,000, seizes 14,725 and leaves −1,725: Carol loses all 13,000.

11. With NVDA open at the same marks, equity 13,000 is between BMR 4,828.95 and MMR 13,797: LIQUIDATABLE, and a full maximum-penalty liquidation costs 0.33% × 928,500 = 3,064.05. BACKSTOP starts only below 35,146.25 / 0.4979 = 70,589, about 20% lower.

**Recommendation:**
Compare equity with the full-book BMR while an open leg is held, and let a liquidation also succeed on a full-book improvement:

```solidity
// src/interfaces/IMargin.sol
 struct MarginSnapshot {
     ...
     MarginState state;
+    uint256 bmrClosed; // Σ bmrFraction × notional over CLOSED legs
 }

// src/Margin.sol:_accumulateLeg
 if (px.session == Session.CLOSED) {
     s.reserve += notional.fracUp(risk.mmrFraction);
+    s.bmrClosed += notional.fracUp(risk.bmrFraction);
 } else {

// src/Margin.sol:state
 else if (s.freeEquity >= s.mmrOpen.toInt256()) s.state = MarginState.RESTRICTED;
-else if (s.freeEquity >= s.bmrOpen.toInt256()) s.state = MarginState.LIQUIDATABLE;
+else if (s.bmrOpen != 0 && s.equity >= (s.bmrOpen + s.bmrClosed).toInt256()) s.state = MarginState.LIQUIDATABLE;
 else s.state = MarginState.BACKSTOP;

// src/LiquidationExecutor.sol:_finishLiquidation
-if (!restored && !_healthImproved(before.freeEquity, before.mmrOpen, freeAfter, cuts.mmrOpen)) {
+if (
+    !restored && !(cuts.mmrOpen == 0 && cuts.reserve != 0) // a plan closing every OPEN and CLOSING leg
+        && !_healthImproved(before.freeEquity, before.mmrOpen, freeAfter, cuts.mmrOpen)
+        && !_healthImproved(
+            before.equity, before.mmrOpen + before.reserve,
+            freeAfter + cuts.reserve.toInt256(), cuts.mmrOpen + cuts.reserve
+        )
+) {
     revert HealthNotImproved(freeAfter, cuts.mmrOpen);
 }
```

`capPenalty` is unchanged. With no CLOSED leg both rules reduce to today's.

---

---

#### M-09: Contract-wallet and EIP-7702 signatures are re-checked at fill time, letting the trader void an in-flight fill without waiting for cancelDelay
**Location:** `TradeExecutor.sol:_requireSignedBy:243-245; SignatureLib.sol:isValidSignatureNow:21-25`  
**Severity:** Medium | **Confidence:** 80%

**Root Cause:**
Once a fill has been priced and is in flight, the trader should not be able to withdraw it immediately; the trade door enforces this for its own cancellation path with cancelDelay.

The signature check, however, is re-run against the wallet's current state on every execution:

```solidity
// TradeExecutor._requireSignedBy, src/TradeExecutor.sol:243-245
function _requireSignedBy(address signer, bytes32 digest, bytes calldata sig) internal view {
    if (!SignatureLib.isValidSignatureNow(signer, digest, sig)) revert BadIntentSignature();
}

// SignatureLib.isValidSignatureNow, src/libraries/SignatureLib.sol:21-25
(address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
if (err == ECDSA.RecoverError.NoError && recovered == signer) return true;
return SignatureChecker.isValidERC1271SignatureNow(signer, digest, signature);
```

For a contract wallet, or an EIP-7702-delegated EOA that signed through its delegated code, the trader controls the input to that last call. Changing the account's state or delegation between pricing and inclusion turns a priced fill into a revert, so the trader holds an option to keep favourable fills and void adverse ones, which is what cancelDelay exists to prevent.

**Impact:**
A trader whose signature is checked through ERC-1271 can keep fills that move in its favour during inclusion latency and void the ones that move against it, at the LP's expense as counterparty. In the scenario below, a 100 BTC buy priced at $95,000 is voided after BTC drops to $94,500, avoiding a $50,000 loss, while the same fill would have been kept at $95,500 for a $50,000 gain. The value per attempt is limited to price movement over the seconds a fill is in flight, and it is open only to traders whose signature goes through ERC-1271 (contract wallets, and EIP-7702-delegated EOAs that sign in a non-ECDSA form); such a trader holds the option on every fill it places, so the LP's loss grows with that trader's volume.

**Exploit Path:**
**Preconditions:** The trader's signature is checked through ERC-1271: it signs through a contract wallet whose signature validity it can change, or it is an EOA delegated under EIP-7702 that signs the intent in a non-ECDSA form and can change its delegated code's state or re-delegate to different code. The off-chain sequencer accepts such signatures, as the system design document describes for ERC-1271. The trader's transaction changing the account state must be included before the keeper's fill.

Setup: BTC/USD with the release configuration (cancelDelay 60 s, long open-interest cap $10,000,000). The trader's Safe-style wallet holds $1,000,000 in a subaccount; its owner can disable the wallet's signature with one transaction.

1. The wallet signs a 100 BTC market buy. The pricing service signs a fill at $95,000 ($9,500,000 notional) and the keeper submits executeTradeIntent.

2. Within about 5 seconds BTC moves to $94,500. Filled at $95,000, the position would be worth 100 x ($94,500 - $95,000) = -$50,000 at the new mark.

3. The owner disables the wallet's signature in a transaction that lands before the keeper's. _requireSignedBy calls isValidSignature, which now fails, and the fill reverts with BadIntentSignature. The trader avoids the $50,000 loss and re-enables the wallet.

4. Had BTC moved to $95,500 instead, the trader would do nothing and the fill would land with 100 x ($95,500 - $95,000) = +$50,000.

5. For comparison, an EOA trader cancelling the nonce on the trade door at Step 3 cannot stop the fill, because the cancellation takes effect only 60 s later.

6. The same holds for an EOA delegated under EIP-7702 to wallet code that accepts its signature through isValidSignature: if the buy was signed in that form rather than with the EOA's key, a re-delegation to code without that acceptance, landing before the keeper's transaction, makes the fill revert at Step 3 in the same way.

**Recommendation:**
Attest contract-wallet signatures at intake and check the attestation at execution:

```solidity
mapping(bytes32 digest => address signer) public attestedSigner;

function attestSignature(address signer, bytes32 digest, bytes calldata sig) external onlyKeeper {
    if (!SignatureLib.isValidSignatureNow(signer, digest, sig)) revert BadIntentSignature();
    attestedSigner[digest] = signer;
}

function _requireSignedBy(address signer, bytes32 digest, bytes calldata sig) internal view {
    (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecoverCalldata(digest, sig);
    if (err == ECDSA.RecoverError.NoError && recovered == signer) return;
    if (signer == address(0) || attestedSigner[digest] != signer) revert BadIntentSignature();
}
```

Keepers call attestSignature once when an intent with a non-ECDSA signature is received (a contract wallet, or an EIP-7702-delegated EOA signing through its delegated code); later fills no longer depend on the account's state or delegation.

---

---

#### L-01: Roll pushes round both accrual indices down, so long and short deltas are not zero-sum
**Location:** `src/libraries/AccrualLib.sol:pushRoll:54-65`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A symmetric roll should credit one side what it debits the other, so the long and short index changes should sum to zero.

`pushRoll` floors both scaled values independently. For any remainder, the negated value rounds one wei further, and the deltas sum to -1. The remainder goes to the LP book through `_accrualGain`. The direction matches the protocol's rounding policy and the amount is negligible; the finding is the loss of exact symmetry in an entry documented as symmetric.

**Impact:**
A roll that is meant to be symmetric moves the long and short indices by unequal amounts, and the difference (one index wei per base unit) goes to the LP book. At the WTI/USD release caps this is about 7e-14 USD per roll. There is no material value at risk; the issue is that the roll entry is not exactly zero-sum.

**Exploit Path:**
**Preconditions:** A listed market with open interest has a split factor for which `rollPerUnit * splitFactor` is not a multiple of 1e18, and the operator pushes a roll.

1. WTI/USD has had an illustrative 1:3 reverse split, so splitFactor = 333,333,333,333,333,333 and the price is about $210. Open interest sits at the $5M release cap on each side: about 23,809.5 current units, or 71,428.6 base units per side.

2. The operator pushes rollPerUnit = 210,000,000,000,000,001 (about 0.1% of the price, within the 1% cap).

3. deltaLong = floor(70,000,000,000,000,000.26) = 70,000,000,000,000,000 and deltaShort = floor(-70,000,000,000,000,000.26) = -70,000,000,000,000,001. Together they sum to -1.

4. The non-zero-sum part costs the short side 71,428.6 base units * 1 wei / 1e18, about 7e-14 USD for the roll, which goes to the LP book. That is far below one USDC base unit.

**Recommendation:**
Derive the short delta as the exact negation of the rounded long delta:

```solidity
int256 scaled = rollPerUnit * int256(uint256(state.splitFactor));
deltaLong = CashLib.floorDiv(scaled, int256(SPLIT_ONE));
deltaShort = -deltaLong;
```

This keeps the roll zero-sum. The short side then takes the rounding in its favor (it pays the rounded-down charge, or receives the rounded-up credit when `rollPerUnit` is negative), so the one-wei remainder stays with the traders. If protocol-favoring rounding on both sides is preferred, keep the current code and document it.

---

---

#### L-02: Ceiling of split-adjusted partial fills prematurely completes GTC orders
**Location:** `TradeExecutor:_sizeFill/_toIntentUnits/_progressAfter:471-493, 601-603, 570-581`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A GTC order should stay open until its signed size has been filled, with the split conversion preserving that size across partial executions. The trade door instead rounds each fill up independently and stores the sum:

```solidity
// TradeExecutor.sol:_sizeFill
fill.totalFilled = filledBefore + _toIntentUnits(fillUnits, intent.sAtCreation, fill.sNow);

// TradeExecutor.sol:_toIntentUnits
return Math.mulDiv(currentUnits, sAtCreation, sNow, Math.Rounding.Ceil);

// TradeExecutor.sol:_progressAfter
bool remainderIsDust = remainingNow == 0 || remainingNow < stepSize;
return remainderIsDust ? 0 : filled.toUint128();
```

The accumulated rounding pushes the remainder just below a step multiple. The final full step can then never be filled, and the dust rule completes the order one step short.

**Impact:**
A partially filled GTC order that stays open across a split can complete at most one step size short of its signed size. No funds are lost; the trader receives one step less than signed (0.01 NVDA, about $0.60, in the scenario below) and must sign a new order for it.

**Exploit Path:**
**Preconditions:** A partially fillable GTC order must remain open across a split, and at least one partial fill after the split must not be divisible by the split ratio. The market must have a nonzero step size, as every market in the release configuration does.

1. The trader signs a GTC LIMIT buy of 3 NVDA at `sAtCreation` = 1e18, allowing partial fills (NVDA/USD release parameters: step 0.01, minimum 0.1). The operator pushes a 3:1 split, so the order represents 9 NVDA and the mark is about $60.

2. The keeper fills 0.1 NVDA. Progress = ceil(0.1e18 / 3) = 33,333,333,333,333,334 intent wei (exact: 33,333,333,333,333,333.3).

3. The keeper fills 0.01 NVDA twice. Each fill records ceil(0.01e18 / 3) = 3,333,333,333,333,334. Total progress = 40,000,000,000,000,002 against an exact 0.12 / 3 = 40,000,000,000,000,000, an excess of 2 wei.

4. The remaining intent size is 3e18 - 40,000,000,000,000,002 = 2,959,999,999,999,999,998, or 8,879,999,999,999,999,994 current wei (8.88 NVDA minus 6 wei). A fill of 8.88 NVDA reverts with `InvalidFill`.

5. The keeper fills 8.87 NVDA. The remainder is now 9,999,999,999,999,993 current wei, below the 0.01 step, so `_progressAfter` returns 0 and the sequence is consumed.
Result: the trader holds 0.12 + 8.87 = 8.99 NVDA against a signed 9 NVDA. The 0.01 NVDA shortfall is about $0.60 at $60.

**Recommendation:**
Round the per-fill progress down so the remainder never falls below the exact step multiple:

```solidity
function _toIntentUnits(uint256 currentUnits, uint128 sAtCreation, uint128 sNow) internal pure returns (uint256) {
    return Math.mulDiv(currentUnits, sAtCreation, sNow); // floor
}
```

With a nonzero step size, the extra wei this leaves in `fillable` cannot be executed because every fill is a multiple of the step, and the final step-aligned fill leaves only sub-step dust, which `_progressAfter` completes as before.

---

---

#### L-03: Blocklisted withdrawal recipient's payout stays pending with no redirect or cancel
**Location:** `AccountManager:requestWithdrawalFor/payWithdrawal:220-235, 238-250`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A withdrawal request should stay recoverable if its recipient can no longer receive the collateral token. The payee is fixed at request time and used unconditionally at payment:

```solidity
// AccountManager.sol:requestWithdrawalFor
request.master = master;
request.status = WithdrawalStatus.PENDING;
request.amount = amount;

// AccountManager.sol:payWithdrawal
request.status = WithdrawalStatus.PAID;
...
IERC20(collateralToken).safeTransfer(master, amount);
```

USDC reverts transfers to a blocklisted address, so the payment rolls back and the request stays PENDING, with no alternate payee and no cancel path.

**Impact:**
Only the blocklisted user's own pending withdrawal is affected: it cannot be paid or recovered while the blocklist lasts, and it is paid normally once the blocklist is removed. Other users' withdrawals continue to pay, and the escrow accounting stays consistent.

**Exploit Path:**
**Preconditions:** The collateral is USDC, and the issuer blocklists a master address after it has requested a withdrawal, or before it requests one.

1. Alice and Bob each deposit 1,000 USDC. Alice requests a 400 USDC withdrawal, so her main balance is debited by 400 and `pendingWithdrawals` rises by 400.

2. The USDC issuer blocklists Alice's address.

3. The withdrawal payer calls `executeWithdrawal` for Alice's request. The USDC transfer reverts and the request stays PENDING with 400 USDC escrowed.

4. Bob requests and is paid 1,000 USDC. The contract still holds 1,000 USDC: Alice's 400 pending plus her 600 on the ledger, and `totalDeposits` is 1,000.
Result: Alice's 400 USDC cannot be paid or returned to her ledger until the issuer lifts the blocklist; no one else is affected.

**Recommendation:**
Add a governance-authorized redirect for a PENDING request, exposed through the account executor behind the owner or security admin:

```solidity
function redirectWithdrawal(bytes32 id, address newPayee) external onlyAccountExecutor {
    WithdrawalRequest storage r = withdrawals[id];
    if (r.status != WithdrawalStatus.PENDING) revert InvalidWithdrawalStatus(id, r.status);
    if (newPayee == address(0)) revert ZeroAddress();
    emit WithdrawalRedirected(id, r.master, newPayee);
    r.master = newPayee;
}
```

Alternatively, add a cancel that sets the request to a cancelled status, reduces `pendingWithdrawals` and re-credits the master's main account by `amount`.

---

---

#### L-04: Split conversion floors entry prices and truncates sizes in the trader's favor
**Location:** `PositionManager:_splitAdjusted:600-608`  
**Severity:** Low | **Confidence:** 88%

**Root Cause:**
A split should change the units and price scale of an open position without changing its economic value. The brief's rounding rule also says that PnL owed to traders rounds down.

The split conversion floors the entry for every position and truncates the size toward zero, then stores both. A long therefore gets a slightly lower entry than the exact conversion, and a losing short a slightly smaller size. The remainder is realized when the position is reduced or closed. On a settle-only touch, it also moves the market's cost basis and book value.

The amount is below one price wei per post-split unit. It is applied at most once per split for each position, and the profit-to-units floor in settlement absorbs it except at a unit boundary. The finding is a rounding-direction inconsistency with no material value at risk.

**Impact:**
Each split can move less than one price wei per post-split unit from the LP to a position holder. At the release caps, the largest case (a 9,000,000-unit EUR/USD position after a 100:1 split) is below 9e-10 USD, which can change a credited amount by at most one USDC base unit (0.000001 USDC). The same remainder moves the market's recorded cost basis and book value when a position is only settled. No meaningful value can be extracted.

**Exploit Path:**
**Preconditions:** A market has a split pushed while a position is open, and the position's stored entry (or size) does not convert exactly at the split ratio. The position is touched after the split, which happens on any trade, settle, liquidation or close.

1. A trader holds a long of 5,000 NVDA/USD at a stored entry of 180.000000000000000001 (180e18 + 1 wei, as re-averaging can produce). The split factor is 1e18, and the notional (about $900,000) is within the $1M release cap.

2. The operator pushes a 3:2 split (ratio 1.5e18). On the next touch, size = 5,000e18 * 1.5e18 / 1e18 = 7,500e18 (exact) and entry = (180e18 + 1) * 1e18 / 1.5e18 = 120e18 + 0.67 wei, stored as 120e18.

3. The trader closes at 121. Realized PnL = 7,500 * (121 - 120) = $7,500. The exact value is 7,500 * (121 - 120.000000000000000000667), so the trader receives 7,500e18 * 0.667 / 1e18 = 5,000 wad (5e-15 USD) more. After the profit is floored to token units, the stored entry credits 7,500,000,000 base units, while the exact value (5,000 wad below $7,500) would credit 7,499,999,999, so in this case the excess crosses a unit boundary and changes the credit by one base unit (0.000001 USDC).

4. Worst case at release caps: an EUR/USD long of 9,000,000 units at 1.08 (about $9.72M, under the $10M cap) and a 100:1 split give 900,000,000 post-split units. The excess is below 900,000,000 * 1e-18 = 9e-10 USD, under one USDC base unit (1e-6 USD).

**Recommendation:**
Round the converted entry against the trader, matching `_reaverage`:

```solidity
function _splitAdjusted(Position storage pos, uint128 splitFactor)
    internal
    view
    returns (int256 size, uint256 entryPrice)
{
    uint128 sSnap = pos.splitFactorSnapshot;
    size = int256(pos.size) * int256(uint256(splitFactor)) / int256(uint256(sSnap));
    uint256 numerator = uint256(pos.entryPrice) * sSnap;
    entryPrice = pos.size > 0
        ? Math.ceilDiv(numerator, splitFactor)
        : numerator / splitFactor;
}
```

A ceiling for longs and a floor for shorts mean the conversion can no longer raise either side's PnL through the entry. The remaining size truncation is bounded by one size wei.

---

---

#### L-05: Off-step partial close leaves a GTC nonce lane stuck until cancellation
**Location:** `TradeExecutor.sol:_sizeFill/_requireSignedOnStep:471-493, 541-545`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A partially filled GTC order should either be fillable to completion or released. The flattening exemption lets an off-step order record progress, while continuation fills re-check the original size:

```solidity
// TradeExecutor.sol:_sizeFill
if (fill.sizeBefore + fill.delta != 0) _requireSignedOnStep(intent, fill.sNow, stepSize);

// TradeExecutor.sol:_requireSignedOnStep
uint256 signedSize = _toCurrentUnits(SignedMath.abs(intent.sizeDelta), intent.sAtCreation, sNow);
if (signedSize % stepSize != 0) revert SignedSizeOffStep(signedSize, stepSize);
```

Once progress is stored, no fill can satisfy the check, and the digest holds the sequence.

**Impact:**
The remainder of the order can never fill, and the order holds its sequence, so later intents on the same nonce lane cannot execute. No value is lost. The nonce lane stays blocked until a keeper cancels the sequence or the signer's lane invalidation takes effect after `cancelDelay`.

**Exploit Path:**
**Preconditions:** A partially fillable GTC order whose signed size is off the market's step must receive a first fill that exactly flattens the opposite position.

1. On NVDA/USD (step 0.01, minimum 0.1), the trader holds a 0.2 NVDA short and signs a GTC LIMIT buy of 0.505 NVDA at sequence 0 of a nonce lane, allowing partial fills.

2. The keeper fills 0.2 NVDA. The position becomes flat, `_requireSignedOnStep` is skipped, and the nonce lane stores 0.2 of progress with the order's digest.

3. The keeper tries to fill 0.3 NVDA. The position is flat, so the check runs on the signed 0.505, and the call reverts with `SignedSizeOffStep`. The retry fails in the same way a day later.

4. A sub-to-main funding withdrawal pre-signed at sequence 1 reverts with `NonceOutOfSequence`, and a replacement intent at sequence 0 reverts with `SeqInProgress`.

5. A keeper call to `keeperCancelNonces` frees the nonce lane at once. Otherwise the trader's `invalidateLane` takes effect 60 s later and rejects every later sequence on that nonce lane.

**Recommendation:**
Delete the signed-size check and rely on the per-fill step rule:

```solidity
// TradeExecutor._sizeFill: remove line 488
// if (fill.sizeBefore + fill.delta != 0) _requireSignedOnStep(intent, fill.sNow, stepSize);

// PositionManager._requireSizeRules (unchanged) already enforces, for every non-closing fill:
if (stepSize != 0 && SignedMath.abs(sizeDelta) % stepSize != 0) {
    revert SizeOffStep(marketId, sizeDelta, stepSize);
}
```

In the scenario above, the 0.3 NVDA continuation fill then executes and the remaining 0.005 NVDA, below the 0.01 step, completes the order as dust.

---

---

#### L-06: Reduce-only fill-or-kill intents can be completed below their signed size
**Location:** `TradeExecutor.sol:_sizeFill/_fillableNow/_requireFillUnits:471-493, 508-518, 554-558`  
**Severity:** Low | **Confidence:** 80%

**Root Cause:**
An intent with `allowPartial = false` should execute its whole signed size or not at all. For reduce-only intents the clamp runs first and the all-or-nothing check compares against the clamped value:

```solidity
// TradeExecutor.sol:_fillableNow
fillable = _toCurrentUnits(SignedMath.abs(intent.sizeDelta) - filledBefore, intent.sAtCreation, sNow);
if (intent.reduceOnly) fillable = _clampReduceOnly(fillable, buys, sizeBefore);

// TradeExecutor.sol:_requireFillUnits
if (fillUnits == 0 || fillUnits > fillable || (fillUnits < fillable && !allowPartial)) {
    revert InvalidFill(fillUnits, fillable);
}
```

A fill of the remaining position therefore satisfies the all-or-nothing rule even though it is smaller than the signed size.

**Impact:**
An intent signed as all-or-nothing executes for less than its signed size whenever the position is smaller. The trader ends flat as a reduce-only order would leave them, so no value is lost. The all-or-nothing flag has no effect on a reduce-only intent once the position is smaller than its signed size.

**Exploit Path:**
**Preconditions:** A reduce-only intent with `allowPartial = false` is executed after the position has become smaller than the intent's signed size, for example through the trader's own other order or a partial liquidation.

1. On BTC/USD the trader opens a 1 BTC long and signs a reduce-only MARKET sell of 1 BTC with `allowPartial = false`.

2. The trader's own market sell of 0.6 BTC executes first, leaving 0.4 BTC.

3. The keeper submits the intent with a 1 BTC fill. `fillable` is clamped to 0.4, and the call reverts with `InvalidFill(1e18, 0.4e18)`.

4. The keeper submits it with a 0.4 BTC fill. `_requireFillUnits(0.4e18, 0.4e18, false)` passes, the position closes, and the sequence is consumed.
Result: an all-or-nothing intent for 1 BTC completes after filling 0.4 BTC. No funds are misallocated.

**Recommendation:**
Compare a non-partial reduce-only fill with the unclamped signed remainder:

```solidity
if (!intent.allowPartial && intent.reduceOnly && intent.sizeDelta != CLOSE_ALL) {
    uint256 signedNow = _toCurrentUnits(
        SignedMath.abs(intent.sizeDelta) - filledBefore, intent.sAtCreation, fill.sNow
    );
    if (fillUnits != signedNow) revert InvalidFill(fillUnits, signedNow);
}
```

If the clamp is intended, document it in the `allowPartial` NatSpec instead.

---

---

#### L-07: Stale reduce-only GTC orders block a nonce lane after the position closes
**Location:** `TradeExecutor.sol:_clampReduceOnly/_requireFillUnits/_recordSequence:528-532, 554-558, 445-454`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A reduce-only GTC whose position no longer exists cannot fill, but nothing completes it:

```solidity
// TradeExecutor.sol:_clampReduceOnly
if (sizeBefore == 0) return 0;

// TradeExecutor.sol:_requireFillUnits
if (fillUnits == 0 || fillUnits > fillable || (fillUnits < fillable && !allowPartial)) {
    revert InvalidFill(fillUnits, fillable);
}
```

The progress recorded by the earlier partial fill keeps the digest in `_inProgress`, so the sequence is held and later intents on the nonce lane cannot execute.

**Impact:**
Intents the trader pre-signed later on the same nonce lane cannot execute while the stale order holds the sequence. No value is lost; recovery needs a keeper cancel or a lane invalidation that takes effect after `cancelDelay` and abandons the whole nonce lane.

**Exploit Path:**
**Preconditions:** A reduce-only GTC order allowing partial fills is partly filled, and the position is then closed by a different order or by liquidation before the order completes.

1. On NVDA/USD the trader opens a 1 NVDA long and signs a reduce-only GTC TP_LIMIT sell of 1 NVDA (trigger and limit 190), allowing partial fills, at sequence 0 of a nonce lane.

2. The keeper fills 0.4 NVDA at 190. Progress of 0.4 is stored and the digest is in progress.

3. The trader closes the remaining 0.6 NVDA with a market order on another nonce lane. The position is flat.

4. A keeper fill of 0.6 NVDA under the TP reverts with `InvalidFill(0.6e18, 0)`. It still reverts a day later while the position stays flat.

5. A 100 USDC sub-to-main funding withdrawal pre-signed at sequence 1 reverts with `NonceOutOfSequence`, and a replacement at sequence 0 reverts with `SeqInProgress`.

6. `keeperCancelNonces` releases sequence 0 at once. The trader's own `invalidateLane` takes effect after 60 s and leaves every sequence on that nonce lane invalid.

**Recommendation:**
Complete a started reduce-only intent on a flat position without applying a fill:

```solidity
uint128 filledBefore = _verifySequence(intent.signer, intent.nonce, digest);
if (filledBefore != 0 && intent.reduceOnly) {
    (int256 sizeBefore,) = positionManager.splitAdjustedPosition(intent.account, intent.marketId);
    if (sizeBefore == 0) {
        _recordSequence(intent.signer, intent.nonce, digest, 0);
        emit IntentExecuted(++opSeq, intent.account, intent.marketId, intent.signer, intent.nonce, true, filledBefore);
        return;
    }
}
```

---

---

#### L-08: A delisted market still quoted in a signed bundle reverts LP mark pushes and freezes LP withdrawals
**Location:** `MarketRegistry.sol:applyMark:395-403`  
**Severity:** Low | **Confidence:** 88%

**Root Cause:**
After a delisting, an LP pricing round should complete over the markets still listed. Leftover quotes for the delisted market should not block it.

`pushMarks` sends every quote to `applyMark`, which reverts for the delisted market, so the push reverts as a whole. The keeper cannot strip the quote from a signed bundle. LP withdrawals stop when the previous round expires and resume only when the pricing service publishes bundles without that market. The issue is limited to LP liveness.

**Impact:**
The LP cannot withdraw from the moment the last complete round goes stale (300 s at release) until the pricing service stops quoting the delisted market. No value is lost, and the trade, account and liquidation doors keep working with the same bundles.

**Exploit Path:**
**Preconditions:** A market is DELISTED while the pricing service still includes its quote in signed bundles.

1. The 30 release markets are listed. COIN/USD is paused, force-closed to zero live positions, and set to DELISTED by the risk admin, so `listedCount` drops to 29.

2. The pricing service keeps signing bundles that include COIN/USD.

3. A keeper calls `pushMarks` with such a bundle. `applyMark(COIN/USD)` reverts `MarketDelisted`, and the push reverts with no round progress.

4. 300 s (`lpEquityMaxAge`) after the last complete round, `LPEquity.withdraw` reverts `NoFreshRound`. The LP stays frozen until bundles without COIN/USD arrive, while trades on the other markets keep using the same bundles.

**Recommendation:**
Skip delisted quotes and leave them out of the round count:

```solidity
for (uint256 i; i < count; ++i) {
    MarketQuote calldata px = bundle.quotes[i];
    if (!marketRegistry.isListed(px.marketId)) continue;
    marketRegistry.applyMark(px.marketId, _markOf(px, timestamp));
    if (roundSeen[px.marketId] != round.id) {
        roundSeen[px.marketId] = round.id;
        ++round.covered;
    }
}
```

---

---

#### L-09: Zero signed marks pass margin checks but are rejected by the market book, so a zero-priced market cannot be closed
**Location:** `MarketRegistry:_applyMark:614-633`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
The protocol has two views of a zero mark. The registry rejects it as invalid, but margin valuation and bundle verification accept it.

Because of that mismatch, a zero mark can drive margin decisions while every operation that would act on them reverts. Undercollateralized longs reach BACKSTOP but cannot be backstopped. Force close, dust close and liquidation revert, and LP mark pushes carrying the quote revert too. For a short, a zero mark counts the whole entry value as gain and removes its margin requirement.

All of this depends on the trusted pricing signer signing 0, and a 1-wei mark clears it. The on-chain gap is a missing sanity check, not a way for an unprivileged party to move funds.

**Impact:**
If the pricing service ever signs 0 for a market, positions in it cannot be closed or liquidated, and LP mark rounds that include it revert until a positive mark is signed. For a short, margin values the position at its full entry value as gain with zero requirements, so a falsely signed 0 would let the trader withdraw collateral. A false positive mark does the same, though, so that harm relies on the trusted signer publishing a wrong price.

**Exploit Path:**
**Preconditions:** The pricing signer signs mark 0 (with nonzero fx) for a market with open positions.

1. A trader holds a long of 1 BTC/USD at $95,000 with 10,000 USDC; another trader holds a short of 1 BTC/USD at $95,000 with 10,000 USDC.

2. The pricing service signs a bundle with BTC/USD mark 0 and fx 1e18.

3. For the long, `Margin.state` books a $95,000 loss, so the account is BACKSTOP. `backstopLiquidate` reaches `closeAtMark` -> `_syncBook` -> `updateBook` -> `_applyMark`, which reverts with ZeroPrice. The position stays open, and force close, dust close and LP mark pushes with this quote revert the same way.

4. For the short, the same quote books a $95,000 gain with zero notional and zero IMR, so the account is HEALTHY and its full 10,000 USDC is withdrawable. With the true mark at $104,500 (a $9,500 loss), nothing would be withdrawable and a liquidation would pay the LP $9,500 plus the 0.3% penalty ($313.50).

5. Once the signer publishes any positive mark, every path works again. A wrong nonzero mark (for example $50,000) produces the same short-side outcome as step 4.

**Recommendation:**
Reject a zero mark at the shared bundle boundary, and keep a local check in margin valuation:

```solidity
// PricingBase._verifyBundle, after the signature and age checks
for (uint256 i; i < bundle.quotes.length; ++i) {
    if (bundle.quotes[i].mark == 0) revert ZeroPrice(bundle.quotes[i].marketId);
}

// Margin._accumulateLeg
if (px.mark == 0) revert ZeroPrice(px.marketId);
if (px.fx == 0) revert ZeroFx(px.marketId);
```

`ZeroPrice` is currently declared only in `IMarketRegistry`; declare it, or a dedicated zero-mark error, in `IPricingBase` and `IMargin` as well (`IMargin` already declares `ZeroFx`).

For an asset that has become worthless, pause the market and force-close at a minimal positive mark.

---

---

#### L-10: Per-fill commission flooring undercharges fragmented partial fills
**Location:** `TradeExecutor:_chargeCommission:792-804`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A commission rate applied to traded notional would normally give the same total whether an order fills once or in parts.

`_chargeCommission` floors each fill's commission to token units and keeps no remainder. The total therefore depends on fragmentation: each extra fill can drop up to one base unit. The step rule keeps each fill's commission far above one base unit, so fills are never commission-free, and the shortfall stays below one base unit per fill.

**Impact:**
Commission recipients can receive up to one USDC base unit (0.000001 USDC) less per fill than the signed rate gives on the total notional. The shortfall grows only with the number of fills and stays dust-level. Fills cannot be made commission-free at release parameters, because the smallest on-step fill already carries a commission of many base units.

**Exploit Path:**
**Preconditions:** A trade intent is filled in more than one fill with a nonzero commission rate, and the per-fill commission has a fractional base-unit part.

1. A trader already holds 1 NVDA/USD and signs a GTC order to add 0.10 at a 0.03% commission (the 300 ppm market cap).

2. The order fills in ten fills of 0.01 at $180.33. Each fill's notional is $1.8033 and its commission is $0.00054099 = 540.99 base units, floored to 540. Ten fills charge 5,400 units.

3. A single 0.10 fill at the same price has a $18.033 notional and a commission of 5,409.9 units, floored to 5,409.

4. The fragmented order pays 9 base units ($0.000009) less, which is under one base unit per fill.

**Recommendation:**
Carry the high-precision commission for each partially filled intent and charge only the increase in whole units. This needs the intent digest passed into `_chargeCommission` and two new mappings keyed by it:

```solidity
uint256 accrued = commissionAccrued[digest] + CashLib.fracDown(notional, rate);
commissionAccrued[digest] = accrued;
uint256 whole = ScaleLib.toUnitsFloor(accrued);
uint256 amount = whole - commissionCharged[digest];
commissionCharged[digest] = whole;
accountManager.chargeCommission(intent.account, amount, commission.shares);
```

If the extra storage is not worth the dust, document per-fill flooring as the intended rule.

---

---

#### L-11: Partially filled GTC CLOSE_ALL orders can strand a nonce lane
**Location:** `TradeExecutor.sol:_fillableNow/_progressAfter/_requireFillUnits:513, 575, 554-558`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A CLOSE_ALL GTC sizes every fill from the live position and never treats its remainder as dust:

```solidity
// TradeExecutor.sol:_fillableNow
if (intent.sizeDelta == CLOSE_ALL) return (SignedMath.abs(sizeBefore), sizeBefore < 0);

// TradeExecutor.sol:_progressAfter
if (intent.sizeDelta == CLOSE_ALL) return filled.toUint128();
```

Once a partial fill has stored progress and the position is closed elsewhere, nothing can fill or complete the intent, and the digest keeps the sequence held.

**Impact:**
Later intents on the same nonce lane, including pre-signed funding withdrawals, cannot execute while the stale CLOSE_ALL holds the sequence. No value is lost; recovery needs a keeper cancel or a lane invalidation after `cancelDelay`.

**Exploit Path:**
**Preconditions:** A GTC CLOSE_ALL order allowing partial fills is partly filled, and the position is then closed by another order or a liquidation before the order completes.

1. On NVDA/USD the trader opens a 1 NVDA long and signs a GTC SL_LIMIT with `sizeDelta = CLOSE_ALL` (trigger 172, limit 170), allowing partial fills, at sequence 0 of a nonce lane.

2. The mark falls to 170 and the keeper fills 0.4 NVDA. Progress is stored and the digest is in progress.

3. The trader closes the remaining 0.6 NVDA with a market order on another nonce lane.

4. A fill of 0.6 NVDA under the stop reverts with `InvalidFill(0.6e18, 0)`, and still does a day later while the position stays flat.

5. A funding withdrawal pre-signed at sequence 1 reverts with `NonceOutOfSequence`. The nonce lane is released only by `keeperCancelNonces`, or after 60 s by the trader's `invalidateLane`, which invalidates the whole nonce lane.

**Recommendation:**
Resolve a started CLOSE_ALL on a flat position before sizing a fill:

```solidity
uint128 filledBefore = _verifySequence(intent.signer, intent.nonce, digest);
if (filledBefore != 0 && intent.sizeDelta == CLOSE_ALL) {
    (int256 sizeBefore,) = positionManager.splitAdjustedPosition(intent.account, intent.marketId);
    if (sizeBefore == 0) {
        _recordSequence(intent.signer, intent.nonce, digest, 0);
        emit IntentExecuted(++opSeq, intent.account, intent.marketId, intent.signer, intent.nonce, true, filledBefore);
        return;
    }
}
```

With `intent.reduceOnly || intent.sizeDelta == CLOSE_ALL` as the condition, the same early return also releases the stale reduce-only GTC reported separately. If CLOSE_ALL intents are required to pin a `version`, run this release before the `version` check and also release a started intent whose pinned epoch is no longer live.

---

---

#### L-12: Former LP accounts do not receive the automatic first subaccount after rotation
**Location:** `AccountManager:_openMainIfNeeded:548-556`  
**Severity:** Low | **Confidence:** 88%

**Root Cause:**
Every user normally gets a main account and a first CROSS subaccount on their first deposit. The LP gets a main account only, by design.

After LP rotation, the former LP is an ordinary user, but its main account is already OPEN. Deposit and delegation both skip the first-subaccount step because it runs only for NONE main accounts. The deposit succeeds, but the expected trading subaccount is missing until the user opens one explicitly.

**Impact:**
A former LP that deposits as a normal user gets no automatic CROSS subaccount, so a client that assumes the standard first subaccount exists will fail to trade or fund until the user signs an extra OPEN_SUB intent. No funds are lost.

**Exploit Path:**
**Preconditions:** The address was previously set as LP and has since been rotated out, and it then deposits or sets a main-scope delegate before opening a subaccount.

1. Address A is set as LP; `_openMainIfNeeded(A, false)` opens A's main account with `nextSubId[A] = 1` and no subaccount.

2. The owner rotates the LP to B; A's main account remains OPEN.

3. A deposits 1,000 USDC. `depositWithOptionalPermit` sees an OPEN main account and does not call `_openMainIfNeeded`; the 1,000 USDC is credited to A's main account.

4. A's first CROSS subaccount does not exist, and a funding or trade intent addressed to it fails until A submits OPEN_SUB.

**Recommendation:**
Open the first subaccount whenever it is requested and none has been allocated:

```solidity
function _openMainIfNeeded(address master, bool withFirstSub) private returns (bytes32 main) {
    main = master.mainOf();
    if (accounts[main].status == SubStatus.NONE) {
        accounts[main].status = SubStatus.OPEN;
        nextSubId[master] = 1;
        emit SubaccountOpened(main);
    }
    if (withFirstSub && nextSubId[master] == 1) _openSub(master, MarginMode.CROSS);
}
```

In `depositWithOptionalPermit`, call `_openMainIfNeeded(master, true)` for every deposit by the master, keeping the payer check for NONE accounts.

---

---

#### L-13: LP withdrawable view ignores escrow liquidity and pending withdrawals
**Location:** `LPEquity:withdrawable:154-159`  
**Severity:** Low | **Confidence:** 90%

**Root Cause:**
`withdrawable()` is documented as the amount the LP could withdraw now. The real withdrawal has two gates: LP equity and free escrow liquidity, which is total deposits minus pending user withdrawals.

The view applies only the equity gate. When equity exceeds the free escrow, the view reports more than `withdraw` accepts, and the transaction reverts. The mutating path is safe, so this is an inaccurate view rather than an over-withdrawal.

**Impact:**
The public preview can overstate what the LP can withdraw now, so callers that size withdrawals from it submit transactions that revert. No funds move incorrectly.

**Exploit Path:**
**Preconditions:** A fresh complete LP round exists and LP equity exceeds `totalDeposits - pendingWithdrawals`. A caller relies on `withdrawable()` as an executable amount.

1. LP equity is 1,000,000 USDC; `totalDeposits` is 800,000 USDC, of which 300,000 USDC is escrowed for pending user withdrawals, leaving 500,000 free.

2. `LPEquity.withdrawable()` returns 1,000,000 USDC.

3. The LP's automation calls `withdraw(1,000,000 USDC)`.

4. `withdrawFromLP` computes free = 500,000 and reverts with InsufficientLiquidity; only up to 500,000 USDC can be withdrawn.

**Recommendation:**
Cap the view by free escrow liquidity:

```solidity
function withdrawable() external view returns (uint256) {
    if (halted) return 0;
    uint64 floor = completeAt();
    if (floor == 0 || block.timestamp - floor > maxAge) return 0;
    uint256 byEquity = _withdrawable(equity());
    uint256 deposits = accountManager.totalDeposits();
    uint256 pending = accountManager.pendingWithdrawals();
    uint256 free = deposits > pending ? deposits - pending : 0;
    return byEquity < free ? byEquity : free;
}
```

---

---

#### L-14: A reversing partial fill makes the rest of a version-pinned GTC order unfillable and holds the nonce lane
**Location:** `TradeExecutor.sol:executeTradeIntent/_requireLiveVersion:138, 407-410; PositionManager.sol:applyDelta:160-167`  
**Severity:** Low | **Confidence:** 85%

**Root Cause:**
A pinned intent guards against acting on a different position than the one the trader signed for. For a reversal, the trader's own first fill necessarily ends that epoch, and the pin then blocks the rest of the same order:

```solidity
// TradeExecutor.sol:executeTradeIntent
if (intent.version != 0) _requireLiveVersion(intent.account, intent.marketId, intent.version);

// TradeExecutor.sol:_requireLiveVersion
uint64 current = positionManager.liveVersion(account, marketId);
if (version != current) revert StaleVersion(version, current);
```

The partly filled GTC keeps its progress and digest, so the stranded remainder also holds the sequence.

**Impact:**
A version-pinned GTC order that reverses a position fills only up to the first crossing or flattening fill. The rest is unfillable and blocks the nonce lane until cancellation. No value is lost; the trader ends with a smaller reversed position than signed.

**Exploit Path:**
**Preconditions:** The trader signs a partially fillable GTC order with a nonzero `version` whose size exceeds the open position on the opposite side, and the first fill closes or crosses the position.

1. On NVDA/USD the trader holds a 0.5 NVDA long at epoch v and signs a GTC LIMIT sell of 1.5 NVDA (limit 179, mark 180) with `version = v`, allowing partial fills, at sequence 0 of a nonce lane.

2. The keeper fills 1.0 NVDA. `applyDelta` closes the 0.5 long and opens a 0.5 short in epoch v + 1. Progress of 1.0 is stored.

3. The keeper tries to fill the remaining 0.5 NVDA. `_requireLiveVersion` reverts with `StaleVersion(v, v + 1)`.

4. An intent pre-signed at sequence 1 reverts with `NonceOutOfSequence`, and a replacement at sequence 0 reverts with `SeqInProgress`, until a keeper cancels the sequence or the trader's lane invalidation takes effect 60 s after it is requested.
Result: the trader is 0.5 NVDA short instead of the 1.0 short signed, and no value is lost.

**Recommendation:**
Track the epoch the intent last produced and check continuation fills against it:

```solidity
uint128 filledBefore = _verifySequence(intent.signer, intent.nonce, digest);
if (intent.version != 0) {
    uint64 expected = filledBefore == 0 ? intent.version : _pinnedEpoch[intent.signer][intent.nonce.getLane()];
    _requireLiveVersion(intent.account, intent.marketId, expected);
}
// after applyDelta, for a GTC left in progress:
_pinnedEpoch[intent.signer][intent.nonce.getLane()] = positionManager.liveVersion(intent.account, intent.marketId);
```

A narrower alternative is to return `fill.filled = 0` when a pinned intent's fill ends its epoch, so the sequence completes instead of holding the remainder.

---

---

#### L-15: Split settlement can round down a position's accrual base units
**Location:** `PositionManager:_settlePosition:449-460`  
**Severity:** Low | **Confidence:** 82%

**Root Cause:**
A split should change how a position's size is represented, not the base-unit exposure that accruals are paid on.

The settlement path truncates the converted size, stores it, and replaces the snapshot. Base units recomputed from these values can be a few wei lower than before. Charges are then computed on fewer units, which is a rounding in the trader's favor, and credits on fewer units, which is in the protocol's favor. The registry footprint uses the same formula, so the book stays consistent. The amount is a few base wei per position and has no material value.

**Impact:**
After a non-terminating split, a position's accrual base can drop by a few base wei: 1 base wei (1e-18 unit) for a 100.01-share NVDA/USD long after a 1:3 reverse split, and at most about 1,000 base wei (1e-15 unit) after a 1:999 reverse split. Later accrual credits and charges change by that fraction of a unit times the index change, many orders of magnitude below one USDC base unit. The market book follows the records, so the book does not diverge.

**Exploit Path:**
**Preconditions:** A position is open across a split whose factor does not convert its size exactly, and accruals are pushed after the position is touched.

1. A trader holds a long of 100.01 NVDA/USD (on the 0.01 step) at split factor 1e18, so its base units are 100,010,000,000,000,000,000.

2. The operator pushes a 1:3 reverse split (ratio 333,333,333,333,333,333). On the next touch, size = floor(100.01e18 * 333,333,333,333,333,333 / 1e18) = 33,336,666,666,666,666,633 and the snapshot becomes 333,333,333,333,333,333.

3. Base units are now floor(33,336,666,666,666,666,633 * 1e18 / 333,333,333,333,333,333) = 100,009,999,999,999,999,999, which is 1 base wei (1e-18 share) below the original.

4. A later accrual of, say, $1 per base share is settled on that base, a difference of 1e-18 USD. A 1:999 reverse split on the same size loses 10 base wei.

**Recommendation:**
Store the accrual base in the position and leave it unchanged on splits:

```solidity
// set on open, increase and reduce; untouched by split catch-up
uint256 baseUnits = pos.baseUnits;
int256 delta = _sideIndex(accrual, pos.size) - pos.accrualSnapshot;
return CashLib.cash(baseUnits.toInt256(), delta);
```

`PositionBookLib.footprintOf` should read the same stored value so the registry's open interest stays equal to the records.

---

---

#### L-16: Partial fills can leave a reduce-only GTC remainder that the minimum size makes unfillable, holding the nonce lane
**Location:** `TradeExecutor.sol:_sizeFill/_fillableNow:471-493, 508-518; PositionManager.sol:_requireSizeRules:378-385`  
**Severity:** Low | **Confidence:** 82%

**Root Cause:**
A GTC order should either remain fillable or be released. The trade door sizes reduce-only fills without the minimum-size rule, and the position manager enforces it only on the resulting position:

```solidity
// TradeExecutor.sol:_fillableNow
fillable = _toCurrentUnits(SignedMath.abs(intent.sizeDelta) - filledBefore, intent.sAtCreation, sNow);
if (intent.reduceOnly) fillable = _clampReduceOnly(fillable, buys, sizeBefore);

// PositionManager.sol:_requireSizeRules
if (SignedMath.abs(newSize) < minSize) revert BelowMinSize(marketId, newSize, minSize);
```

Partial fills can therefore reach a state in which the remainder is never executable, while `_progressAfter` still keeps the order in progress.

**Impact:**
The order's remainder cannot fill, and the nonce lane is held until the trader changes the position, a keeper cancels the sequence or the trader's lane invalidation takes effect. No value is lost.

**Exploit Path:**
**Preconditions:** A reduce-only GTC that allows partial fills is partly filled until the remaining position minus the unfilled remainder is positive but below the market's minimum size, and the position can no longer be reduced by one step without falling below the minimum.

1. On NVDA/USD (step 0.01, minimum 0.1) the trader holds a 0.3 NVDA long and signs a reduce-only GTC LIMIT sell of 0.25 NVDA allowing partial fills, at sequence 0 of a nonce lane.

2. The keeper fills 0.1 NVDA and then 0.1 NVDA. The position is 0.1 and progress is 0.2 of 0.25.

3. The keeper tries 0.05 NVDA (position would be 0.05) and 0.01 NVDA (position would be 0.09). Both revert with `BelowMinSize`.

4. Another intent signed at sequence 0 reverts with `SeqInProgress`. The nonce lane stays held until the trader adds to the position, a keeper calls `keeperCancelNonces`, or the trader's `invalidateLane` takes effect after 60 s.
Result: 0.05 NVDA of the order is unfillable and the nonce lane is blocked. No funds move.

**Recommendation:**
Complete a reduce-only GTC whose remainder can no longer be executed under the size rules:

```solidity
// in _sizeFill, after computing fill.filled for a GTC partial
if (fill.filled != 0 && intent.reduceOnly) {
    (, uint96 minSize) = marketRegistry.sizeRulesOf(intent.marketId);
    uint256 sizeAfter = SignedMath.abs(fill.sizeBefore + fill.delta);
    uint256 remainingNow = fillable - fillUnits;
    if (remainingNow < sizeAfter && sizeAfter < uint256(minSize) + stepSize) fill.filled = 0;
}
```

`fillable - fillUnits` is the order's remainder whenever the reduce-only clamp did not bind; when it binds the value equals `sizeAfter` and the condition is false. In the scenario above the order completes after the second fill, at 0.2 of 0.25, rather than holding the sequence.

---

---

#### L-17: Funding entries are paid in full to positions open only at the push instant
**Location:** `src/libraries/AccrualLib.sol:pushFunding:32-43`  
**Severity:** Low | **Confidence:** 70%

**Root Cause:**
Funding pays a position for holding exposure over a period. A position should receive only the share of an entry that matches the time it was held in that period.

Each push is a single point-in-time charge into the side index:

`src/libraries/AccrualLib.sol:pushFunding:32-43`
```solidity
int256 m = markup.toInt256();
int256 scale = usdPrice.toInt256() * int256(uint256(state.splitFactor));
deltaLong = CashLib.floorDiv((rate - m) * scale, int256(RATE_DIV));
deltaShort = CashLib.floorDiv((-rate - m) * scale, int256(RATE_DIV));
```

A position takes its snapshot when it is opened (`src/PositionManager.sol:_snapshotAccrual:615-618`) and settles the full difference later:

`src/PositionManager.sol:_accrued:586-590`
```solidity
int256 delta = _sideIndex(accrual, pos.size) - pos.accrualSnapshot;
return CashLib.cash(baseUnits.toInt256(), delta);
```

`src/MarketRegistry.sol:pushFunding:256-272` has no check on the time since the previous push. The audit brief states that nothing accrues between pushes and that operator accrual pushes have no frequency guard. It does not state that the whole entry goes to whoever is open at the push instant, or that the LP pays it when the book is imbalanced.

**Impact:**
A trader on the receiving side who opens just before a funding push and closes right after it collects the whole entry, net of the markup, for a hold of seconds. The trade is profitable only when the per-push rate exceeds the markup plus two commissions plus the spread. At per-push rates of 0.01% it is unprofitable whenever the keeper charges the market's commission cap: a $9.5M BTC round trip at the 0.06% commission cap pays $11,400 in commission for $950 of funding. At interval-sized rates such as 0.3%, the same 100 BTC position collects $28,500 before markup and commission, the same amount whether it is held for 1 s or for 8 hours. With the 0.1% markup cap and the 0.06% commission cap it nets $7,600 while the LP, as counterparty to the imbalance, pays $19,000. A paying-side holder can likewise step out across the push and avoid the entry, which the LP would otherwise have received.

**Exploit Path:**
**Preconditions:** Funding is pushed at predictable times with a per-push rate larger than the markup plus two commissions plus the spread, and the trader can get a fill shortly before the push and close shortly after it. At per-push rates of 0.01% the trade is unprofitable whenever the keeper charges the market's commission cap, so the issue is conditional on how the operator sizes and schedules funding pushes.

Setup (release configuration). BTC/USD has a 0.06% commission cap, a 0.1% funding markup cap and a 1% funding rate cap. BTC trades at $95,000 and there are no other BTC positions. Fills are at the mark (no spread).

1. The operator pushes BTC funding once per period at a known time, with a 0.3% rate for longs and the 0.1% markup.

2. Seconds before the push, a trader buys 100 BTC ($9,500,000) and pays 0.06% commission, $5,700.

3. The push adds (0.3% − 0.1%) × $95,000 = $190 to the long index. The trader's snapshot was taken before it, so the position is owed 100 × $190 = $19,000. _accrualGain lowers bookValue by the same $19,000.

4. Seconds later, the trader closes and pays another $5,700 of commission. The settlement credits the $19,000.

5. The trader nets $19,000 − $11,400 = $7,600 for a hold of seconds, and LP equity falls by $19,000. A trader who held the same position for the whole period would have received exactly the same $19,000. Without markup and commission the entry is 0.3% × $9,500,000 = $28,500 for either hold.

At a per-push rate of 0.01% and no markup the entry is $9.50 per BTC, $950 for the position, and the round trip loses $950 − $11,400 = −$10,450.

**Recommendation:**
Keep each funding push below the round-trip cost, through operations and the existing cap:
```solidity
// risk admin: per-market funding cap close to the intended per-push rate
// (for example a few basis points instead of 1%), with pushes made frequently or at randomised times
```
If entries must stay interval-sized, pro-rate the first entry by time held:
```solidity
// MarketRegistry.pushFunding: remember the previous push time per market
prevFundingAt[u.marketId] = lastFundingAt[u.marketId];
lastFundingAt[u.marketId] = uint64(block.timestamp);

// PositionManager: on the first funding settlement after opening, credit only
// entry * (lastFundingAt - openedAt) / (lastFundingAt - prevFundingAt), the rest to the book
```
The pro-rated version needs a funding index separate from dividends and rolls.

---

---

*This report reflects the scoped codebase at `/Users/asen/ai-audit-repos/PAG/ostium-v3-91187f3-scope`*
