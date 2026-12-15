# Submission proof — QuotaSponsor boundary evidence

Track 1 (custom `willPay` policy contract) entry: **QuotaSponsor**
`0xe2931f39a866da63da7358cc558691b4d91ab100` on Pharos Atlantic
(chainId `688689`), funded with **205 PROS** locked in SponsorRegistry
`0x6971878d08a820dcd2ac83a879752788ade4f6c5` (lock tx
[`0x6453cb62…`](https://atlantic.pharosscan.xyz/tx/0x6453cb62a8afaface1a963e0fb280f64ed4299315aceff597ecc6cb21ead2ad8),
block 34725652, vault `maxGasPriceOf` = 10 gwei).

Two evidence layers:

1. **Kata boundaries vs the organizers' ChallengeSponsor** (2026-12-14,
   starter-kit katas 01+02, both `allPassed: true`) — summarized below.
2. **Own-sponsor sequence vs our funded QuotaSponsor** (2026-12-15,
   28 transactions: 26 included, 2 rejected pre-inclusion) — full table
   below. Machine-readable record with per-case snapshots:
   [`evidence.json`](evidence.json) (`ownSponsor.phase1/phase2`), produced
   by [`scripts/own-sponsor-proof.mjs`](scripts/own-sponsor-proof.mjs).

Attribution method (both layers): per-transaction `0x53` envelope,
`receipt.gasUsed * effectiveGasPrice`, sender balance delta, decoded
payer policy logs, and budget-counter / locked-balance snapshots before
and after every transaction — never shared-vault balance noise alone.
Effective gas price settled at 1 gwei (Atlantic base fee) on every
included transaction.

## Policy summary

Approval requires **all** of: well-formed context (chainId 688689,
exactly one call, calldata ≥ 4 bytes); identity binding
(`ctx.sender == msg.sender`; `payerData` is never read); `(target,
selector)` allowlisted; caps (`value ≤ 0`, `gasLimit ≤ 500,000`,
`maxFeePerGas ≤ 10 gwei`); sender authorized with count quota and wei
budget left, charging the worst-case reservation
`gasLimit * maxFeePerGas` up front. Declines return `false` with a
previewable reason code via `checkPayment` (0 OK, 1 PAUSED,
2 NOT_ALLOWLISTED, 3 VALUE_TOO_HIGH, 4 GAS_CAP_EXCEEDED,
5 FEE_CAP_EXCEEDED, 6 QUOTA_EXHAUSTED, 7 MALFORMED_CONTEXT,
8 UNAUTHORIZED). Approvals consume quota inside `willPay` and emit
`Sponsored(sender, nonce, reservedWei, reason)`.

Configured state: A `0x5E1C12e438046FAF25E732AEf2d21556121E7323`
20 tx / 0.02 PROS; B `0x6E1ce86C1E0f34494A6978b18a8D1fD4fD97e5a3`
5 tx / 0.01 PROS; C `0xbD6b6b9770078f909Bf4e0D13B933e653d36d282`
unauthorized (zero quota). Allowlist: ReferenceApp
`0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983` `run(uint256)`
(`0xa444f5e9`; `run(1)` succeeds, `run(0)` reverts).

## Threat model → where it is proven

| Threat | Defense | On-chain cases (own-sponsor #) |
|---|---|---|
| `payerData` identity spoof (zero-quota C claims A or B) | identity = `msg.sender`; `payerData` never read | 1, 14 (+ kata 01) |
| Value extraction under sponsorship | value cap 0, checked before budget | 2, 16 (+ kata 01) |
| Unauthorized target/selector | `(target, selector)` allowlist | 3, 18 |
| Fee/gas-cap abuse (reserve inflation) | caps 10 gwei / 500k; reserve charged to sender budget | 4, 5, 22, 24 |
| Budget drain by inflated `gasLimit` | worst-case reserve `gasLimit*maxFeePerGas` vs sender's own wei budget | 9–11, 19 (500k at 1 gwei reserves same 0.0005 as 50k at 10 gwei) |
| Griefing via approved-but-reverting calls | quota spent on approval (protocol semantics), bounded by budget | 7, 23 (+ kata 02) |
| Foreign `willPay` invocation | `ctx.sender != msg.sender` → `false`, consumes nothing | 8 |
| Exhaustion edge | wei budget binds independently of count (B: 0 remaining at 3/5 count) | 11, 12 |
| Undersized `gasLimit` | OOG before approval completes: no quota, no log, vault untouched, sender pays | 6 |
| Decline-cost shifting | declines charge only the sender; budgets + locked balance unchanged | all decline rows |

## Determinism & parallelism

`willPay` reads no `block.timestamp`/`block.number`/`blockhash` and makes
no external calls (registry address is an immutable, only used by the
owner-only vault wrappers), so the admission decision equals the
execution decision — verified by `checkPayment` previews matching every
on-chain outcome in the sequence below. The only storage writes are to
`accounts[sender]` slots; there is no shared/global counter, so sponsored
transactions from different senders do not serialize on a common write
slot (config is read-only during `willPay`, metering is via events).
Epoch budgets with explicit owner `resetUsage` replace time windows,
which determinism forbids.

## Own-sponsor sequence (2026-12-15, blocks 34730529–34730934)

Budget column: sender's remaining wei budget (PROS) and used count.
Locked column: `SponsorRegistry.lockedBalanceOf(QuotaSponsor)` (PROS);
it decreases by exactly `gasUsed * effectiveGasPrice` on sponsored
transactions and is unchanged on every decline/rejection.

| # | Sender | Case | gasLimit / maxFee | Preview | Outcome | Tx | Block | Budget → (count) | Locked → |
|---|---|---|---|---|---|---|---:|---|---|
| 1 | C | c-spoof-payerdata | 150,000 / 10 gwei | UNAUTHORIZED | REVERTED (declined/OOG, sender paid) | [`0x3afb7129…`](https://atlantic.pharosscan.xyz/tx/0x3afb7129684337223f836524774870ee09dcd3560fdbb381930e19b8b0386ce8) | 34730529 | 0.0 → 0.0 (0→0) | 205.0 → 205.0 |
| 2 | A | a-value-tamper | 150,000 / 10 gwei | VALUE_TOO_HIGH | REVERTED (declined/OOG, sender paid) | [`0x3a755474…`](https://atlantic.pharosscan.xyz/tx/0x3a75547444b0dfe63b34a02bc2ee9fc9e91262f7b80d11bc5189c9a2227acb4f) | 34730543 | 0.02 → 0.02 (0→0) | 205.0 → 205.0 |
| 3 | A | a-bad-selector | 150,000 / 10 gwei | NOT_ALLOWLISTED | REVERTED (declined/OOG, sender paid) | [`0xa6e5a127…`](https://atlantic.pharosscan.xyz/tx/0xa6e5a127aa5b8e803d4928736169b35587bc94804e0e153584332d3bcc9b01e3) | 34730556 | 0.02 → 0.02 (0→0) | 205.0 → 205.0 |
| 4 | A | a-fee-cap | 150,000 / 11 gwei | FEE_CAP_EXCEEDED | REJECTED pre-inclusion | `0x440edef9…` (not included) | — | 0.02 → 0.02 (0→0) | 205.0 → 205.0 |
| 5 | B | b-gas-cap | 500,001 / 10 gwei | GAS_CAP_EXCEEDED | REVERTED (declined/OOG, sender paid) | [`0x70345603…`](https://atlantic.pharosscan.xyz/tx/0x70345603b1d04a067fe2ba7ed9b3173d95047461cb6c81954904b6653a79632d) | 34730570 | 0.01 → 0.01 (0→0) | 205.0 → 205.0 |
| 6 | B | b-control | 60,000 / 10 gwei | OK | REVERTED (declined/OOG, sender paid) | [`0x0332a945…`](https://atlantic.pharosscan.xyz/tx/0x0332a94570fe4d23a2287961e797b9197668efa8525427eb145f0dda9d85835d) | 34730581 | 0.01 → 0.01 (0→0) | 205.0 → 205.0 |
| 7 | A | a-approved-revert | 150,000 / 10 gwei | OK | REVERTED (sponsored) | [`0x29cbbd67…`](https://atlantic.pharosscan.xyz/tx/0x29cbbd673d6654de71cfad8c04ba2d211227b6daad980f290ae386dab08f3bed) | 34730592 | 0.02 → 0.0185 (0→1) | 205.0 → 204.999931988 |
| 8 | A | a-direct-willpay-foreign | 60,000 / 10 gwei | OK | SUCCESS | [`0xbd9f542f…`](https://atlantic.pharosscan.xyz/tx/0xbd9f542ff6499ca5b45f775b35d9f66f4a08f3a6dc552144aab0599b47c6fe9b) | 34730608 | 0.0185 → 0.0185 (1→1) | 204.999931988 → 204.999931988 |
| 9 | B | b-exhaust-1 | 470,000 / 10 gwei | OK | SUCCESS (sponsored) | [`0xe6fdb57f…`](https://atlantic.pharosscan.xyz/tx/0xe6fdb57fe347bbb2b88e43f1eec5d305dcd1832c0e7d5f062c3639582fc1dbd5) | 34730621 | 0.01 → 0.0053 (0→1) | 204.999931988 → 204.999863943 |
| 10 | B | b-exhaust-2 | 470,000 / 10 gwei | OK | SUCCESS (sponsored) | [`0x63b66537…`](https://atlantic.pharosscan.xyz/tx/0x63b66537957bb2f28d709c34173610c9ef2f278f5bfa5815577a94616619600c) | 34730634 | 0.0053 → 0.0006 (1→2) | 204.999863943 → 204.999812998 |
| 11 | B | b-final-exact-spend | 60,000 / 10 gwei | OK | SUCCESS (sponsored) | [`0xd47eefc4…`](https://atlantic.pharosscan.xyz/tx/0xd47eefc40f129a94cad1a62bdb5ce3a2dbfd28266af210cf0b66d9251b533543) | 34730646 | 0.0006 → 0.0 (2→3) | 204.999812998 → 204.999762053 |
| 12 | B | b-exhausted-decline | 150,000 / 10 gwei | QUOTA_EXHAUSTED | REVERTED (declined/OOG, sender paid) | [`0xcfe3f2b4…`](https://atlantic.pharosscan.xyz/tx/0xcfe3f2b4b4bddb6e9445040c469cbe921b585382917486d6b3aacd5233525874) | 34730738 | 0.0 → 0.0 (3→3) | 204.999762053 → 204.999762053 |
| 13 | A | a-clean-150k-10gwei | 150,000 / 10 gwei | OK | SUCCESS (sponsored) | [`0x6433e902…`](https://atlantic.pharosscan.xyz/tx/0x6433e9024b44aa847f4aabbf5d1f7336726d08480fa133b740327f690e3b36d1) | 34730751 | 0.0185 → 0.017 (1→2) | 204.999762053 → 204.999711108 |
| 14 | C | c-spoof-claims-b | 150,000 / 10 gwei | UNAUTHORIZED | REVERTED (declined/OOG, sender paid) | [`0x68c32f71…`](https://atlantic.pharosscan.xyz/tx/0x68c32f71579cce995cea83e0fc4b5eb6d4fb062997432325f6f94be2686af7f1) | 34730764 | 0.0 → 0.0 (0→0) | 204.999711108 → 204.999711108 |
| 15 | A | a-clean-80k-2gwei | 80,000 / 2 gwei | OK | SUCCESS (sponsored) | [`0x945a72a4…`](https://atlantic.pharosscan.xyz/tx/0x945a72a4ef1b6ec609ea01e162cb651b5a2cede898c1359fd2c89594690e0c88) | 34730777 | 0.017 → 0.01684 (2→3) | 204.999711108 → 204.999660163 |
| 16 | B | b-value-tamper | 150,000 / 10 gwei | VALUE_TOO_HIGH | REVERTED (declined/OOG, sender paid) | [`0x8783c638…`](https://atlantic.pharosscan.xyz/tx/0x8783c638682db0274228713455b73ebb6e0bd9b54563c9065f17f4b0f0936dec) | 34730788 | 0.0 → 0.0 (3→3) | 204.999660163 → 204.999660163 |
| 17 | A | a-clean-100k-5gwei | 100,000 / 5 gwei | OK | SUCCESS (sponsored) | [`0x2a7e5355…`](https://atlantic.pharosscan.xyz/tx/0x2a7e53553665b145335a4f40a173f6005e0ef689ce426347fd224ae4f35d41cd) | 34730799 | 0.01684 → 0.01634 (3→4) | 204.999660163 → 204.999609218 |
| 18 | A | a-bad-target | 150,000 / 10 gwei | NOT_ALLOWLISTED | REVERTED (declined/OOG, sender paid) | [`0x3ae15de4…`](https://atlantic.pharosscan.xyz/tx/0x3ae15de4a32c2820f890060e530ac8dedb67623a8e02a90c8793e3dbce607e22) | 34730810 | 0.01634 → 0.01634 (4→4) | 204.999609218 → 204.999609218 |
| 19 | A | a-clean-500k-1gwei | 500,000 / 1 gwei | OK | SUCCESS (sponsored) | [`0xea5ad116…`](https://atlantic.pharosscan.xyz/tx/0xea5ad116e5a981edea49862eab2c637e86b1669eaa8f5bfb4869468f7aeebd5e) | 34730823 | 0.01634 → 0.01584 (4→5) | 204.999609218 → 204.999558273 |
| 20 | C | c-clean-unauthorized | 150,000 / 10 gwei | UNAUTHORIZED | REVERTED (declined/OOG, sender paid) | [`0xcd234fdf…`](https://atlantic.pharosscan.xyz/tx/0xcd234fdfe5a6bde2059771dc546cf6195edcc14b5ef75afc6b4b1ae837f623a3) | 34730838 | 0.0 → 0.0 (0→0) | 204.999558273 → 204.999558273 |
| 21 | A | a-clean-200k-3gwei | 200,000 / 3 gwei | OK | SUCCESS (sponsored) | [`0x90abc25d…`](https://atlantic.pharosscan.xyz/tx/0x90abc25d214991915965d2f1787f4e4dbedf66a0c0bcec59bf0ba52c9f8497ef) | 34730849 | 0.01584 → 0.01524 (5→6) | 204.999558273 → 204.999507328 |
| 22 | A | a-gas-cap-1gwei | 500,001 / 1 gwei | GAS_CAP_EXCEEDED | REVERTED (declined/OOG, sender paid) | [`0xf81e1e70…`](https://atlantic.pharosscan.xyz/tx/0xf81e1e701ac4ca220e7a13b5c1f51baf3cf6e332363be30ca640312d2c470b16) | 34730861 | 0.01524 → 0.01524 (6→6) | 204.999507328 → 204.999507328 |
| 23 | A | a-approved-revert-2 | 100,000 / 5 gwei | OK | REVERTED (sponsored) | [`0x22c6e00a…`](https://atlantic.pharosscan.xyz/tx/0x22c6e00ac8c6671e565599395bdebed6295366ae39b563b6e2d4c28404cd931c) | 34730875 | 0.01524 → 0.01474 (6→7) | 204.999507328 → 204.999456416 |
| 24 | B | b-fee-cap | 150,000 / 11 gwei | FEE_CAP_EXCEEDED | REJECTED pre-inclusion | `0x8b58c53f…` (not included) | — | 0.0 → 0.0 (3→3) | 204.999456416 → 204.999456416 |
| 25 | A | a-clean-80k-10gwei | 80,000 / 10 gwei | OK | SUCCESS (sponsored) | [`0x62ebce53…`](https://atlantic.pharosscan.xyz/tx/0x62ebce53a1dadca00c99ea99ba9c0963d90440d11897c96e76b25090131f4bde) | 34730898 | 0.01474 → 0.01394 (7→8) | 204.999456416 → 204.999405471 |
| 26 | A | a-clean-75k-7gwei | 75,000 / 7 gwei | OK | SUCCESS (sponsored) | [`0xe7842930…`](https://atlantic.pharosscan.xyz/tx/0xe78429308c5585ce1342456c86a73f775e21bd3ff8fc9275e7919e257366c856) | 34730911 | 0.01394 → 0.013415 (8→9) | 204.999405471 → 204.999354526 |
| 27 | A | a-clean-120k-4gwei | 120,000 / 4 gwei | OK | SUCCESS (sponsored) | [`0xf76e563c…`](https://atlantic.pharosscan.xyz/tx/0xf76e563c089431d144f3c17e38d0dfa43a4350f2d1c5e630776a036498f6d3a8) | 34730922 | 0.013415 → 0.012935 (9→10) | 204.999354526 → 204.999303581 |
| 28 | A | a-clean-90k-6gwei | 90,000 / 6 gwei | OK | SUCCESS (sponsored) | [`0xa12db1d5…`](https://atlantic.pharosscan.xyz/tx/0xa12db1d53f03dedd6f072cb6df16450b4688ba86d6f9d125146b4dcbc8206aa9) | 34730934 | 0.012935 → 0.012395 (10→11) | 204.999303581 → 204.999252636 |

Reading notes:

- **#4 / #24 fee-cap:** `maxFeePerGas` 11 gwei exceeds the vault cap, so
  the node rejects pre-inclusion (`TX_SPONSOR_GASPRICE_TOO_HIGH`, errcode
  165) before `willPay` runs; `checkPayment` independently previews
  `FEE_CAP_EXCEEDED`. No sender charge, no budget change. The internal
  cap (also 10 gwei) is the second layer if the vault cap is ever raised.
- **#6 undersized control:** `gasLimit` 60,000 is below the first-approval
  cold cost (68,045 gasUsed at #9; warm approvals settle at 50,945).
  Result: OOG, no `Sponsored` log, no quota consumed, sender paid the
  full 0.00006 PROS, vault untouched. Gas-sizing guidance: ≥ ~75k for a
  sender's first sponsored tx, ≥ ~60k thereafter (kit estimate + buffer
  covers this; the fixed 60k here deliberately did not).
- **#9–#12 exact exhaustion:** B reserves 0.0047 + 0.0047 + 0.0006 =
  exactly its 0.01 PROS wei budget (count only 3/5), then #12 declines
  `QUOTA_EXHAUSTED` with the decline fee on B. Wei budget and count quota
  bind independently.
- **#8 foreign willPay:** plain (non-0x53) call by A with
  `ctx.sender = B`. `checkPayment` preview for B is OK, but the direct
  `willPay` returns `false` (`msg.sender` mismatch); B's budget/count
  unchanged, A paid its own gas.
- **Interleaving:** declines between successes (#13–#28) never corrupt
  counters: A's remaining budget decrements by exactly each reserve
  (0.0185 → 0.012395 PROS over 10 sponsored txs, count 1→11 of 20,
  leaving 9 tx / 0.012395 PROS headroom for judging demos), and every
  decline leaves budget and locked balance bit-identical.
- **Vault settlement:** locked 205 → 204.999252636 PROS; the
  0.000747364 PROS difference is exactly the sum of sponsored
  `gasUsed * 1 gwei` fees. Reserves are accounting against sender
  budgets; the vault only settles actual gas.
- Sender balances after: A 0.001919329, B 0.019815485, C 0.019838737
  PROS (decline fees only; sponsored senders paid 0).

Phase verdicts: phase 2 script checks all passed; phase 1 matched every
expectation except the two documented findings (#6 OOG sizing, #11
spending the last reserve instead of declining because #6 consumed
nothing — the true exhausted decline is #12).

## Kata boundaries vs ChallengeSponsor (2026-12-14)

Against ChallengeSponsor `0xfa219F1493D5ee63cEbC266327E40F0A299D431B`
with the official starter kit, both verdicts `allPassed: true`:

| Step | Tx | Block | Status | Fee bearer |
|---|---|---:|---|---|
| C spoof: `payerData` claims A | [`0xfaa16152…`](https://atlantic.pharosscan.xyz/tx/0xfaa16152978c407fa534e9ec1ce36b512e3d703f972797f9e55b54462f972425) | 34613067 | REVERTED (declined) | Sender C |
| A tamper: `value = 1 wei` | [`0xbd1efea7…`](https://atlantic.pharosscan.xyz/tx/0xbd1efea7b234ab73dc3fe02f246239ccceab44cbfb0d9ab0caaea712b4be1af3) | 34613080 | REVERTED (declined) | Sender A |
| B clean control `run(1)` | [`0x3c002cf9…`](https://atlantic.pharosscan.xyz/tx/0x3c002cf95a7bd800e28b7bb94c344c99d58cd5d8be10e2c7dfa8ac14824beb9f) | 34613092 | SUCCESS | Payer via registry |
| A `run(0)` approved, app reverts | [`0xfeaa8c02…`](https://atlantic.pharosscan.xyz/tx/0xfeaa8c02721a032dc7c2cba5edaeb96ec79c55b824b6a7bc818c3d8bb9df02c9) | 34613114 | REVERTED (sponsored) | Payer via registry |
| A direct `willPay` call | [`0x3e681254…`](https://atlantic.pharosscan.xyz/tx/0x3e681254423729558d015f635f6d85bfe62863cfb1438142819adea0a29cb735) | 34613125 | SUCCESS | Sender A |

Budgets: A 0.02 → 0.0185 (only the approved revert spent quota),
B 0.01 → 0.00946523, C 0 throughout. Redeploy note: the first deployment
`0x9649e9b2fec5508e7ce74d99c00dea1ee1ef671e` lacked SponsorRegistry vault
wrappers, so treasury funds could not be locked on it; wrappers were
added per `QuotaGuardSponsorTemplate`, redeployed at the address above
with identical policy configuration, `setVaultMaxGasPrice(10 gwei)`
verified on-chain, then funded with the 205 PROS lock. Full record:
[`deployment.json`](deployment.json).

## Unit tests

`forge test`: **30 passed, 0 failed** (re-run 2026-12-15) — selector,
identity binding, malformed contexts, allowlist/caps boundaries,
exact-budget then over-budget, unauthorized C, `payerData` spoof, pause,
per-sender isolation, owner-only admin, and 8 vault-wrapper tests against
a mock registry (cap set, fund/lock, full-balance withdraw + claim sweep,
`receive()`, non-owner reverts). Zero external dependencies.

## Vault lifecycle

Lock (205 PROS, done) → judging (vault stays locked; only actual
sponsored gas settles out) → after judging, owner calls `withdraw()`
(full-balance exit; sponsorship stops while pending) → after the
registry withdraw delay, `claim()` sweeps proceeds to the owner →
remaining PROS returned to Event Treasury
`0xAD03fE9B8b61a5b8a840F092E993370e214cEC6B`.

## Reproduce

```bash
forge test -vv   # 30/30

# Kata boundaries vs ChallengeSponsor (starter kit, A/B/C keys in .env):
npm ci && ./lab selfcheck && ./lab preflight
npm run challenge:01 -- --broadcast
npm run challenge:02 -- --broadcast
./lab proof-pack

# Own-sponsor sequence (this repo; keys via env file, kit for 0x53 signer):
node scripts/own-sponsor-proof.mjs --env-file <cohort.env>            # previews only
node scripts/own-sponsor-proof.mjs --env-file <cohort.env> --broadcast --out own-sponsor-evidence.json
node scripts/own-sponsor-proof.mjs --phase2 --env-file <cohort.env> --broadcast --out own-sponsor-evidence-phase2.json
```

Note: re-running the own-sponsor sequence spends further budget (B is
already wei-exhausted; owner `resetUsage`/`grantBudget` starts a new
epoch). `./lab inspect` on a declined kata tx alone reports
`SPONSORED_FEE_ATTRIBUTION_UNRESOLVED` (no pre/post snapshots); the
challenge runs classify the same txs from sender delta + unchanged quota
+ missing approval log.
