// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISponsor, ISponsorRegistry} from "./ISponsor.sol";

/// @title QuotaSponsor — per-sender quota policy for Pharos native 0x53
///        sponsored transactions ("Build Gasless" Track 1).
/// @notice A sponsor-side policy contract: the node asks willPay(ctx)
///         before executing a sponsored transaction; this contract approves
///         only if ALL of the following hold:
///           - ctx is well-formed for this policy (chainId 688689, exactly
///             one call, calldata at least 4 bytes) and ctx.sender is the
///             actual caller (msg.sender) — identity never comes from the
///             sender-chosen, untrusted payerData;
///           - the single call targets an allowlisted (target, selector);
///           - call value, gasLimit and maxFeePerGas are within owner caps
///             (value cap defaults to 0: sponsor pays gas, never value);
///           - the sender is authorized (granted a budget) and still has
///             count quota and wei budget left. The wei reservation is the
///             worst case gasLimit * maxFeePerGas, charged up front because
///             actual gasUsed is unknowable inside willPay.
/// @dev    Determinism / parallelism rules of the 0x53 hook shape this
///         design:
///           - willPay reads no block.timestamp / block.number / blockhash
///             and makes no external calls, so the admission-time decision
///             equals the execution-time decision. (That is why there is no
///             daily window and no cooldown here, unlike the ERC-4337
///             predecessor: budgets are lifetime/epoch quotas the owner
///             resets explicitly.)
///           - The only storage writes in willPay are to the sender's own
///             account slots (accounts[sender]); there is no shared/global
///             counter, so sponsored transactions from different senders do
///             not serialise on a common write slot. Config (caps, pause,
///             allowlist) is read-only during willPay.
///           - Declines return false instead of reverting, and the same
///             evaluation is exposed read-only via checkPayment() with a
///             reason code, so a decline can be previewed and explained
///             before anything is broadcast.
///         Approved quota is consumed inside willPay, so it stays consumed
///         even if the target call reverts afterwards (protocol semantics:
///         willPay writes persist on approval). The Sponsored event records
///         the reservation for off-chain metering / fee attribution.
contract QuotaSponsor is ISponsor {
    // ---- reason codes returned by checkPayment() ----
    uint8 public constant REASON_OK = 0;
    uint8 public constant REASON_PAUSED = 1;
    uint8 public constant REASON_NOT_ALLOWLISTED = 2;
    uint8 public constant REASON_VALUE_TOO_HIGH = 3;
    uint8 public constant REASON_GAS_CAP_EXCEEDED = 4;
    uint8 public constant REASON_FEE_CAP_EXCEEDED = 5;
    uint8 public constant REASON_QUOTA_EXHAUSTED = 6;
    uint8 public constant REASON_MALFORMED_CONTEXT = 7;
    uint8 public constant REASON_UNAUTHORIZED = 8;

    /// @notice Atlantic testnet chain id; contexts for any other chain are
    ///         declined as malformed rather than evaluated.
    uint256 public constant EXPECTED_CHAIN_ID = 688689;

    /// @notice SponsorRegistry vault holding this sponsor's locked PROS.
    ///         Immutable (bytecode, not storage), so it adds no slot to the
    ///         willPay read/write set and does not change the accounts
    ///         storage layout.
    ISponsorRegistry public immutable registry;

    address public owner;
    bool public paused;

    // ---- owner-tunable caps (read-only during willPay) ----
    uint256 public perCallGasCap;   // max ctx.gasLimit for a sponsored call
    uint256 public maxFeePerGasCap; // max ctx.maxFeePerGas (wei)
    uint256 public maxValue;        // max call value (wei); 0 = gas only

    /// @notice Per-sender quota account. authorized=false means zero quota
    ///         (the "C" case): such senders are always declined.
    /// @dev    authorized/countLimit/usedCount pack into one slot;
    ///         weiBudget and usedWei take one slot each. All three slots are
    ///         keyed by sender, so willPay writes never touch a shared slot.
    struct Account {
        bool authorized;
        uint64 countLimit; // max sponsored calls before owner reset
        uint64 usedCount;  // sponsored calls consumed
        uint256 weiBudget; // max reserved wei (gasLimit*maxFeePerGas sum)
        uint256 usedWei;   // reserved wei consumed
    }
    mapping(address => Account) public accounts;

    /// @notice Allowlist: target => selector => allowed.
    mapping(address => mapping(bytes4 => bool)) public allowlisted;

    /// @notice Emitted on every approval, inside willPay, so it persists
    ///         even if the target call reverts. reservedWei is the worst
    ///         case charged against the sender's budget.
    event Sponsored(address indexed sender, uint64 nonce, uint256 reservedWei, uint8 reason);
    event BudgetGranted(address indexed sender, uint64 countLimit, uint256 weiBudget);
    event BudgetRevoked(address indexed sender);
    event UsageReset(address indexed sender);
    event AllowlistSet(address indexed target, bytes4 indexed selector, bool allowed);
    event CapsSet(uint256 perCallGasCap, uint256 maxFeePerGasCap, uint256 maxValue);
    event PausedSet(bool paused);
    event OwnershipTransferred(address indexed from, address indexed to);
    event VaultMaxGasPriceSet(uint256 priceWei);
    event VaultFunded(uint256 amountWei);
    event VaultWithdrawRequested(uint256 amountWei);
    event VaultClaimed(uint256 amountWei);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(
        address _registry,
        uint256 _perCallGasCap,
        uint256 _maxFeePerGasCap,
        uint256 _maxValue
    ) {
        require(_registry != address(0), "zero registry");
        registry = ISponsorRegistry(_registry);
        owner = msg.sender;
        _setCaps(_perCallGasCap, _maxFeePerGasCap, _maxValue);
    }

    /// @notice Accept PROS paid back by SponsorRegistry.claim() (and any
    ///         other plain transfer). Without this the vault exit could
    ///         never complete: the registry pays msg.sender, i.e. this
    ///         contract.
    receive() external payable {}

    // ---------------- SponsorRegistry vault wrappers ----------------
    // The registry keys every vault by msg.sender, so only this contract
    // can set its own gas-price cap or exit its own vault. These wrappers
    // follow QuotaGuardSponsorTemplate naming/semantics; all state-changing
    // ones are owner-only. None of them is reachable from willPay, so the
    // deterministic, no-external-call property of the 0x53 hook is intact.

    /// @notice Set the vault gas-price cap before locking funds. Raising it
    ///         also raises the registry water level. Until this is called,
    ///         registry.maxGasPriceOf(this) is 0 and no 0x53 transaction
    ///         naming this sponsor passes node admission.
    function setVaultMaxGasPrice(uint256 priceWei) external onlyOwner {
        registry.setMaxGasPrice(priceWei);
        emit VaultMaxGasPriceSet(priceWei);
    }

    /// @notice Fund this sponsor's vault with the PROS sent along.
    function fundAndLock() external payable onlyOwner {
        registry.lockFor{value: msg.value}(address(this));
        emit VaultFunded(msg.value);
    }

    /// @notice PROS currently locked for this sponsor in the registry.
    function lockedBalance() external view returns (uint256) {
        return registry.lockedBalanceOf(address(this));
    }

    /// @notice Request vault exit. The registry requires the amount to
    ///         equal the full locked balance (all-or-nothing), so this
    ///         always withdraws everything; sponsorship stops while the
    ///         exit is pending, and claim() collects after the registry's
    ///         withdraw delay.
    function withdraw() external onlyOwner {
        uint256 amount = registry.lockedBalanceOf(address(this));
        registry.withdraw(amount);
        emit VaultWithdrawRequested(amount);
    }

    /// @notice Collect a matured vault exit and sweep the proceeds (plus
    ///         any stray balance this contract holds) back to the owner,
    ///         so locked Event Treasury PROS is always recoverable.
    function claim() external onlyOwner {
        registry.claim();
        uint256 amount = address(this).balance;
        emit VaultClaimed(amount);
        if (amount > 0) {
            (bool sent, ) = owner.call{value: amount}("");
            require(sent, "sweep to owner failed");
        }
    }

    // ---------------- admin (owner) ----------------

    /// @notice Grant (or replace) a sender's quota. Does not reset usage;
    ///         call resetUsage() as well to start a fresh epoch.
    function grantBudget(address sender, uint64 countLimit, uint256 weiBudget) external onlyOwner {
        Account storage a = accounts[sender];
        a.authorized = true;
        a.countLimit = countLimit;
        a.weiBudget = weiBudget;
        emit BudgetGranted(sender, countLimit, weiBudget);
    }

    /// @notice Remove a sender's authorization (back to zero quota).
    ///         Usage counters are kept for audit; resetUsage() clears them.
    function revokeBudget(address sender) external onlyOwner {
        accounts[sender].authorized = false;
        emit BudgetRevoked(sender);
    }

    /// @notice Zero a sender's consumed count/wei (new epoch). This is the
    ///         deterministic replacement for a time-based daily window.
    function resetUsage(address sender) external onlyOwner {
        Account storage a = accounts[sender];
        a.usedCount = 0;
        a.usedWei = 0;
        emit UsageReset(sender);
    }

    function setAllowlist(address target, bytes4 selector, bool allowed) external onlyOwner {
        allowlisted[target][selector] = allowed;
        emit AllowlistSet(target, selector, allowed);
    }

    function setCaps(uint256 _perCallGasCap, uint256 _maxFeePerGasCap, uint256 _maxValue)
        external
        onlyOwner
    {
        _setCaps(_perCallGasCap, _maxFeePerGasCap, _maxValue);
    }

    function _setCaps(uint256 a, uint256 b, uint256 c) internal {
        perCallGasCap = a;
        maxFeePerGasCap = b;
        maxValue = c;
        emit CapsSet(a, b, c);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    function transferOwnership(address to) external onlyOwner {
        require(to != address(0), "zero address");
        emit OwnershipTransferred(owner, to);
        owner = to;
    }

    // ---------------- views ----------------

    /// @notice Wei budget still available to `sender` (0 if unauthorized).
    ///         Named to mirror the challenge sponsor's budget view so
    ///         boundary evidence reads the same way.
    function remainingBudgetWei(address sender) external view returns (uint256) {
        Account storage a = accounts[sender];
        if (!a.authorized || a.usedWei >= a.weiBudget) return 0;
        return a.weiBudget - a.usedWei;
    }

    /// @notice Read-only preview of the policy decision for `ctx`, with the
    ///         reason code willPay() would act on. Consumes nothing.
    /// @dev    Unlike willPay(), this does not require ctx.sender ==
    ///         msg.sender: it answers "would policy approve this context
    ///         for ctx.sender?", so anyone can preview. willPay() adds the
    ///         caller-binding check on top.
    function checkPayment(PaymentContext calldata ctx)
        external
        view
        returns (bool ok, uint8 reason)
    {
        (ok, reason, ) = _evaluate(ctx);
    }

    // ---------------- the 0x53 hook ----------------

    /// @inheritdoc ISponsor
    function willPay(PaymentContext calldata ctx) external returns (bool) {
        // Identity binding: the node calls willPay as the real sender.
        // Anything else is not a context we can trust, whatever payerData
        // claims. Decline (return false), never revert.
        if (ctx.sender != msg.sender) return false;

        (bool ok, , uint256 reservedWei) = _evaluate(ctx);
        if (!ok) return false;

        // Consume quota now: on approval these writes persist even if the
        // target call reverts, which is exactly the intended accounting
        // (quota is spent by failed sponsored transactions too).
        Account storage a = accounts[ctx.sender];
        a.usedCount += 1;
        a.usedWei += reservedWei;
        emit Sponsored(ctx.sender, ctx.nonce, reservedWei, REASON_OK);
        return true;
    }

    /// @dev Pure policy evaluation shared by willPay() and checkPayment().
    ///      No block environment reads, no external calls; the only state
    ///      read is this contract's config and the sender's account.
    ///      payerData is deliberately never read.
    function _evaluate(PaymentContext calldata ctx)
        internal
        view
        returns (bool ok, uint8 reason, uint256 reservedWei)
    {
        if (paused) return (false, REASON_PAUSED, 0);
        if (ctx.chainId != EXPECTED_CHAIN_ID) return (false, REASON_MALFORMED_CONTEXT, 0);
        if (ctx.calls.length != 1) return (false, REASON_MALFORMED_CONTEXT, 0);

        Call calldata call = ctx.calls[0];
        if (call.data.length < 4) return (false, REASON_MALFORMED_CONTEXT, 0);
        bytes4 selector;
        bytes calldata data = call.data;
        assembly {
            // First 4 calldata bytes of the inner call = its selector.
            selector := calldataload(data.offset)
        }
        if (!allowlisted[call.to][selector]) return (false, REASON_NOT_ALLOWLISTED, 0);
        if (call.value > maxValue) return (false, REASON_VALUE_TOO_HIGH, 0);
        if (ctx.gasLimit > perCallGasCap) return (false, REASON_GAS_CAP_EXCEEDED, 0);
        if (ctx.maxFeePerGas > maxFeePerGasCap) return (false, REASON_FEE_CAP_EXCEEDED, 0);

        Account storage a = accounts[ctx.sender];
        if (!a.authorized) return (false, REASON_UNAUTHORIZED, 0);
        if (a.usedCount >= a.countLimit) return (false, REASON_QUOTA_EXHAUSTED, 0);

        // Worst-case reservation; caps above bound both factors, so this
        // cannot overflow for any sane owner configuration.
        reservedWei = uint256(ctx.gasLimit) * ctx.maxFeePerGas;
        if (a.usedWei + reservedWei > a.weiBudget) {
            return (false, REASON_QUOTA_EXHAUSTED, 0);
        }
        return (true, REASON_OK, reservedWei);
    }
}
