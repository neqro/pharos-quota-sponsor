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
- **Status: funded and live.** Vault gas-price cap set to **10 gwei** via
  `setVaultMaxGasPrice` (verified `maxGasPriceOf` = 10 gwei); after a
  source + deployed-bytecode audit, the Event Treasury locked **205 PROS**
  into SponsorRegistry for this sponsor on 2026-12-15 (lock tx
  `0x6453cb62a8afaface1a963e0fb280f64ed4299315aceff597ecc6cb21ead2ad8`,
  block 34725652). A 28-transaction own-sponsor proof sequence then ran
  against the funded vault (locked 205 → 204.999252636 PROS, exactly the
  sponsored gas settled; see [SUBMISSION_PROOF.md](SUBMISSION_PROOF.md)).
- **Live status page:** https://neqro.github.io/pharos-quota-sponsor/ —
  static page ([`docs/index.html`](docs/index.html)) reading
  `lockedBalanceOf`, `maxGasPriceOf` and A/B budgets live from the
  Atlantic RPC, with an interactive scenario simulator (live `checkPayment` previews:
  clean approval, payerData spoof, quota exhaustion, value/fee/gas caps,
  allowlist), the full 28-transaction proof table, and an 88-second
  [demo video](https://neqro.github.io/pharos-quota-sponsor/#demo) embedded
  at the top of the page.
- **Proof at a glance:** starter-kit katas vs ChallengeSponsor both
  `allPassed`; 28-transaction sequence vs our own funded sponsor (every
  decline class, 13 sponsored executions, B driven to exact budget
  exhaustion); 30/30 Foundry tests. Judge-grade detail:
  [SUBMISSION_PROOF.md](SUBMISSION_PROOF.md).

## Architecture

```
sender signs 0x53 tx (payer = QuotaSponsor, payerData untrusted)
        │
        ▼
node admission ── vault cap check (maxGasPriceOf = 10 gwei)
        │          └─ over-cap fee rejected pre-inclusion
        ▼
node calls QuotaSponsor.willPay(ctx) AS the sender
        │   identity: ctx.sender == msg.sender (payerData never read)
        │   allowlist (target, selector) · caps (value/gas/fee)
        │   quota: count + wei budget, reserve gasLimit*maxFeePerGas
        ├─ decline → return false (+ checkPayment reason code)
        │            target does not run, sender pays gas, quota intact
        └─ approve → consume quota in accounts[sender] only,
                     emit Sponsored(sender, nonce, reservedWei, reason)
        ▼
target call executes (may revert — quota stays spent)
        ▼
SponsorRegistry settles actual gasUsed * effectiveGasPrice
from the locked vault; sender balance unchanged
```

Components: `QuotaSponsor` (policy + vault wrappers) →
`SponsorRegistry 0x6971878d08a820dcd2ac83a879752788ade4f6c5` (vault) →
allowlisted target `ReferenceApp 0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`.
Owner admin (grant/revoke/reset, allowlist, caps, pause, vault exit) is
never reachable from `willPay`.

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

Two on-chain layers, full tables in [SUBMISSION_PROOF.md](SUBMISSION_PROOF.md),
machine-readable record in [evidence.json](evidence.json):

1. **Vs ChallengeSponsor** (2026-12-14, starter-kit katas 01+02, both
   `allPassed`): `payerData` spoof + value-tamper declines charged to the
   sender with legit budgets intact, clean B control, approved-but-
   reverting call still spending quota.
2. **Vs our own funded sponsor** (2026-12-15, 28 txs,
   `scripts/own-sponsor-proof.mjs`): every decline class (spoof ×2,
   value tamper ×2, bad selector, bad target, fee cap ×2 pre-inclusion,
   gas cap ×2, unauthorized, quota-exhausted), 13 sponsored executions
   with varied gasLimit/maxFeePerGas interleaved with declines, B driven
   to exact wei-budget exhaustion (0 remaining at 3/5 count), foreign
   `willPay` returning false, and an undersized-gasLimit OOG consuming
   nothing. Locked balance fell by exactly the sponsored gas settled
   (205 → 204.999252636 PROS); declines never moved budgets or vault.
   A ends at 11/20 count, 0.012395 PROS remaining — headroom for demos.

## Deployment record

| Step | Tx | Block |
|---|---|---:|
| Deploy QuotaSponsor `0xe293…a100` | `0xafe7369a7803c9adf8df0f9af96792914565be1781aeb41e0785b5c3da121237` | 34691806 |
| Allowlist ReferenceApp `run(uint256)` | `0x5d5197bc546d74168e6cea6f57c856919b32c6e88fdea17d3a987dca7bbd2c91` | — |
| Grant A 20 / 0.02 PROS | `0x609a54f2b4fe8dd9e26dc311581bd910435370cea371ca3323a6e0305ff28f32` | — |
| Grant B 5 / 0.01 PROS | `0x4f2b88a5065a52fa7b410041ae6b02a039b6688810c531d0678d57255192c2b7` | — |
| `setVaultMaxGasPrice(10 gwei)` | `0xf40213c7a3c3b6329de0d886d1cc4aa1700c215f1bfa40a2f5a03d69245becc9` | — |
| Event Treasury locks 205 PROS | `0x6453cb62a8afaface1a963e0fb280f64ed4299315aceff597ecc6cb21ead2ad8` | 34725652 |

Code size 6,091 bytes; owner/caps/allowlist/budgets read back on-chain
(see `deployment.json`). Superseded first deployment (no vault wrappers):
`0x9649e9b2fec5508e7ce74d99c00dea1ee1ef671e`.

## Tests

`forge test`: **30 passed, 0 failed** (re-run 2026-12-15) — policy
boundaries with fabricated PaymentContexts plus 8 vault-wrapper tests
against a mock registry. Zero external dependencies (no forge-std).

## Vault lifecycle

Lock 205 PROS (done) → judging (vault stays locked; only actual
sponsored gas settles out) → owner `withdraw()` (full-balance exit;
sponsorship stops while pending) → registry withdraw delay → `claim()`
sweeps to owner → remaining PROS returned to Event Treasury
`0xAD03fE9B8b61a5b8a840F092E993370e214cEC6B`.

## Layout

```
src/ISponsor.sol        protocol interface (selector 0x1e0cf379)
src/QuotaSponsor.sol    the policy contract
test/QuotaSponsor.t.sol 30 Foundry unit tests, fabricated PaymentContexts
scripts/deploy.py       preflight + deploy/configure/verify (stdlib only)
scripts/own-sponsor-proof.mjs  28-tx own-sponsor proof sequence (phases 1+2)
deployment.json         on-chain deployment + configuration record
SUBMISSION_PROOF.md     judge-grade proof: threat model + full tx tables
evidence.json           kata proof-pack + own-sponsor snapshots per case
own-sponsor-evidence*.json  raw phase 1/2 script output
docs/index.html         live status page (Atlantic RPC reads, no deps)
```
