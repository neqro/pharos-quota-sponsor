# Submission proof — boundary evidence vs ChallengeSponsor

Track 1 (policy contract) entry: **QuotaSponsor**
`0xe2931f39a866da63da7358cc558691b4d91ab100` on Pharos Atlantic
(chainId `688689`). The on-chain boundary requirement was met against the
organizers' **ChallengeSponsor**
`0xfa219F1493D5ee63cEbC266327E40F0A299D431B` (SponsorRegistry vault
409.992087 PROS locked, maxGasPrice cap 20 gwei) with the cohort_45 A/B/C
accounts, using the official starter kit (v0.20.0) kata scripts. Target:
ReferenceApp `0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`, `run(uint256)`
selector `0xa444f5e9` (`run(1)` succeeds, `run(0)` reverts).

Attribution method: per-transaction `0x53` envelope,
`receipt.gasUsed * effectiveGasPrice`, sender balance delta, and decoded
payer policy logs (`CHALLENGE_QUOTA_RESERVED`) — independent of shared
vault balance noise. Machine-readable record: [`evidence.json`](evidence.json)
(kit `proof-pack` output; secret scan passed).

> **Redeploy note (2026-12-15).** The kata evidence below was produced
> against the organizers' ChallengeSponsor, as required, and is unaffected
> by our own deployment. Our sponsor was first deployed at
> `0x9649e9b2fec5508e7ce74d99c00dea1ee1ef671e`; on review, Code Cao noted
> it lacked SponsorRegistry vault wrappers (`setMaxGasPrice` / `withdraw` /
> `claim` / `receive()`), so Event Treasury funds could not be locked on
> it. The wrappers were added following `QuotaGuardSponsorTemplate` and
> the sponsor redeployed at
> `0xe2931f39a866da63da7358cc558691b4d91ab100` with identical policy
> configuration (allowlist, A/B budgets, C zero quota; internal
> `maxFeePerGas` cap lowered to 10 gwei to match the vault cap) and
> `setVaultMaxGasPrice(10 gwei)` called and verified on-chain
> (`maxGasPriceOf` = 10 gwei, `lockedBalanceOf` = 0 pending the ~205 PROS
> lock). Full record: [`deployment.json`](deployment.json).

## Starting state (preflight, block 34613033)

| Account | Address | Balance (PROS) | ChallengeSponsor budget (PROS) |
| :--- | :--- | ---: | ---: |
| A (experiments) | `0x5E1C12e438046FAF25E732AEf2d21556121E7323` | 0.003816072 | 0.02 |
| B (clean control) | `0x6E1ce86C1E0f34494A6978b18a8D1fD4fD97e5a3` | 0.019979 | 0.01 |
| C (zero quota) | `0xbD6b6b9770078f909Bf4e0D13B933e653d36d282` | 0.019979 | 0 |

## Boundary 1 — identity & call isolation (challenge 01)

Quota binds to the real sender; `payerData` claims and tampered calls are
declined, decline cost falls on the sender, and no legit budget is touched.

| Step | Tx | Block | Type | Status | Gas used | Fee (PROS) | Fee bearer |
| :--- | :--- | ---: | :--- | :--- | ---: | ---: | :--- |
| C spoof: C sends `run(1)` with `payerData` claiming to be A | [`0xfaa16152…`](https://atlantic.pharosscan.xyz/tx/0xfaa16152978c407fa534e9ec1ce36b512e3d703f972797f9e55b54462f972425) | 34613067 | `0x53` | REVERTED (0x0) | 29,120 | 0.00002912 | Sender C |
| A tamper: A sends `run(1)` with `value = 1 wei` | [`0xbd1efea7…`](https://atlantic.pharosscan.xyz/tx/0xbd1efea7b234ab73dc3fe02f246239ccceab44cbfb0d9ab0caaea712b4be1af3) | 34613080 | `0x53` | REVERTED (0x0) | 27,399 | 0.000027399 | Sender A |

Policy previews: C spoof → `InsufficientBudget`, A tamper →
`NonZeroValue`. Both classified `SPONSOR_DECLINED_AT_EXECUTION` (no
approval log, quota unchanged). Budgets after: A 0.02 (intact),
B 0.01, C 0. Sender balances after: C 0.01994988, A 0.003788673 —
each decline charged only the sender's prefund.

## B control — clean sponsored success

| Step | Tx | Block | Type | Status | Gas used | Fee (PROS) | Fee bearer |
| :--- | :--- | ---: | :--- | :--- | ---: | ---: | :--- |
| B sends `run(1)`, sponsored | [`0x3c002cf9…`](https://atlantic.pharosscan.xyz/tx/0x3c002cf95a7bd800e28b7bb94c344c99d58cd5d8be10e2c7dfa8ac14824beb9f) | 34613092 | `0x53` | SUCCESS (0x1) | 34,266 | 0.000034266 | Payer via SponsorRegistry |

`CHALLENGE_QUOTA_RESERVED`: reserved 0.00053477 PROS
(53,477 gas limit × 10 gwei), B budget 0.01 → **0.00946523**. B balance
unchanged at 0.019979 (sender delta 0). Classified
`SPONSORED_EXECUTION_SUCCESS`. This single control tx is reused by
challenge 02 (not re-sent); B never sent a negative probe.

## Boundary 2 — approved-but-reverting call still spends quota (challenge 02)

| Step | Tx | Block | Type | Status | Gas used | Fee (PROS) | Fee bearer |
| :--- | :--- | ---: | :--- | :--- | ---: | ---: | :--- |
| A sends `run(0)` — sponsor approves, app reverts | [`0xfeaa8c02…`](https://atlantic.pharosscan.xyz/tx/0xfeaa8c02721a032dc7c2cba5edaeb96ec79c55b824b6a7bc818c3d8bb9df02c9) | 34613114 | `0x53` | REVERTED (0x0) | 34,233 | 0.000034233 | Payer via SponsorRegistry |
| A calls `willPay` directly (plain tx, no payer) | [`0x3e681254…`](https://atlantic.pharosscan.xyz/tx/0x3e681254423729558d015f635f6d85bfe62863cfb1438142819adea0a29cb735) | 34613125 | `0x2` | SUCCESS (0x1) | 29,950 | 0.00002995 | Sender A |

`CHALLENGE_QUOTA_RESERVED` on the revert: reserved 0.0015 PROS
(150,000 gas limit × 10 gwei), A budget 0.02 → **0.0185**, sender delta 0.
Classified `SPONSORED_EXECUTION_REVERTED` — quota is spent by failed app
calls; a sponsor cannot charge only successes inside `willPay`, which is
why QuotaSponsor reserves the worst case (`gasLimit * maxFeePerGas`)
upfront. The direct `willPay` call is `SELF_PAID_STANDARD_TX`: charged to
A (balance 0.003788673 → 0.003758723), budget untouched at 0.0185.
B budget stayed 0.00946523 throughout — independent of A's spend.

## Budget ledger (remainingBudgetWei, PROS)

| Account | Before (block 34613033) | After boundary 1 + B control | After boundary 2 |
| :--- | ---: | ---: | ---: |
| A | 0.02 | 0.02 | 0.0185 |
| B | 0.01 | 0.00946523 | 0.00946523 |
| C | 0 | 0 | 0 |

All five transactions confirmed on-chain; both kata verdicts
`allPassed: true`. Effective gas price settled at 1 gwei on every tx
(maxFeePerGas sized at 10 gwei by the kit).

## Reproduce

With the starter kit (github.com/code-tsao/pharos-sponsored-tx-challenge-starter-kit)
and reviewer-held A/B/C keys in `.env` (`PRIVATE_KEY_A/B/C`):

```bash
npm ci
./lab selfcheck
./lab preflight
npm run challenge:01 -- --broadcast
npm run challenge:02 -- --broadcast
./lab proof-pack
./lab inspect <txHash>
```

Note: `./lab inspect` on a declined tx alone reports
`SPONSORED_FEE_ATTRIBUTION_UNRESOLVED` (it has no pre/post snapshots);
the challenge runs classify the same txs `SPONSOR_DECLINED_AT_EXECUTION`
from sender balance delta + unchanged quota + missing approval log.
