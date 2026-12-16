# USDRIF and USDT0 price policy

This is BitChill's price standard for USDRIF and USDT0 purchases, and how BitChill's off-chain controls
enforce it. The RootstockCollective grant proposal
([2611 Grant] BitChill, [forum thread](https://gov.rootstockcollective.xyz/t/2611-grant-bitchill-v2-audit-and-relaunch-of-non-custodial-bitcoin-dca/1022))
says this policy is published with Milestone 1, where it is listed as the DEX capacity policy.

The controls are built with this grant's funding. USDRIF and USDT0 open for deposits once they are in.
The policy needs no change to the smart contracts.

Operational details of the off-chain controls described here, such as how the probe samples the pools,
may change if the final implementation requires it. Such changes do not alter the 0.5% and 0.75% limits
or the reporting and publication commitments in this document.

The price standard does not apply to DOC. DOC buys rBTC through Money On Chain's redemption at the
oracle price, less Money On Chain's 0.15% fee, not through a pool. It has no price impact as long as
redemption is open.

## Terms

- **Keeper:** BitChill's automated job that sends the weekly purchase transaction.
- **Data service:** BitChill's service that tracks schedules and decides which ones are admitted.
  Together with the keeper, these are the off-chain controls.
- **Route:** where a coin's deposits wait between purchases: idle in the contract, or lent on LayerBank
  (yield mode).
- **Group:** all purchases of one coin on one route. Each group goes through the pools as one swap
  inside the weekly transaction.
- **Price impact:** how much less a purchase gets because its own size moves the pool's price. The
  larger the purchase, the worse its average price.
- **Revert:** a transaction fails on chain. Nothing in it happens, and no funds move.
- **Owner:** the owner of BitChill's contracts, a Safe multisig.
- **WRBTC:** wrapped rBTC, the token form of rBTC that the pools trade. Users withdraw native rBTC.

## The problem

USDRIF and USDT0 schedules buy rBTC through Uniswap V3 pools on Rootstock:

- USDT0 → WRBTC through the USDT0/WRBTC 0.30% pool
  ([`0xaeF6fABf3b0C9e5F9d6D5170AfC703A633479Bbd`](https://rootstock.blockscout.com/address/0xaeF6fABf3b0C9e5F9d6D5170AfC703A633479Bbd)).
- USDRIF → USDT0 through the USDRIF/USDT0 0.05% pool
  ([`0xD845702af381f0405661747a6a20bde0401A19d6`](https://rootstock.blockscout.com/address/0xD845702af381f0405661747a6a20bde0401A19d6)),
  then USDT0 → WRBTC through the same 0.30% pool.

Both coins therefore share one USDT0/WRBTC pool. Capacity belongs to that pool, not to each coin.

The keeper buys for all due schedules together, once a week, normally in one transaction. Batching is
what keeps gas low enough for small purchases. But a large batch moves a thin pool, and every user in
it shares the worse price. BitChill does not split a batch into several transactions to get
a better price. Instead, the controls limit how much purchase volume is admitted into each week's
batch.

## The standard

The standard measures the **cost of a purchase in the pools**: pool fees plus price impact, across
every pool the purchase goes through, against the pools' own price before the weekly transaction. A
group later in the transaction therefore also pays for the impact of the groups before it.

- **Admission limit: 0.5%.** A schedule is admitted only if every projected weekly purchase of its pool
  stays under 0.5% in pool fees plus price impact. Schedules that do not fit are queued.
- **Execution limit: 0.75%.** Any purchase whose pool fees plus price impact would be above 0.75% is
  rejected.
- **BitChill's fee comes on top of both limits.** It is a share of the rBTC each purchase produces.

The same limits apply to both coins. USDRIF pays two pool fees (about 0.35% in total, against 0.30% for
USDT0), so it has less room for price impact.

Two market prices are not part of the standard, because batch size does not cause them and BitChill
cannot change them:

- the **pool premium**: the USDT0/WRBTC pool can price rBTC above the Money On Chain oracle;
- the **USDRIF discount**: the USDRIF/USDT0 pool can price USDRIF below one USDT0.

So a purchase that meets the standard can still be further below the oracle price. With the figures
below, a USDRIF purchase at the 0.75% limit would get about 1.45% less rBTC than the oracle price
implies, before BitChill's fee. That combines 0.75% in pool fees and impact, the 0.19% premium and the
0.52% discount, which compound rather than add. Users see the premium and the discount before they
deposit.

## Market measurements at block 9,406,075

These figures were measured on Rootstock mainnet at block 9,406,075 (12 November 2026), through
Uniswap's QuoterV2 contract (`0xb51727c996C68E60F598A923a5006853cd2fEB31`), which reports what a swap
would return without making it. They describe the market at that block. They are not limits, and they
change as pool liquidity changes.

**Small purchases against the oracle.** The Money On Chain BTC/USD oracle read USD 71,520.15. Before
BitChill's fee:

| Coin | rBTC below the oracle price | Made up of |
|---|---|---|
| USDT0 | about 0.49% | 0.30% pool fee, about 0.19% pool premium |
| USDRIF | about 1.05% | about 0.35% pool fees, about 0.19% pool premium, about 0.52% USDRIF discount |

The parts are rounded and compound, so they do not add up exactly.

**Price impact by purchase size.** Impact is how much less rBTC per dollar a purchase gets than a
1-token purchase through the same pools. Cost is impact plus pool fees, which is what the standard
limits.

| Purchase size (USD) | Impact | USDT0 cost | USDRIF cost |
|---|---|---|---|
| 500 | 0.07% | 0.37% | 0.42% |
| 1,000 | 0.14% | 0.44% | 0.49% |
| 1,500 | 0.21% | 0.51% | 0.56% |
| 2,000 | 0.28% | 0.58% | 0.63% |
| 3,000 | 0.42% | 0.72% | 0.77% |

Almost all of the impact comes from the USDT0/WRBTC pool.

**Weekly capacity at that block.** Under the 0.5% admission limit, a week's purchases could total
about USD 1,400 if they were all USDT0 on one route, or about USD 1,100 if they were all USDRIF on one
route, whose fees are higher. These are the figures behind the USD 1,000–1,500 in the proposal.

With more than one group, how much fits depends on how the week's purchases are split between groups,
and it is often less. The limit applies to each group separately, and each group's swap starts at the
price the groups before it left in the shared USDT0/WRBTC pool. So a later group pays for the impact of
the earlier ones as well as its own. At that block, for example:

- USD 400 of USDRIF, then USD 600 of USDT0: costs of about 0.41% and 0.49%, USD 1,000 in total.
- USDT0 split evenly between idle and yield mode: about USD 950 in total.

These are measurements at that block, not caps: capacity can grow as pool liquidity improves. At that
block, small purchases met the standard.

## How schedules are admitted, queued and placed

**Admission.** The controls keep a projection of the purchases each group will make in each week of a
4-week cycle. The app offers purchases every 1, 2 or 4 weeks, so the pattern repeats every 4 weeks. A
new schedule is admitted only if, with it added, every group in every projected week stays under 0.5%.
The test checks all groups, not only the new schedule's own: a USDRIF schedule also adds load to the
USDT0/WRBTC pool that USDT0 purchases use.

**The queue.** A schedule that does not fit waits in a queue, first come, first served for both coins.
Each time capacity frees up or grows, the controls go through the queue in that order and admit every
schedule that fits. A large schedule at the front does not block smaller ones behind it, so it may wait
longer than they do. There is no set waiting time: a schedule is admitted only when there is capacity.

**Placement.** A new 2- or 4-week schedule is placed in the earliest week, from the next one, where its
whole purchase pattern fits. A weekly schedule uses every week.

**Changes.**

- A lower purchase amount keeps the schedule's place and frees capacity at once.
- A higher purchase amount is tested like a new request, and the schedule then counts as a request
  made at the time of the increase. If it fits, it stays admitted, but if the keeper must leave out the
  newest requests (see Execution), it goes before schedules that are older than the increase. If it
  does not fit, the whole schedule waits in the queue from that time, not just the increase: the
  contract buys the stored amount, so the keeper cannot buy only the old amount. A schedule that is
  already waiting and increases its amount also takes its queue place from the time of the increase.
- A period change that adds new purchase weeks is tested the same way.
- Changes made directly on the contract, without the app, follow the same rules.
- A USDRIF or USDT0 schedule with a period other than 1, 2 or 4 weeks, which can only be set directly on
  the contract, is never bought and uses no capacity. The user can change it to a supported period.
- A paused schedule keeps its capacity until its next purchase week. If it is resumed before then, it
  joins that purchase as normal. A resume made only minutes before the purchase may not be final when
  the keeper runs; that purchase is then left out, like any other (see Execution). If it is still
  paused at that week, or its balance cannot cover a purchase, it gives up its capacity. When it can
  buy again, it goes through admission like a new request and may wait in the queue.

A schedule that waits keeps its funds, and the user can withdraw them (in yield mode, subject to the
lending venue's liquidity).

## Execution

Each week the keeper sends the due purchases together. Within the transaction, USDRIF groups go before
USDT0 groups, because USDRIF has less room for price impact. The admission test adds load in the same
order. This order does not change anyone's place in the queue.

Before sending, the keeper quotes all pools at one block. If any group's quoted cost is above 0.75%,
the keeper leaves out the newest requests first, across every group that shares the pool, until all
groups meet 0.75%. It does not split the batch.

The keeper also sets each group's minimum rBTC output so that a purchase costing more than 0.75%
against the pools' price at the quote block cannot succeed. If the pool has moved by the time the
transaction is mined and a purchase would cost more, the whole transaction reverts. That includes
DOC purchases in the same transaction: nothing is bought for anyone, and no funds move. Because the
keeper quotes just before sending, this happens only if something changes in between: another trade or
a withdrawal of liquidity in the pools, or a purchase amount larger than the one quoted. The keeper
treats a revert as a failed run. In the same run it can send the other groups again on their own, but
it does not quote a DEX pool again. A retry with new quotes is a new run.

**Purchases that are left out.** If liquidity falls so far that a group's quoted cost would pass 0.75%,
the newest requests are left out first, and the purchases that go out still meet 0.75%.

- A 2- or 4-week purchase that is left out is moved to a later week that has room before its next due
  date. It is the same single purchase, made later. If no week has room, that purchase is skipped, and
  the schedule continues on its normal dates.
- A weekly purchase that is left out is skipped. The next week is its normal purchase.
- If a schedule's first purchase is left out, the schedule is placed again.

The contract does not catch up missed purchases, so a purchase is never doubled. The funds stay in the
schedule, which runs one period longer for each skipped purchase.

## The capacity probe

The controls set capacity from a probe that only reads prices. It cannot send transactions or move
funds.

- It quotes each pool separately, at a range of purchase sizes, at blocks that are final.
- Each sample is compared with the pool's own price at the same block. It therefore measures only what
  a purchase costs in that pool, fees and price impact: a change in the BTC price between samples does
  not affect it.
- Capacity uses a conservative value: medians over about a day, and the lowest of those over about a
  week. A lasting fall in liquidity shows within about a day. A rise must hold for about a week before
  it adds capacity. This makes it hard for a short spike in liquidity, or a pool moved on purpose, to
  admit schedules.
- If the probe's data is out of date, no new schedule is admitted. Admitted schedules keep buying,
  still subject to the 0.75% execution limit.

## The on-chain floor

The off-chain controls cannot override the contracts. Every USDRIF and USDT0 purchase must also meet an
on-chain floor, or it reverts.

- **Minimum output.** The contract that makes USDRIF and USDT0 purchases swaps with a minimum rBTC
  output: the higher of the keeper's minimum and an oracle floor. After the swap, it credits only the
  WRBTC that actually arrived.
- **Oracle floor.** The floor is a percentage of the rBTC that the Money On Chain BTC/USD oracle implies
  for the input. It assumes 1 USDRIF = 1 USDT0 = 1 USD, so if either coin trades far enough below one
  dollar, its purchases revert rather than buy at that price. If the oracle reports its price as not
  valid, the purchase reverts.
- **Launch value and bound.** The floor is 97% at launch, so a swap can return at most 3% less rBTC than
  the oracle implies, before BitChill's fee. The owner can change it, but never below 95%, a constant in
  the code, or above 100%.
- **The oracle.** The owner can replace the oracle in one transaction. That change is not bounded in
  code. Planned changes to this oracle get 14 days' notice. If the current oracle fails or becomes
  unsafe, it may be replaced without notice, and the reason and the old and new oracle addresses are
  then published.

The floor is a backstop for a missing, stale or hostile keeper minimum. It is not the price standard: a
purchase can meet a 97% floor and still cost far more than 0.75%. The keeper sets its minimum to meet
the standard. The contract enforces that minimum, scaled to the actual input, but the standard itself
is off-chain policy: the contract does not check how the minimum was chosen. The keeper quotes and checks
before sending, through the public mempool, so it cannot see transaction ordering at inclusion.
An account that moves a pool around the weekly transaction (a sandwich) can make a purchase execute at a
worse price than the quote, as far down as the minimum the keeper set or, if that minimum is stale or
looser, the on-chain floor. This applies to the USDRIF and USDT0 routes only, not to DOC through Money
On Chain.

## Deposit pauses

The owner can pause new deposits for one coin on one route. The pause blocks only new schedules and new
deposits. Purchases, schedule changes and withdrawals continue.

The USDRIF and USDT0 contracts are deployed at relaunch, but the app does not offer deposits in them
until their controls are in. After they open, the deposit pause is an emergency brake, for example for
an incident at the lending venue. It is not used to manage capacity: admission and the queue do that.

## What users see before they deposit

Before depositing, users see the pool premium against the oracle and the USDRIF discount against
USDT0. After that, the app shows whether each schedule is admitted or waiting.

## Reporting, tests and opening

**Monthly reports** include how many schedules the capacity controls admitted or queued and how many
purchases they rejected. They also summarise keeper exclusions: batch date, mode, reason, and whether the
purchase went out in a later batch. Admission decisions happen off chain, so these counts come from
BitChill, not from the blockchain. Every executed purchase and its price are on chain, so anyone can
compare what each purchase cost with the pools' prices.

**Acceptance-test results** for the controls are published before USDRIF and USDT0 open for deposits.
Milestone 4 requires both coins to be open by day 90 after relaunch, with the controls running and
these results published.

**Market-liquidity exception.** If the controls are running but the published capacity probe shows that
a pool cannot take even a minimum purchase (USD 25) within the standard, that coin stays closed for
market reasons.

**What is private.** The keeper and the data service are private, like the rest of BitChill's
off-chain code. Deposits, purchases and their prices are on chain. The on-chain floor applies to every
purchase, whatever the controls do. The controls are tested and reviewed before USDRIF and USDT0 open,
but they are not part of the smart-contract audit. Like any new software, they may be adjusted after
opening.

## Code references

At tag `audit/zealynx-scope` (commit `6e9a92f4`):

- Minimum output and measured WRBTC: `PurchaseUniswap._purchaseRbtc` (`src/PurchaseUniswap.sol`).
- Oracle floor and validity check: `PurchaseUniswap._getAmountOutLowerBound`.
- Floor setter and bound: `setAmountOutMinimumPercent`, `MIN_AMOUNT_OUT_MINIMUM_PERCENT` (95%).
- Launch floor: `DEFAULT_AMOUNT_OUT_MINIMUM_PERCENT` (97%) in `script/Constants.sol`.
- Oracle replacement: `PurchaseUniswap.setMocOracle`.
- Deposit pause: `OperationsAdmin.setDepositsPaused`, checked in `createDcaSchedule` and `depositToken`
  (`src/DcaManager.sol`).
- Launch swap paths: `script/DeployFinal.s.sol`.
