// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ISponsor — Pharos native sponsored-transaction (type 0x53) policy hook.
/// @notice Interface as documented for Atlantic (chainId 688689) in the
///         "Build Gasless" Step 2 materials. The node builds a
///         PaymentContext from the signed 0x53 transaction and calls
///         willPay() AS THE SENDER (msg.sender == real sender, msg.value == 0)
///         before executing the target call.
/// @dev    The willPay selector is fixed by the protocol:
///         willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))
///         == 0x1e0cf379. Any field order/type change breaks it; the unit
///         tests assert the selector programmatically.
interface ISponsor {
    struct Call {
        address to;
        uint256 value;
        bytes data;
    }

    struct PaymentContext {
        uint256 chainId;                    // 1
        address sender;                     // 2
        uint64 nonce;                       // 3
        uint64 gasLimit;                    // 4
        uint256 maxFeePerGas;               // 5
        uint256 effectivePriorityFeePerGas; // 6
        Call[] calls;                       // 7
        bytes payerData;                    // 8 (opaque, sender-chosen, UNTRUSTED)
    }

    /// @notice Return true to sponsor (pay gas for) this transaction.
    /// @dev    Returning false, reverting, running out of gas, or returning
    ///         malformed data declines: all willPay writes/events roll back,
    ///         the target call does not run, and the sender pays the gas.
    ///         Returning true keeps willPay writes/events even if the target
    ///         call later reverts, so quota is spent by failed transactions.
    ///         Implementations must be deterministic: no block.timestamp /
    ///         block.number / blockhash, no external calls.
    function willPay(PaymentContext calldata ctx) external returns (bool);
}

/// @title ISponsorRegistry — Pharos SponsorRegistry vault interface.
/// @notice Mirrors the starter kit's ISponsorRegistry (Atlantic registry at
///         0x6971878d08a820dcd2ac83a879752788ade4f6c5). The registry keys
///         every vault by msg.sender, so a contract sponsor must wrap these
///         calls itself: nobody else can set its gas-price cap, request its
///         exit, or claim its funds.
interface ISponsorRegistry {
    function lock() external payable;
    function lockFor(address sponsor) external payable;
    function lockedBalanceOf(address sponsor) external view returns (uint256);
    function setMaxGasPrice(uint256 maxGasPrice) external;
    function maxGasPriceOf(address sponsor) external view returns (uint256);
    /// @dev `amount` must equal the full locked balance. Sponsorship stops
    ///      while the exit is pending.
    function withdraw(uint256 amount) external;
    /// @dev Callable once `getWithdrawDelayBlocks()` blocks have passed
    ///      since `withdraw`. Pays the pending amount to msg.sender.
    function claim() external;
    function withdrawalOf(address sponsor)
        external
        view
        returns (uint256 amount, uint256 readyBlock);
    function getWithdrawDelayBlocks() external view returns (uint256);
}
