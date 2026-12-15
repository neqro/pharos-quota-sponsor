#!/usr/bin/env node
/**
 * Own-sponsor boundary proof for QuotaSponsor (Pharos Build Gasless, Track 1).
 *
 * Re-runs the kata boundary cases plus expanded policy edges against OUR
 * sponsor (not ChallengeSponsor), broadcasting real 0x53 transactions on
 * Atlantic and verifying every outcome on-chain: receipt status, sender
 * balance delta, per-sender budget counters before/after, Sponsored logs,
 * and the SponsorRegistry locked balance.
 *
 * Cases:
 *   1. c-spoof-payerdata        C claims to be A in payerData      -> decline (UNAUTHORIZED)
 *   2. a-value-tamper           A run(1) with value = 1 wei        -> decline (VALUE_TOO_HIGH)
 *   3. a-bad-selector           A non-allowlisted selector         -> decline (NOT_ALLOWLISTED)
 *   4. a-fee-cap                A maxFeePerGas 11 gwei > 10 cap    -> decline (FEE_CAP_EXCEEDED)
 *   5. b-gas-cap                B gasLimit 500001 > 500k cap       -> decline (GAS_CAP_EXCEEDED)
 *   6. b-control                B clean run(1)                     -> sponsored success
 *   7. a-approved-revert        A run(0) approved, app reverts     -> quota spent
 *   8. a-direct-willpay-foreign A calls willPay(ctx.sender = B)    -> false, no quota change
 *   9. b-exhaust-1              B run(1) gasLimit 470k (reserve)   -> sponsored success
 *  10. b-exhaust-2              B run(1) gasLimit 470k             -> sponsored, budget exactly 0
 *  11. b-exhausted-decline      B run(1) with 0 wei budget left    -> decline (QUOTA_EXHAUSTED)
 *
 * B's wei budget is driven to exact exhaustion (0.0006 + 0.0047 + 0.0047
 * = 0.01 PROS reserved) while count quota (3/5) remains, proving the wei
 * budget binds independently. A is left with headroom (1/20, 0.0185 PROS).
 *
 * Usage:
 *   PRIVATE_KEY_A/B/C in env (or --env-file <path>), starter kit checkout
 *   for the 0x53 signer (PHAROS_KIT_DIR, default ../../hidden_files/starter-kit
 *   relative to this repo), ethers available from the kit's node_modules.
 *
 *   node scripts/own-sponsor-proof.mjs --env-file <cohort.env> --broadcast \
 *     --out own-sponsor-evidence.json
 *
 * Without --broadcast it only previews checkPayment decisions and snapshots.
 * Private keys are read from env and never printed or written to output.
 */
import { readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const broadcast = args.includes('--broadcast');
const envFile = args.includes('--env-file') ? args[args.indexOf('--env-file') + 1] : null;
const outFile = args.includes('--out') ? args[args.indexOf('--out') + 1] : null;

if (envFile) {
  for (const line of readFileSync(envFile, 'utf8').split(/\r?\n/)) {
    const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.+?)\s*$/);
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2].replace(/^["']|["']$/g, '');
  }
}

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const KIT_DIR = process.env.PHAROS_KIT_DIR
  || path.resolve(REPO_ROOT, '../../hidden_files/starter-kit');
const { ethers } = await import(path.join(KIT_DIR, 'node_modules/ethers/lib.esm/index.js'));
const { signSponsoredTransaction } = await import(path.join(KIT_DIR, 'lib/sponsored_tx.js'));

const RPC_URL = process.env.PHAROS_RPC_URL || 'https://atlantic.dplabs-internal.com';
const CHAIN_ID = 688689n;
const SPONSOR = '0xe2931f39a866da63da7358cc558691b4d91ab100';
const REGISTRY = '0x6971878d08a820dcd2ac83a879752788ade4f6c5';
const REFERENCE_APP = '0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983';
const GWEI = 1_000_000_000n;

const REASONS = ['OK', 'PAUSED', 'NOT_ALLOWLISTED', 'VALUE_TOO_HIGH', 'GAS_CAP_EXCEEDED',
  'FEE_CAP_EXCEEDED', 'QUOTA_EXHAUSTED', 'MALFORMED_CONTEXT', 'UNAUTHORIZED'];

const CTX_TUPLE = 'tuple(uint256,address,uint64,uint64,uint256,uint256,tuple(address,uint256,bytes)[],bytes)';
const sponsorIface = new ethers.Interface([
  'function accounts(address) view returns (bool authorized, uint64 countLimit, uint64 usedCount, uint256 weiBudget, uint256 usedWei)',
  'function remainingBudgetWei(address) view returns (uint256)',
  `function checkPayment(${CTX_TUPLE}) view returns (bool ok, uint8 reason)`,
  `function willPay(${CTX_TUPLE}) returns (bool)`,
  'event Sponsored(address indexed sender, uint64 nonce, uint256 reservedWei, uint8 reason)',
]);
const registryIface = new ethers.Interface([
  'function lockedBalanceOf(address) view returns (uint256)',
  'function maxGasPriceOf(address) view returns (uint256)',
]);
const appIface = new ethers.Interface(['function run(uint256 input)']);
const SPONSORED_TOPIC = ethers.id('Sponsored(address,uint64,uint256,uint8)');

let rpcId = 0;
async function rpc(method, params) {
  const res = await fetch(RPC_URL, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: ++rpcId, method, params }),
  });
  const json = await res.json();
  if (json.error) {
    const err = new Error(json.error.message || JSON.stringify(json.error));
    err.rpcError = json.error;
    throw err;
  }
  return json.result;
}
const ethCall = async (to, data) => rpc('eth_call', [{ to, data }, 'latest']);

function wallet(slot) {
  const raw = (process.env[`PRIVATE_KEY_${slot}`] || '').trim();
  if (!/^(0x)?[0-9a-fA-F]{64}$/.test(raw)) throw new Error(`PRIVATE_KEY_${slot} missing/invalid`);
  return new ethers.Wallet(raw.startsWith('0x') ? raw : `0x${raw}`);
}
const wallets = { A: wallet('A'), B: wallet('B'), C: wallet('C') };

async function snapshot() {
  const block = BigInt(await rpc('eth_blockNumber', []));
  const accounts = {};
  for (const [slot, w] of Object.entries(wallets)) {
    const [balHex, nonceHex, acctRaw, remRaw] = await Promise.all([
      rpc('eth_getBalance', [w.address, 'latest']),
      rpc('eth_getTransactionCount', [w.address, 'latest']),
      ethCall(SPONSOR, sponsorIface.encodeFunctionData('accounts', [w.address])),
      ethCall(SPONSOR, sponsorIface.encodeFunctionData('remainingBudgetWei', [w.address])),
    ]);
    const [authorized, countLimit, usedCount, weiBudget, usedWei] =
      sponsorIface.decodeFunctionResult('accounts', acctRaw);
    const [remainingWei] = sponsorIface.decodeFunctionResult('remainingBudgetWei', remRaw);
    accounts[slot] = {
      address: w.address,
      balanceWei: BigInt(balHex).toString(),
      balancePros: ethers.formatEther(balHex),
      nonce: Number(BigInt(nonceHex)),
      authorized, countLimit: Number(countLimit), usedCount: Number(usedCount),
      weiBudgetWei: weiBudget.toString(), usedWeiWei: usedWei.toString(),
      remainingWei: remainingWei.toString(), remainingPros: ethers.formatEther(remainingWei),
    };
  }
  const [lockedRaw, capRaw] = await Promise.all([
    ethCall(REGISTRY, registryIface.encodeFunctionData('lockedBalanceOf', [SPONSOR])),
    ethCall(REGISTRY, registryIface.encodeFunctionData('maxGasPriceOf', [SPONSOR])),
  ]);
  const [lockedWei] = registryIface.decodeFunctionResult('lockedBalanceOf', lockedRaw);
  const [maxGasPriceWei] = registryIface.decodeFunctionResult('maxGasPriceOf', capRaw);
  return {
    blockNumber: block.toString(), accounts,
    lockedWei: lockedWei.toString(), lockedPros: ethers.formatEther(lockedWei),
    vaultMaxGasPriceWei: maxGasPriceWei.toString(),
  };
}

async function preview(sender, { nonce, gasLimit, maxFeePerGas, to, value, data, payerData }) {
  const ctx = [CHAIN_ID, sender, BigInt(nonce), BigInt(gasLimit), BigInt(maxFeePerGas), 0n,
    [[to, BigInt(value), data]], payerData];
  const raw = await ethCall(SPONSOR, sponsorIface.encodeFunctionData('checkPayment', [ctx]));
  const [ok, reason] = sponsorIface.decodeFunctionResult('checkPayment', raw);
  return { ok, reason: Number(reason), reasonName: REASONS[Number(reason)] };
}

async function pollReceipt(hash, timeoutMs = 120_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const r = await rpc('eth_getTransactionReceipt', [hash]);
    if (r) return r;
    await new Promise((r) => setTimeout(r, 2000));
  }
  return null;
}

const run1 = appIface.encodeFunctionData('run', [1n]);
const run0 = appIface.encodeFunctionData('run', [0n]);
const spoofData = ethers.AbiCoder.defaultAbiCoder().encode(
  ['address', 'uint256'], [wallets.A.address, 1n]);

// Each case: sponsored 0x53 unless kind === 'direct-willpay' (plain tx).
const CASES = [
  { label: 'c-spoof-payerdata', sender: 'C', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: spoofData, gasLimit: 150_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: false, reason: 'UNAUTHORIZED', status: 0, sponsored: false },
    setup: 'C (unauthorized) sends run(1), payerData encodes A as claimed identity' },
  { label: 'a-value-tamper', sender: 'A', to: REFERENCE_APP, data: run1, value: 1n,
    payerData: '0x', gasLimit: 150_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: false, reason: 'VALUE_TOO_HIGH', status: 0, sponsored: false },
    setup: 'A sends run(1) with call value 1 wei (value cap 0)' },
  { label: 'a-bad-selector', sender: 'A', to: REFERENCE_APP, data: '0xdeadbeef', value: 0n,
    payerData: '0x', gasLimit: 150_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: false, reason: 'NOT_ALLOWLISTED', status: 0, sponsored: false },
    setup: 'A sends non-allowlisted selector 0xdeadbeef to ReferenceApp' },
  { label: 'a-fee-cap', sender: 'A', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 150_000n, maxFeePerGas: 11n * GWEI,
    expect: { previewOk: false, reason: 'FEE_CAP_EXCEEDED', status: 0, sponsored: false,
      allowPreInclusionRejection: true },
    setup: 'A sends run(1) with maxFeePerGas 11 gwei (internal + vault cap 10 gwei)' },
  { label: 'b-gas-cap', sender: 'B', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 500_001n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: false, reason: 'GAS_CAP_EXCEEDED', status: 0, sponsored: false },
    setup: 'B sends run(1) with gasLimit 500001 (per-call cap 500000)' },
  { label: 'b-control', sender: 'B', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 60_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 1, sponsored: true },
    setup: 'B clean run(1), gasLimit 60000 (reserve 0.0006 PROS)' },
  { label: 'a-approved-revert', sender: 'A', to: REFERENCE_APP, data: run0, value: 0n,
    payerData: '0x', gasLimit: 150_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 0, sponsored: true },
    setup: 'A run(0): sponsor approves, ReferenceApp reverts (reserve 0.0015 PROS)' },
  { label: 'a-direct-willpay-foreign', sender: 'A', kind: 'direct-willpay', ctxSender: 'B',
    to: REFERENCE_APP, data: run1, value: 0n, payerData: '0x',
    gasLimit: 60_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 1, sponsored: false, willPayReturn: false },
    setup: 'A plain-calls willPay(ctx.sender=B): preview for B is OK but msg.sender != ctx.sender, must return false and consume nothing' },
  { label: 'b-exhaust-1', sender: 'B', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 470_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 1, sponsored: true },
    setup: 'B run(1) gasLimit 470000 (reserve 0.0047 PROS; cumulative 0.0053/0.01)' },
  { label: 'b-exhaust-2', sender: 'B', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 470_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 1, sponsored: true },
    setup: 'B run(1) gasLimit 470000 (reserve 0.0047; cumulative exactly 0.01/0.01, remaining 0)' },
  { label: 'b-exhausted-decline', sender: 'B', to: REFERENCE_APP, data: run1, value: 0n,
    payerData: '0x', gasLimit: 60_000n, maxFeePerGas: 10n * GWEI,
    expect: { previewOk: false, reason: 'QUOTA_EXHAUSTED', status: 0, sponsored: false },
    setup: 'B run(1) after wei budget exhausted (count 3/5 remains: wei budget binds)' },
];

// Phase 2 (--phase2): fuller interleaved sequence after phase 1.
// State entering phase 2: A 1/20 used, 0.0185 PROS remaining; B wei budget
// exactly exhausted (0 remaining, 3/5 count); C unauthorized.
// A sponsored runs use varied gasLimit/maxFeePerGas within caps; declines
// repeat key classes from different senders between successes.
const spoofDataB = ethers.AbiCoder.defaultAbiCoder().encode(
  ['address', 'uint256'], [wallets.B.address, 1n]);
const okRun = (label, sender, gasLimit, feeGwei, setup) => ({
  label, sender, to: REFERENCE_APP, data: run1, value: 0n, payerData: '0x',
  gasLimit: BigInt(gasLimit), maxFeePerGas: BigInt(feeGwei) * GWEI,
  expect: { previewOk: true, reason: 'OK', status: 1, sponsored: true }, setup,
});
const decline = (label, sender, reason, setup, extra = {}) => ({
  label, sender, to: REFERENCE_APP, data: run1, value: 0n, payerData: '0x',
  gasLimit: 150_000n, maxFeePerGas: 10n * GWEI,
  expect: { previewOk: false, reason, status: 0, sponsored: false }, setup, ...extra,
});
const CASES_PHASE2 = [
  decline('b-exhausted-decline', 'B', 'QUOTA_EXHAUSTED',
    'B run(1) with wei budget exactly exhausted in phase 1 (count 3/5 remains)'),
  okRun('a-clean-150k-10gwei', 'A', 150_000, 10, 'A clean run(1), gasLimit 150000, maxFee 10 gwei (reserve 0.0015)'),
  decline('c-spoof-claims-b', 'C', 'UNAUTHORIZED',
    'C sends run(1), payerData claims B (repeat spoof, different claimed identity)',
    { payerData: spoofDataB }),
  okRun('a-clean-80k-2gwei', 'A', 80_000, 2, 'A clean run(1), gasLimit 80000, maxFee 2 gwei (reserve 0.00016)'),
  decline('b-value-tamper', 'B', 'VALUE_TOO_HIGH',
    'B run(1) with value 1 wei (repeat tamper, different sender; value check precedes budget)',
    { value: 1n }),
  okRun('a-clean-100k-5gwei', 'A', 100_000, 5, 'A clean run(1), gasLimit 100000, maxFee 5 gwei (reserve 0.0005)'),
  decline('a-bad-target', 'A', 'NOT_ALLOWLISTED',
    'A sends run(1) calldata to QuotaSponsor itself (non-allowlisted target)',
    { to: SPONSOR }),
  okRun('a-clean-500k-1gwei', 'A', 500_000, 1, 'A clean run(1), gasLimit 500000 at per-call cap, maxFee 1 gwei (reserve 0.0005)'),
  decline('c-clean-unauthorized', 'C', 'UNAUTHORIZED',
    'C clean run(1) with empty payerData (no spoof, still zero quota)'),
  okRun('a-clean-200k-3gwei', 'A', 200_000, 3, 'A clean run(1), gasLimit 200000, maxFee 3 gwei (reserve 0.0006)'),
  decline('a-gas-cap-1gwei', 'A', 'GAS_CAP_EXCEEDED',
    'A run(1) gasLimit 500001 at maxFee 1 gwei (included decline, prefund fits balance)',
    { gasLimit: 500_001n, maxFeePerGas: 1n * GWEI }),
  { label: 'a-approved-revert-2', sender: 'A', to: REFERENCE_APP, data: run0, value: 0n,
    payerData: '0x', gasLimit: 100_000n, maxFeePerGas: 5n * GWEI,
    expect: { previewOk: true, reason: 'OK', status: 0, sponsored: true },
    setup: 'A run(0) again: approved, app reverts, quota spent (reserve 0.0005)' },
  decline('b-fee-cap', 'B', 'FEE_CAP_EXCEEDED',
    'B run(1) maxFee 11 gwei (repeat fee-cap, different sender)',
    { maxFeePerGas: 11n * GWEI, expect: { previewOk: false, reason: 'FEE_CAP_EXCEEDED',
      status: 0, sponsored: false, allowPreInclusionRejection: true } }),
  okRun('a-clean-80k-10gwei', 'A', 80_000, 10, 'A clean run(1), gasLimit 80000, maxFee 10 gwei (reserve 0.0008)'),
  okRun('a-clean-75k-7gwei', 'A', 75_000, 7, 'A clean run(1), gasLimit 75000, maxFee 7 gwei (reserve 0.000525)'),
  okRun('a-clean-120k-4gwei', 'A', 120_000, 4, 'A clean run(1), gasLimit 120000, maxFee 4 gwei (reserve 0.00048)'),
  okRun('a-clean-90k-6gwei', 'A', 90_000, 6, 'A clean run(1), gasLimit 90000, maxFee 6 gwei (reserve 0.00054)'),
];

async function runCase(c) {
  const w = wallets[c.sender];
  const before = await snapshot();
  const nonce = before.accounts[c.sender].nonce;
  const ctxSenderAddr = c.ctxSender ? wallets[c.ctxSender].address : w.address;
  const pv = await preview(ctxSenderAddr, { nonce, ...c });
  const result = {
    label: c.label, setup: c.setup, sender: c.sender, senderAddress: w.address,
    kind: c.kind || 'sponsored-0x53', expect: c.expect, preview: pv,
    gasLimit: c.gasLimit.toString(), maxFeePerGasWei: c.maxFeePerGas.toString(),
    valueWei: c.value.toString(), snapshotBefore: before,
  };
  if (!broadcast) { result.outcome = 'preview-only'; return result; }

  let hash;
  if (c.kind === 'direct-willpay') {
    const ctx = [CHAIN_ID, ctxSenderAddr, BigInt(nonce), c.gasLimit, c.maxFeePerGas, 0n,
      [[c.to, c.value, c.data]], c.payerData];
    // Read-only return value first (eth_call from A): must be false.
    const callRaw = await rpc('eth_call', [{
      from: w.address, to: SPONSOR,
      data: sponsorIface.encodeFunctionData('willPay', [ctx]),
    }, 'latest']);
    result.willPayEthCallReturn = BigInt(callRaw) === 1n;
    const tx = await w.signTransaction({
      chainId: Number(CHAIN_ID), nonce, to: SPONSOR,
      data: sponsorIface.encodeFunctionData('willPay', [ctx]),
      value: 0n, gasLimit: 120_000n, maxFeePerGas: 10n * GWEI, maxPriorityFeePerGas: 0n, type: 2,
    });
    hash = ethers.keccak256(tx);
    try { result.broadcastHash = await rpc('eth_sendRawTransaction', [tx]); }
    catch (err) { result.outcome = 'rejected'; result.rpcError = err.message; }
  } else {
    const signed = signSponsoredTransaction(w, {
      chainId: CHAIN_ID, nonce, maxPriorityFeePerGas: 0n, maxFeePerGas: c.maxFeePerGas,
      gasLimit: c.gasLimit, to: c.to, value: c.value, data: c.data,
      payer: SPONSOR, payerData: c.payerData, accessList: [],
    });
    hash = signed.hash;
    try { result.broadcastHash = await rpc('eth_sendRawTransaction', [signed.raw]); }
    catch (err) { result.outcome = 'rejected'; result.rpcError = err.message; }
  }
  result.txHash = hash;
  result.explorerUrl = `https://atlantic.pharosscan.xyz/tx/${hash}`;
  if (result.outcome === 'rejected') {
    result.snapshotAfter = await snapshot();
    return result;
  }
  const receipt = await pollReceipt(hash);
  result.snapshotAfter = await snapshot();
  if (!receipt) { result.outcome = 'timeout'; return result; }
  result.outcome = 'included';
  const gasUsed = BigInt(receipt.gasUsed);
  const effPrice = BigInt(receipt.effectiveGasPrice || '0x0');
  const senderDelta = BigInt(result.snapshotAfter.accounts[c.sender].balanceWei)
    - BigInt(before.accounts[c.sender].balanceWei);
  const sponsoredLogs = (receipt.logs || [])
    .filter((l) => l.address.toLowerCase() === SPONSOR.toLowerCase()
      && l.topics[0]?.toLowerCase() === SPONSORED_TOPIC.toLowerCase())
    .map((l) => {
      const parsed = sponsorIface.parseLog(l);
      return { sender: parsed.args.sender, nonce: Number(parsed.args.nonce),
        reservedWei: parsed.args.reservedWei.toString(),
        reservedPros: ethers.formatEther(parsed.args.reservedWei),
        reason: Number(parsed.args.reason) };
    });
  result.receipt = {
    blockNumber: BigInt(receipt.blockNumber).toString(),
    transactionIndex: Number(BigInt(receipt.transactionIndex)),
    type: receipt.type, status: Number(BigInt(receipt.status)),
    gasUsed: gasUsed.toString(), effectiveGasPriceWei: effPrice.toString(),
    effectiveGasPriceGwei: ethers.formatUnits(effPrice, 'gwei'),
    actualFeeWei: (gasUsed * effPrice).toString(),
    actualFeePros: ethers.formatEther(gasUsed * effPrice),
    payer: receipt.payer || null,
    senderDeltaWei: senderDelta.toString(),
    senderDeltaPros: ethers.formatEther(senderDelta),
    sponsoredLogs,
  };
  return result;
}

function verdict(cases) {
  const checks = [];
  for (const r of cases) {
    const e = r.expect;
    const push = (name, ok) => checks.push({ case: r.label, check: name, ok: Boolean(ok) });
    push('preview', r.preview.ok === e.previewOk && r.preview.reasonName === e.reason);
    if (!broadcast) continue;
    if (r.outcome === 'rejected') {
      push('pre-inclusion-rejection-allowed', e.allowPreInclusionRejection === true);
      push('budget-unchanged', r.snapshotAfter.accounts[r.sender].remainingWei
        === r.snapshotBefore.accounts[r.sender].remainingWei);
      continue;
    }
    push('included', r.outcome === 'included');
    if (r.outcome !== 'included') continue;
    push('status', r.receipt.status === e.status);
    const hasLog = r.receipt.sponsoredLogs.length > 0;
    push('sponsored-log', hasLog === e.sponsored);
    const delta = BigInt(r.receipt.senderDeltaWei);
    const fee = BigInt(r.receipt.actualFeeWei);
    if (e.sponsored) push('sender-paid-nothing', delta === 0n);
    else if (r.kind === 'direct-willpay') {
      push('willpay-returned-false', r.willPayEthCallReturn === false);
      push('sender-paid-gas', delta === -fee);
      push('foreign-budget-unchanged',
        r.snapshotAfter.accounts.B.remainingWei === r.snapshotBefore.accounts.B.remainingWei
        && r.snapshotAfter.accounts.B.usedCount === r.snapshotBefore.accounts.B.usedCount);
    } else push('sender-paid-decline-gas', delta === -fee); // value never moves on decline
    const lockedDelta = BigInt(r.snapshotAfter.lockedWei) - BigInt(r.snapshotBefore.lockedWei);
    push('locked-delta', e.sponsored ? lockedDelta === -fee : lockedDelta === 0n);
    if (!e.sponsored && r.kind !== 'direct-willpay') {
      push('budget-unchanged', r.snapshotAfter.accounts[r.sender].remainingWei
        === r.snapshotBefore.accounts[r.sender].remainingWei);
    }
  }
  return { allPassed: checks.every((c) => c.ok), checks };
}

const initial = await snapshot();
console.error(`sponsor ${SPONSOR} locked ${initial.lockedPros} PROS block ${initial.blockNumber}`);
for (const [slot, a] of Object.entries(initial.accounts)) {
  console.error(`${slot} ${a.address} bal ${a.balancePros} budget ${a.remainingPros} count ${a.usedCount}/${a.countLimit}`);
}
const phase = args.includes('--phase2') ? 2 : 1;
const cases = [];
for (const c of (phase === 2 ? CASES_PHASE2 : CASES)) {
  const r = await runCase(c);
  cases.push(r);
  console.error(`${r.label}: preview=${r.preview.reasonName} outcome=${r.outcome}`
    + (r.receipt ? ` status=${r.receipt.status} block=${r.receipt.blockNumber} gasUsed=${r.receipt.gasUsed} delta=${r.receipt.senderDeltaPros}` : '')
    + (r.rpcError ? ` rpcError=${r.rpcError}` : ''));
}
const final = await snapshot();
const v = verdict(cases);
const out = {
  generatedAt: new Date().toISOString(), chainId: 688689, broadcast, phase,
  sponsor: SPONSOR, registry: REGISTRY, referenceApp: REFERENCE_APP,
  initial, cases, final, verdict: v,
};
const text = JSON.stringify(out, null, 2);
if (outFile) writeFileSync(outFile, `${text}\n`);
console.log(text);
console.error(`allPassed=${v.allPassed}`);
if (broadcast && !v.allPassed) process.exitCode = 1;
