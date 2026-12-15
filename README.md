# QuotaSponsor — per-sender quota policy for Pharos native sponsored txs

Track 1 (policy contract) entry for the Pharos **"Build Gasless"** developer
challenge, Atlantic testnet (chainId `688689`).

`QuotaSponsor` is a sponsor-side policy contract for Pharos native
sponsored transactions (type `0x53`). Before executing a sponsored
transaction, the node builds a `PaymentContext` from the signed transaction
and calls `willPay(ctx)` **as the sender**. This contract approves only if
the call is allowlisted, within owner caps, and within the sender's
remaining quota — and it can explain every decline with a reason code
before anything is broadcast.

- **Deployed (Atlantic):** `0xe2931f39a866da63da7358cc558691b4d91ab100`
  (deploy tx `0xafe7369a7803c9adf8df0f9af96792914565be1781aeb41e0785b5c3da121237`,
  block 34691806; full record in [`deployment.json`](deployment.json)).
  This redeploy adds the SponsorRegistry vault wrappers (below); the first
  deployment `0x9649e9b2fec5508e7ce74d99c00dea1ee1ef671e` lacked them, so
  the Event Treasury could not lock funds on it, and is superseded.
- **Interface:** `ISponsor.willPay` with the protocol-fixed selector
  `0x1e0cf379` (asserted in tests), 8-field `PaymentContext` as documented
  for Atlantic v0.19.0.
- **Status:** deployed and configured (allowlist + A/B budgets, C zero
  quota) with the vault gas-price cap set to **10 gwei** via
  `setVaultMaxGasPrice` (verified: `SponsorRegistry.maxGasPriceOf` =
  10 gwei). Locking the Event Treasury PROS (~205 PROS water-level tier at
  10 gwei) is the remaining funding step; `lockedBalanceOf` is still 0, so
  the contract does not sponsor live traffic until funded above the water
  level.

## Policy

A sponsored transaction is approved only if **all** of these hold:

1. **Well-formed context** — `chainId == 688689`, exactly one call,
   calldata at least 4 bytes (so a selector exists).
2. **Identity binding** — `ctx.sender == msg.sender`. The node calls
   `willPay` as the real sender; identity never comes from `payerData`,
   which is sender-chosen and untrusted (it is never read at all), so a
   zero-quota account cannot spend another account's quota by claiming to
   be them.
3. **Allowlist** — the single call's `(target, selector)` is allowlisted.
4. **Caps** — call `value <= maxValue` (deployed as `0`: the sponsor pays
   gas, never value), `gasLimit <= perCallGasCap` (500,000),
   `maxFeePerGas <= maxFeePerGasCap` (10 gwei, matching the vault cap).
5. **Quota** — the sender is authorized (granted a budget) and has both
   count quota and wei budget left. The wei charge is the worst-case
   reservation `gasLimit * maxFeePerGas`, taken up front because actual
   `gasUsed` is unknowable inside `willPay`. Inflating `gasLimit` therefore
   burns the sender's own budget, not the sponsor's.

Declines **return `false`** instead of reverting. The identical evaluation
is exposed read-only as `checkPayment(ctx) -> (bool, reason)`, so any
decline can be previewed and explained off-chain:

| Reason | Meaning |
|---|---|
| 0 | OK |
| 1 | Paused |
| 2 | Target/selector not allowlisted |
| 3 | Call value above cap |
| 4 | `gasLimit` above per-call cap |
| 5 | `maxFeePerGas` above cap |
| 6 | Quota exhausted (count limit or wei budget) |
| 7 | Malformed context (chain, call count, short calldata) |
| 8 | Unauthorized sender (zero quota) |

On approval, quota is consumed **inside** `willPay` and a
`Sponsored(sender, nonce, reservedWei, reason)` event is emitted. Per
protocol semantics those writes persist even if the target call later
reverts — quota is spent by failed sponsored transactions too, and the
event is the fee-attribution record.

## Why it looks like this (determinism & parallelism)

The `0x53` hook has two hard rules that shaped the design:

- **Deterministic only.** No `block.timestamp` / `block.number` /
  `blockhash`, no external calls — otherwise the admission-time decision
  could differ from the execution-time decision. That is why there is no
  daily window and no cooldown: budgets are epoch quotas the owner resets
  explicitly (`resetUsage`), and the reservation is in wei, matching how
  the registry settles.
- **Per-sender write slots only.** Every storage slot `willPay` writes
  joins the transaction's write set; a shared global counter would
  serialise all sponsored transactions. The only writes here are to
  `accounts[sender]`; config (caps, pause, allowlist) is read-only during
  `willPay`, and metering is via events.

Owner surface is deliberately small: `grantBudget` / `revokeBudget` /
`resetUsage`, `setAllowlist`, `setCaps`, `setPaused`, `transferOwnership`.
Unauthorized senders have zero quota by construction.

## SponsorRegistry vault wrappers

The registry keys every vault by `msg.sender`, so only this contract can
set its own gas-price cap or exit its own vault — a sponsor without these
wrappers can never be funded (cap stays 0, so no `0x53` transaction passes
node admission) and any locked PROS would be unrecoverable. Following
`QuotaGuardSponsorTemplate` naming/semantics, owner-only:

- `setVaultMaxGasPrice(priceWei)` → `registry.setMaxGasPrice` (set the cap
  **before** locking; raising it raises the water level). Already called
  with 10 gwei on the current deployment.
- `fundAndLock()` payable → `registry.lockFor(address(this))`.
- `lockedBalance()` → `registry.lockedBalanceOf(address(this))`.
- `withdraw()` → full-balance `registry.withdraw(lockedBalanceOf(this))`
  (exit is all-or-nothing; sponsorship stops while pending).
- `claim()` → `registry.claim()` after the registry withdraw delay, then
  sweeps the proceeds (plus any stray balance) back to the owner.
- `receive()` payable, so the registry's claim payout to this contract can
  land.

None of these is reachable from `willPay`; the registry address is an
immutable, so the hook stays deterministic with no external calls and no
extra storage slot in its read/write set.

## Configured state (mirrors the challenge A/B/C shape)

| Account | Role | Count limit | Wei budget |
|---|---|---|---|
| A `0x5e1c…7323` | experiments | 20 | 0.02 PROS |
| B `0x6e1c…e5a3` | clean control | 5 | 0.01 PROS |
| C `0xbd6b…d282` | rejection case | — (unauthorized) | 0 |

Allowlist: `ReferenceApp 0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`,
selector `run(uint256)` = `0xa444f5e9`. Caps: per-call gas 500,000;
`maxFeePerGas` 10 gwei; value 0. Verified on-chain after deployment
(code size 6,091 bytes; owner, caps, allowlist and budgets read back —
see `deployment.json`).

## Reproduce

Requirements: Foundry (`forge`) and Python 3 (stdlib only). The test suite
has **zero external dependencies** (the minimal cheatcode interface is
declared in the test file; no forge-std checkout needed).

```bash
forge test -vv        # 30 tests: selector, identity, malformed contexts,
                      # allowlist/caps boundaries, exact-budget then
                      # over-budget, unauthorized C, payerData spoof,
                      # pause, per-sender isolation, owner-only admin,
                      # vault wrappers vs a mock registry (cap set,
                      # fund/lock, full-balance withdraw + claim sweep,
                      # receive(), non-owner reverts)

python3 scripts/deploy.py preflight   # read-only: live gas price,
                                      # ChallengeSponsor registry state,
                                      # A/B/C remaining budgets, A balance
```

Deployment (already done; shown for reproduction) reads the deployer key
from an env file named by `COHORT_ENV` and never prints it:

```bash
forge build
COHORT_ENV=/path/to/cohort.env python3 scripts/deploy.py deploy
```

`scripts/deploy.py` is dependency-free (pure-Python Keccak-256, RLP and
secp256k1 RFC6979 signing) so the exact bytes sent are auditable. It
deploys, sets the allowlist, grants A/B budgets, calls
`setVaultMaxGasPrice(10 gwei)` through the sponsor's own wrapper, verifies
the resulting state on-chain (including `maxGasPriceOf == 10 gwei`), and
writes `deployment.json` (preserving any previous deployment as
`supersededDeployment`). It deliberately does **not** lock funds — locking
the Event Treasury PROS is the organizers' step once they review the
address.

## Predecessor: ERC-4337 paymaster (fallback evidence)

This policy core was first proven on Atlantic as an ERC-4337 paymaster
(`QuotaPaymaster 0x74995298799815a33e798bfefb528f0b924607d0`) while the
native `willPay` interface was still undocumented: 18-step boundary
evidence, 0 assertion errors — sponsored calls to the quota limit,
over-limit / non-allowlisted / value-bearing / over-gas-cap rejections,
zero-quota identity-spoof rejection, clean control success, and
app-revert-still-charges-quota. The native contract keeps the same policy
(allowlist, caps, pause, reason codes, identity isolation) and changes
only what the `0x53` rules force: epoch wei budgets instead of daily gas
windows, no cooldown, no global counter, decline-by-return with a
`checkPayment` preview.

## Boundary evidence

On-chain boundary proof against the organizers' ChallengeSponsor
(cohort_45 A/B/C, starter-kit katas, 2026-12-14): identity/`payerData`
spoof and value-tamper declines charged to the sender with legit budgets
intact, a clean B sponsored control, and an approved-but-reverting call
that still spent A's quota — both kata verdicts `allPassed`. Full table
with tx hashes, blocks, budget ledger and fee attribution:
[SUBMISSION_PROOF.md](SUBMISSION_PROOF.md); machine-readable record:
[evidence.json](evidence.json).

## Layout

```
src/ISponsor.sol        protocol interface (selector 0x1e0cf379)
src/QuotaSponsor.sol    the policy contract
test/QuotaSponsor.t.sol 30 Foundry unit tests, fabricated PaymentContexts
scripts/deploy.py       preflight + deploy/configure/verify (stdlib only)
deployment.json         on-chain deployment + configuration record
SUBMISSION_PROOF.md     boundary evidence vs ChallengeSponsor
evidence.json           kit proof-pack record (5 confirmed txs)
```
