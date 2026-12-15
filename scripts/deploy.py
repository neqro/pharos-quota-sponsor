#!/usr/bin/env python3
"""Preflight + deploy/configure QuotaSponsor on Pharos Atlantic (chain 688689).

Dependency-free (stdlib only): pure-Python Keccak-256, RLP and secp256k1
RFC6979 signing, so the exact bytes sent can be audited without trusting a
library stack. The deployer key is read from an env file whose path comes
from the COHORT_ENV environment variable (line PRIVATE_KEY_A=0x...); the key
value is never printed or logged.

Usage:
    python3 scripts/deploy.py dry-run    # offline: print exact calldata plan
    python3 scripts/deploy.py preflight
    COHORT_ENV=/path/to/cohort.env python3 scripts/deploy.py deploy

Deploy configures allowlist + budgets and calls setVaultMaxGasPrice(10 gwei)
through the sponsor's own wrapper (the registry only accepts the cap from
the sponsor contract itself; cap 0 means no 0x53 admission). It does NOT
lock funds: locking the Event Treasury PROS is Code's step once he reviews
the new address.
"""
import hashlib
import hmac as hmac_mod
import json
import os
import sys
import time
import urllib.request

RPC = "https://atlantic.dplabs-internal.com"
CHAIN_ID = 688689

CHALLENGE_SPONSOR = "0xfa219F1493D5ee63cEbC266327E40F0A299D431B"
REFERENCE_APP = "0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983"
SPONSOR_REGISTRY = "0x6971878d08a820dcd2ac83a879752788ade4f6c5"
ACCOUNT_A = "0x5e1c12e438046faf25e732aef2d21556121e7323"
ACCOUNT_B = "0x6e1ce86c1e0f34494a6978b18a8d1fd4fd97e5a3"
ACCOUNT_C = "0xbd6b6b9770078f909bf4e0d13b933e653d36d282"

# Constructor args: SponsorRegistry, per-call gas cap, maxFeePerGas cap,
# value cap (0 = sponsor pays gas only). The internal fee cap matches the
# 10 gwei vault cap below: node admission rejects maxFeePerGas above the
# registry cap anyway, so willPay should never approve above it either.
CTOR_ARGS = (SPONSOR_REGISTRY, 500_000, 10_000_000_000, 0)
# Vault gas-price cap set right after deploy, per Code Cao's review:
# 10 gwei = the 205 PROS water-level tier on Atlantic.
VAULT_MAX_GAS_PRICE = 10_000_000_000  # 10 gwei in wei
# Budgets mirroring the challenge shape: A experiments, B clean control,
# C never granted (zero quota).
GRANT_A = (20, 20_000_000_000_000_000)   # countLimit, weiBudget = 0.02 PROS
GRANT_B = (5, 10_000_000_000_000_000)    # countLimit, weiBudget = 0.01 PROS

# ---------------------------------------------------------------- keccak-256
_RC = [0x0000000000000001, 0x0000000000008082, 0x800000000000808A,
       0x8000000080008000, 0x000000000000808B, 0x0000000080000001,
       0x8000000080008081, 0x8000000000008009, 0x000000000000008A,
       0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
       0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
       0x8000000000008003, 0x8000000000008002, 0x8000000000000080,
       0x000000000000800A, 0x800000008000000A, 0x8000000080008081,
       0x8000000000008080, 0x0000000080000001, 0x8000000080008008]
_ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61],
        [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
_MASK = (1 << 64) - 1


def _rol(x, n):
    return ((x << n) | (x >> (64 - n))) & _MASK if n else x


def _keccak_f(state):
    for rc in _RC:
        c = [state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20]
             for x in range(5)]
        d = [c[(x - 1) % 5] ^ _rol(c[(x + 1) % 5], 1) for x in range(5)]
        for x in range(5):
            for y in range(5):
                state[x + 5 * y] ^= d[x]
        b = [0] * 25
        for x in range(5):
            for y in range(5):
                b[y + 5 * ((2 * x + 3 * y) % 5)] = _rol(state[x + 5 * y], _ROT[x][y])
        for x in range(5):
            for y in range(5):
                state[x + 5 * y] = b[x + 5 * y] ^ (
                    (~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y]) & _MASK
        state[0] ^= rc


def keccak256(data: bytes) -> bytes:
    rate = 136
    state = [0] * 25
    padded = bytearray(data)
    padded.append(0x01)
    while len(padded) % rate != rate - 1:
        padded.append(0x00)
    padded.append(0x80)
    for off in range(0, len(padded), rate):
        block = padded[off:off + rate]
        for i in range(rate // 8):
            state[i] ^= int.from_bytes(block[i * 8:i * 8 + 8], "little")
        _keccak_f(state)
    return b"".join(state[i].to_bytes(8, "little") for i in range(4))[:32]


def selector(sig: str) -> bytes:
    return keccak256(sig.encode())[:4]


# Self-checks against known vectors (fail loudly rather than send wrong bytes).
assert keccak256(b"").hex() == \
    "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
assert selector(
    "willPay((uint256,address,uint64,uint64,uint256,uint256,"
    "(address,uint256,bytes)[],bytes))").hex() == "1e0cf379"

# --------------------------------------------------------------------- RLP
def rlp_encode(item) -> bytes:
    if isinstance(item, int):
        if item == 0:
            return rlp_encode(b"")
        return rlp_encode(item.to_bytes((item.bit_length() + 7) // 8, "big"))
    if isinstance(item, (bytes, bytearray)):
        item = bytes(item)
        if len(item) == 1 and item[0] < 0x80:
            return item
        if len(item) <= 55:
            return bytes([0x80 + len(item)]) + item
        length = len(item).to_bytes((len(item).bit_length() + 7) // 8, "big")
        return bytes([0xB7 + len(length)]) + length + item
    if isinstance(item, list):
        payload = b"".join(rlp_encode(x) for x in item)
        if len(payload) <= 55:
            return bytes([0xC0 + len(payload)]) + payload
        length = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
        return bytes([0xF7 + len(length)]) + length + payload
    raise TypeError(type(item))


# --------------------------------------------------------------- secp256k1
_P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
_G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
      0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)


def _point_add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    x1, y1 = p
    x2, y2 = q
    if x1 == x2 and (y1 + y2) % _P == 0:
        return None
    if p == q:
        slope = (3 * x1 * x1) * pow(2 * y1, -1, _P) % _P
    else:
        slope = (y2 - y1) * pow(x2 - x1, -1, _P) % _P
    x3 = (slope * slope - x1 - x2) % _P
    y3 = (slope * (x1 - x3) - y1) % _P
    return x3, y3


def _point_mul(k, point=_G):
    result = None
    addend = point
    while k:
        if k & 1:
            result = _point_add(result, addend)
        addend = _point_add(addend, addend)
        k >>= 1
    return result


def privkey_to_address(priv: int) -> str:
    x, y = _point_mul(priv)
    pub = x.to_bytes(32, "big") + y.to_bytes(32, "big")
    return "0x" + keccak256(pub)[-20:].hex()


def _rfc6979_k(priv: int, digest: bytes) -> int:
    # RFC 6979 with HMAC-SHA256, bits2octets reduction for secp256k1.
    z = int.from_bytes(digest, "big") % _N
    bx = priv.to_bytes(32, "big") + z.to_bytes(32, "big")
    v = b"\x01" * 32
    k = b"\x00" * 32
    k = hmac_mod.new(k, v + b"\x00" + bx, hashlib.sha256).digest()
    v = hmac_mod.new(k, v, hashlib.sha256).digest()
    k = hmac_mod.new(k, v + b"\x01" + bx, hashlib.sha256).digest()
    v = hmac_mod.new(k, v, hashlib.sha256).digest()
    while True:
        v = hmac_mod.new(k, v, hashlib.sha256).digest()
        candidate = int.from_bytes(v, "big")
        if 1 <= candidate < _N:
            return candidate
        k = hmac_mod.new(k, v + b"\x00", hashlib.sha256).digest()
        v = hmac_mod.new(k, v, hashlib.sha256).digest()


def sign_digest(priv: int, digest: bytes):
    z = int.from_bytes(digest, "big")
    k = _rfc6979_k(priv, digest)
    rx, ry = _point_mul(k)
    r = rx % _N
    recid = (ry & 1) | (2 if rx >= _N else 0)
    s = (pow(k, -1, _N) * (z + r * priv)) % _N
    if s > _N // 2:  # low-s normalisation flips recovery parity
        s = _N - s
        recid ^= 1
    return r, s, recid


# ---------------------------------------------------------------------- RPC
_id = [0]


def rpc(method, params):
    _id[0] += 1
    body = json.dumps({"jsonrpc": "2.0", "id": _id[0],
                       "method": method, "params": params}).encode()
    req = urllib.request.Request(
        RPC, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        out = json.load(resp)
    if "error" in out:
        raise RuntimeError(f"{method} error: {out['error']}")
    return out["result"]


def eth_call(to, data: bytes):
    return rpc("eth_call", [{"to": to, "data": "0x" + data.hex()}, "latest"])


def call_uint(to, sig, args=b""):
    return int(eth_call(to, selector(sig) + args), 16)


def word(value) -> bytes:
    if isinstance(value, str) and value.startswith("0x"):  # address
        return int(value, 16).to_bytes(32, "big")
    if isinstance(value, (bytes, bytearray)):  # bytes4, left-aligned
        return bytes(value).ljust(32, b"\x00")
    return int(value).to_bytes(32, "big")


def fmt_pros(wei):
    return f"{wei / 1e18:.6f} PROS ({wei} wei)"


# ------------------------------------------------------------------ actions
def preflight():
    gas_price = int(rpc("eth_gasPrice", []), 16)
    print(f"eth_gasPrice: {gas_price} wei = {gas_price / 1e9} gwei")
    locked = call_uint(SPONSOR_REGISTRY, "lockedBalanceOf(address)",
                       word(CHALLENGE_SPONSOR))
    cap = call_uint(SPONSOR_REGISTRY, "maxGasPriceOf(address)",
                    word(CHALLENGE_SPONSOR))
    print(f"ChallengeSponsor registry lockedBalanceOf: {fmt_pros(locked)}")
    print(f"ChallengeSponsor registry maxGasPriceOf: {cap} wei = {cap / 1e9} gwei")
    for label, acct in [("A", ACCOUNT_A), ("B", ACCOUNT_B), ("C", ACCOUNT_C)]:
        try:
            budget = call_uint(CHALLENGE_SPONSOR, "remainingBudgetWei(address)",
                               word(acct))
            print(f"ChallengeSponsor remainingBudgetWei({label}): {fmt_pros(budget)}")
        except RuntimeError as e:
            print(f"ChallengeSponsor remainingBudgetWei({label}): unreadable ({e})")
    bal_a = int(rpc("eth_getBalance", [ACCOUNT_A, "latest"]), 16)
    print(f"Account A balance: {fmt_pros(bal_a)}")
    return gas_price, bal_a


def load_privkey_a() -> int:
    path = os.environ["COHORT_ENV"]
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if line.startswith("PRIVATE_KEY_A="):
                value = line.split("=", 1)[1].strip().strip('"').strip("'")
                return int(value, 16)
    raise RuntimeError("PRIVATE_KEY_A not found in COHORT_ENV file")


def send_tx(priv, nonce, gas_price, gas_limit, to, value, data: bytes):
    to_bytes = bytes.fromhex(to[2:]) if to else b""
    signing = [nonce, gas_price, gas_limit, to_bytes, value, data,
               CHAIN_ID, 0, 0]
    digest = keccak256(rlp_encode(signing))
    r, s, recid = sign_digest(priv, digest)
    v = CHAIN_ID * 2 + 35 + recid
    raw = rlp_encode([nonce, gas_price, gas_limit, to_bytes, value, data, v, r, s])
    return rpc("eth_sendRawTransaction", ["0x" + raw.hex()])


def wait_receipt(tx_hash, timeout=180):
    deadline = time.time() + timeout
    while time.time() < deadline:
        receipt = rpc("eth_getTransactionReceipt", [tx_hash])
        if receipt:
            return receipt
        time.sleep(3)
    raise RuntimeError(f"no receipt for {tx_hash} within {timeout}s")


def deploy():
    repo = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    artifact = os.path.join(repo, "out", "QuotaSponsor.sol", "QuotaSponsor.json")
    with open(artifact) as fh:
        creation = json.load(fh)["bytecode"]["object"]
    init_code = bytes.fromhex(creation[2:]) + b"".join(word(a) for a in CTOR_ARGS)

    priv = load_privkey_a()
    sender = privkey_to_address(priv)
    assert sender.lower() == ACCOUNT_A.lower(), \
        f"derived sender {sender} != account A {ACCOUNT_A}; refusing to send"
    print(f"Deployer (account A): {sender}")

    gas_price, balance_before = preflight()
    # Atlantic base fee has been flat 1 gwei; never pay above the quoted
    # price, and if the quote is higher than 1 gwei still try 1 gwei first
    # (previous deployment was included at 1 gwei) to preserve A's balance.
    tx_gas_price = min(gas_price, 1_000_000_000)
    print(f"Using tx gasPrice: {tx_gas_price} wei = {tx_gas_price / 1e9} gwei")

    nonce = int(rpc("eth_getTransactionCount", [sender, "latest"]), 16)
    est = int(rpc("eth_estimateGas",
                  [{"from": sender, "data": "0x" + init_code.hex()}]), 16)
    gas_limit = est * 120 // 100
    print(f"Deploy gas estimate {est}, limit {gas_limit}, "
          f"max cost {fmt_pros(gas_limit * tx_gas_price)}")
    if gas_limit * tx_gas_price > balance_before:
        raise RuntimeError("insufficient balance for deploy at this gas price")

    txs = []
    tx_hash = send_tx(priv, nonce, tx_gas_price, gas_limit, None, 0, init_code)
    print(f"deploy tx: {tx_hash}")
    receipt = wait_receipt(tx_hash)
    assert receipt["status"] == "0x1", f"deploy failed: {receipt}"
    sponsor = receipt["contractAddress"]
    print(f"QuotaSponsor deployed: {sponsor} "
          f"(block {int(receipt['blockNumber'], 16)}, "
          f"gasUsed {int(receipt['gasUsed'], 16)})")
    txs.append({"label": "deploy QuotaSponsor", "hash": tx_hash,
                "blockNumber": int(receipt["blockNumber"], 16),
                "gasUsed": int(receipt["gasUsed"], 16)})
    nonce += 1

    run_selector = selector("run(uint256)")
    config = [
        ("setAllowlist ReferenceApp run(uint256)",
         selector("setAllowlist(address,bytes4,bool)")
         + word(REFERENCE_APP) + word(run_selector) + word(1)),
        ("grantBudget A", selector("grantBudget(address,uint64,uint256)")
         + word(ACCOUNT_A) + word(GRANT_A[0]) + word(GRANT_A[1])),
        ("grantBudget B", selector("grantBudget(address,uint64,uint256)")
         + word(ACCOUNT_B) + word(GRANT_B[0]) + word(GRANT_B[1])),
        ("setVaultMaxGasPrice 10 gwei",
         selector("setVaultMaxGasPrice(uint256)") + word(VAULT_MAX_GAS_PRICE)),
    ]
    for label, data in config:
        est = int(rpc("eth_estimateGas",
                      [{"from": sender, "to": sponsor,
                        "data": "0x" + data.hex()}]), 16)
        tx_hash = send_tx(priv, nonce, tx_gas_price, est * 150 // 100,
                          sponsor, 0, data)
        receipt = wait_receipt(tx_hash)
        assert receipt["status"] == "0x1", f"{label} failed: {receipt}"
        print(f"{label}: {tx_hash} (gasUsed {int(receipt['gasUsed'], 16)})")
        txs.append({"label": label, "hash": tx_hash,
                    "blockNumber": int(receipt["blockNumber"], 16),
                    "gasUsed": int(receipt["gasUsed"], 16)})
        nonce += 1

    # ---- on-chain verification (read-only) ----
    code = rpc("eth_getCode", [sponsor, "latest"])
    print(f"code size: {(len(code) - 2) // 2} bytes")
    owner = "0x" + eth_call(sponsor, selector("owner()"))[-40:]
    print(f"owner: {owner}")
    assert owner.lower() == ACCOUNT_A.lower()
    print(f"paused: {call_uint(sponsor, 'paused()')}")
    print(f"perCallGasCap: {call_uint(sponsor, 'perCallGasCap()')}")
    print(f"maxFeePerGasCap: {call_uint(sponsor, 'maxFeePerGasCap()')} wei")
    print(f"maxValue: {call_uint(sponsor, 'maxValue()')}")
    allowed = call_uint(sponsor, "allowlisted(address,bytes4)",
                        word(REFERENCE_APP) + word(run_selector))
    print(f"allowlisted(ReferenceApp, run(uint256)={run_selector.hex()}): {allowed}")
    assert allowed == 1
    accounts = {}
    for label, acct in [("A", ACCOUNT_A), ("B", ACCOUNT_B), ("C", ACCOUNT_C)]:
        raw = eth_call(sponsor, selector("accounts(address)") + word(acct))[2:]
        words = [int(raw[i:i + 64], 16) for i in range(0, len(raw), 64)]
        remaining = call_uint(sponsor, "remainingBudgetWei(address)", word(acct))
        accounts[label] = {
            "address": acct, "authorized": bool(words[0]),
            "countLimit": words[1], "usedCount": words[2],
            "weiBudget": str(words[3]), "usedWei": str(words[4]),
            "remainingBudgetWei": str(remaining),
        }
        print(f"account {label}: authorized={bool(words[0])} "
              f"countLimit={words[1]} usedCount={words[2]} "
              f"weiBudget={words[3]} usedWei={words[4]} "
              f"remaining={remaining}")
    registry_addr = "0x" + eth_call(sponsor, selector("registry()"))[-40:]
    print(f"registry: {registry_addr}")
    assert registry_addr.lower() == SPONSOR_REGISTRY.lower()
    vault_cap = call_uint(SPONSOR_REGISTRY, "maxGasPriceOf(address)",
                          word(sponsor))
    print(f"SponsorRegistry maxGasPriceOf(sponsor): {vault_cap} wei "
          f"= {vault_cap / 1e9} gwei")
    assert vault_cap == VAULT_MAX_GAS_PRICE, \
        "vault cap not set; 0x53 admission would reject this sponsor"
    vault_locked = call_uint(SPONSOR_REGISTRY, "lockedBalanceOf(address)",
                             word(sponsor))
    print(f"SponsorRegistry lockedBalanceOf(sponsor): {fmt_pros(vault_locked)}")
    balance_after = int(rpc("eth_getBalance", [sender, "latest"]), 16)
    print(f"Account A balance before {fmt_pros(balance_before)} "
          f"after {fmt_pros(balance_after)} "
          f"spent {fmt_pros(balance_before - balance_after)}")

    record = {
        "network": "Pharos Atlantic Testnet",
        "chainId": CHAIN_ID,
        "quotaSponsor": sponsor,
        "deployer": sender,
        "sponsorRegistry": SPONSOR_REGISTRY,
        "constructorCaps": {"perCallGasCap": CTOR_ARGS[1],
                            "maxFeePerGasCapWei": CTOR_ARGS[2],
                            "maxValueWei": CTOR_ARGS[3]},
        "vaultMaxGasPriceWei": vault_cap,
        "vaultLockedBalanceWei": str(vault_locked),
        "allowlist": [{"target": REFERENCE_APP,
                       "selector": "0x" + run_selector.hex(),
                       "signature": "run(uint256)"}],
        "accounts": accounts,
        "deployerBalanceBeforeWei": str(balance_before),
        "deployerBalanceAfterWei": str(balance_after),
        "txGasPriceWei": tx_gas_price,
        "sponsorRegistryTouched": True,
        "txs": txs,
    }
    out_path = os.path.join(repo, "deployment.json")
    # Preserve the previous deployment as superseded history instead of
    # silently overwriting it (the first deployment lacked vault wrappers,
    # so the Event Treasury could not lock funds on it).
    try:
        with open(out_path) as fh:
            previous = json.load(fh)
        if previous.get("quotaSponsor", "").lower() != sponsor.lower():
            record["supersededDeployment"] = previous
    except (OSError, ValueError):
        pass
    with open(out_path, "w") as fh:
        json.dump(record, fh, indent=2)
    print(f"wrote {out_path}")


def dry_run():
    """Offline plan: exact init code tail + config calldata, no keys, no RPC."""
    repo = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    artifact = os.path.join(repo, "out", "QuotaSponsor.sol", "QuotaSponsor.json")
    with open(artifact) as fh:
        creation = json.load(fh)["bytecode"]["object"]
    init_code = bytes.fromhex(creation[2:]) + b"".join(word(a) for a in CTOR_ARGS)
    print(f"chainId: {CHAIN_ID}")
    print(f"creation code: {(len(creation) - 2) // 2} bytes; "
          f"init code with ctor args: {len(init_code)} bytes")
    print(f"ctor args: registry={CTOR_ARGS[0]} perCallGasCap={CTOR_ARGS[1]} "
          f"maxFeePerGasCap={CTOR_ARGS[2]} maxValue={CTOR_ARGS[3]}")
    run_selector = selector("run(uint256)")
    plan = [
        ("setAllowlist ReferenceApp run(uint256)",
         selector("setAllowlist(address,bytes4,bool)")
         + word(REFERENCE_APP) + word(run_selector) + word(1)),
        ("grantBudget A (20 calls / 0.02 PROS)",
         selector("grantBudget(address,uint64,uint256)")
         + word(ACCOUNT_A) + word(GRANT_A[0]) + word(GRANT_A[1])),
        ("grantBudget B (5 calls / 0.01 PROS)",
         selector("grantBudget(address,uint64,uint256)")
         + word(ACCOUNT_B) + word(GRANT_B[0]) + word(GRANT_B[1])),
        ("setVaultMaxGasPrice 10 gwei",
         selector("setVaultMaxGasPrice(uint256)") + word(VAULT_MAX_GAS_PRICE)),
    ]
    print("config txs (account C stays unauthorized, never granted):")
    for label, data in plan:
        print(f"  {label}: 0x{data.hex()}")
    print("then verify: registry() == SponsorRegistry, "
          "maxGasPriceOf(sponsor) == 10000000000, allowlist, budgets A/B/C")
    print("dry-run only: nothing sent, no key read")


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "preflight"
    if mode == "preflight":
        preflight()
    elif mode == "deploy":
        deploy()
    elif mode == "dry-run":
        dry_run()
    else:
        raise SystemExit(f"unknown mode {mode!r} (preflight|deploy|dry-run)")
