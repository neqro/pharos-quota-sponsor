// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISponsor, ISponsorRegistry} from "../src/ISponsor.sol";
import {QuotaSponsor} from "../src/QuotaSponsor.sol";

/// @dev SponsorRegistry stand-in with the real vault semantics that matter
///      here: vaults keyed by msg.sender, full-balance-only withdraw,
///      claim() pays the pending amount to msg.sender.
contract MockSponsorRegistry is ISponsorRegistry {
    mapping(address => uint256) public locked;
    mapping(address => uint256) public caps;
    mapping(address => uint256) public pending;

    function lock() external payable {
        locked[msg.sender] += msg.value;
    }

    function lockFor(address sponsor) external payable {
        locked[sponsor] += msg.value;
    }

    function lockedBalanceOf(address sponsor) external view returns (uint256) {
        return locked[sponsor];
    }

    function setMaxGasPrice(uint256 maxGasPrice) external {
        caps[msg.sender] = maxGasPrice;
    }

    function maxGasPriceOf(address sponsor) external view returns (uint256) {
        return caps[sponsor];
    }

    function withdraw(uint256 amount) external {
        require(amount == locked[msg.sender], "must withdraw full balance");
        require(amount > 0, "nothing locked");
        locked[msg.sender] = 0;
        pending[msg.sender] = amount;
    }

    function claim() external {
        uint256 amount = pending[msg.sender];
        require(amount > 0, "nothing to claim");
        pending[msg.sender] = 0;
        (bool sent, ) = msg.sender.call{value: amount}("");
        require(sent, "claim payout failed");
    }

    function withdrawalOf(address sponsor)
        external
        view
        returns (uint256 amount, uint256 readyBlock)
    {
        return (pending[sponsor], 0);
    }

    function getWithdrawDelayBlocks() external pure returns (uint256) {
        return 256;
    }
}

/// @dev Minimal cheatcode surface, declared locally so the test suite has
///      zero external dependencies (no forge-std checkout needed).
interface Vm {
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function expectRevert() external;
    function deal(address account, uint256 newBalance) external;
}

/// @title QuotaSponsor unit tests with fabricated PaymentContexts.
/// @notice Mirrors the challenge shape: A = experimenter with the larger
///         budget, B = clean control with a smaller budget, C = zero quota
///         (never granted). ReferenceApp stand-in target with run(uint256).
contract QuotaSponsorTest {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    address internal constant A = address(0xA1);
    address internal constant B = address(0xB2);
    address internal constant C = address(0xC3);
    address internal constant REF_APP = address(0xBEEF);
    address internal constant OTHER_APP = address(0xDEAD);

    uint256 internal constant GAS_CAP = 500_000;
    uint256 internal constant FEE_CAP = 20 gwei;
    uint64 internal constant DEFAULT_GAS = 100_000;
    uint256 internal constant DEFAULT_FEE = 10 gwei;
    // DEFAULT_GAS * DEFAULT_FEE = 1e15 wei = 0.001 ether reserved per call.
    uint256 internal constant DEFAULT_RESERVED = 0.001 ether;

    QuotaSponsor internal sponsor;
    MockSponsorRegistry internal registry;

    /// @dev The test contract is the sponsor owner; it must accept the
    ///      claim() sweep back.
    receive() external payable {}

    function setUp() public {
        registry = new MockSponsorRegistry();
        sponsor = new QuotaSponsor(address(registry), GAS_CAP, FEE_CAP, 0);
        sponsor.setAllowlist(REF_APP, bytes4(keccak256("run(uint256)")), true);
        sponsor.grantBudget(A, 20, 0.02 ether);
        sponsor.grantBudget(B, 5, 0.01 ether);
        // C intentionally never granted: zero quota.
    }

    // ---------------- helpers ----------------

    function _ctx(address sender) internal pure returns (ISponsor.PaymentContext memory ctx) {
        ctx.chainId = 688689;
        ctx.sender = sender;
        ctx.nonce = 0;
        ctx.gasLimit = DEFAULT_GAS;
        ctx.maxFeePerGas = DEFAULT_FEE;
        ctx.effectivePriorityFeePerGas = 0;
        ctx.calls = new ISponsor.Call[](1);
        ctx.calls[0] = ISponsor.Call({
            to: REF_APP,
            value: 0,
            data: abi.encodeWithSignature("run(uint256)", 1)
        });
        ctx.payerData = "";
    }

    function _willPayAs(address caller, ISponsor.PaymentContext memory ctx)
        internal
        returns (bool)
    {
        vm.prank(caller);
        return sponsor.willPay(ctx);
    }

    function _assertTrue(bool v, string memory what) internal pure {
        require(v, what);
    }

    function _assertFalse(bool v, string memory what) internal pure {
        require(!v, what);
    }

    function _assertEq(uint256 a, uint256 b, string memory what) internal pure {
        require(a == b, what);
    }

    // ---------------- interface ----------------

    function testWillPaySelectorIsProtocolFixed() public pure {
        require(
            ISponsor.willPay.selector == bytes4(0x1e0cf379),
            "willPay selector must be 0x1e0cf379"
        );
        require(
            ISponsor.willPay.selector
                == bytes4(
                    keccak256(
                        "willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))"
                    )
                ),
            "willPay signature string mismatch"
        );
    }

    // ---------------- happy path ----------------

    function testHappyPathConsumesCountAndWei() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertTrue(ok, "preview should approve");
        _assertEq(reason, sponsor.REASON_OK(), "preview reason OK");
        // Preview consumes nothing.
        _assertEq(sponsor.remainingBudgetWei(A), 0.02 ether, "preview must not consume");

        _assertTrue(_willPayAs(A, ctx), "willPay should approve A");
        (, , uint64 usedCount, , uint256 usedWei) = sponsor.accounts(A);
        _assertEq(usedCount, 1, "usedCount after one approval");
        _assertEq(usedWei, DEFAULT_RESERVED, "usedWei = gasLimit*maxFeePerGas");
        _assertEq(
            sponsor.remainingBudgetWei(A),
            0.02 ether - DEFAULT_RESERVED,
            "remaining budget decreased by reservation"
        );
    }

    function testReservedWeiMathOddNumbers() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.gasLimit = 53_501;
        ctx.maxFeePerGas = 7 gwei;
        _assertTrue(_willPayAs(A, ctx), "approve odd numbers");
        (, , , , uint256 usedWei) = sponsor.accounts(A);
        _assertEq(usedWei, uint256(53_501) * 7 gwei, "exact worst-case reservation");
    }

    // ---------------- identity ----------------

    function testSenderMismatchDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A); // claims sender A...
        _assertFalse(_willPayAs(B, ctx), "...but caller is B: must decline");
        (, , uint64 usedCount, , uint256 usedWei) = sponsor.accounts(A);
        _assertEq(usedCount, 0, "A count untouched on mismatch");
        _assertEq(usedWei, 0, "A wei untouched on mismatch");
    }

    function testUnauthorizedCDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(C);
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "C preview declines");
        _assertEq(reason, sponsor.REASON_UNAUTHORIZED(), "C reason unauthorized");
        _assertFalse(_willPayAs(C, ctx), "C willPay declines");
        _assertEq(sponsor.remainingBudgetWei(C), 0, "C has zero budget");
    }

    function testPayerDataSpoofIgnored() public {
        // C stuffs A's address into payerData: identity still comes from
        // msg.sender / ctx.sender, so C stays unauthorized...
        ISponsor.PaymentContext memory ctxC = _ctx(C);
        ctxC.payerData = abi.encode(A);
        _assertFalse(_willPayAs(C, ctxC), "payerData cannot lend A's quota to C");

        // ...and garbage payerData does not hurt a legitimate sender.
        ISponsor.PaymentContext memory ctxA = _ctx(A);
        ctxA.payerData = hex"deadbeef";
        _assertTrue(_willPayAs(A, ctxA), "payerData is ignored for A too");
    }

    // ---------------- malformed contexts ----------------

    function testWrongChainIdDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.chainId = 1;
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "wrong chain declines");
        _assertEq(reason, sponsor.REASON_MALFORMED_CONTEXT(), "wrong chain reason");
        _assertFalse(_willPayAs(A, ctx), "wrong chain willPay declines");
    }

    function testZeroCallsDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.calls = new ISponsor.Call[](0);
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "zero calls declines");
        _assertEq(reason, sponsor.REASON_MALFORMED_CONTEXT(), "zero calls reason");
        _assertFalse(_willPayAs(A, ctx), "zero calls willPay declines");
    }

    function testTwoCallsDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ISponsor.Call[] memory calls = new ISponsor.Call[](2);
        calls[0] = ctx.calls[0];
        calls[1] = ctx.calls[0];
        ctx.calls = calls;
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "two calls declines");
        _assertEq(reason, sponsor.REASON_MALFORMED_CONTEXT(), "two calls reason");
        _assertFalse(_willPayAs(A, ctx), "two calls willPay declines");
    }

    function testShortCalldataDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.calls[0].data = hex"aabb"; // < 4 bytes: no selector
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "short calldata declines");
        _assertEq(reason, sponsor.REASON_MALFORMED_CONTEXT(), "short calldata reason");
        _assertFalse(_willPayAs(A, ctx), "short calldata willPay declines");
    }

    // ---------------- allowlist and caps ----------------

    function testNonAllowlistedTargetDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.calls[0].to = OTHER_APP;
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "other target declines");
        _assertEq(reason, sponsor.REASON_NOT_ALLOWLISTED(), "other target reason");
        _assertFalse(_willPayAs(A, ctx), "other target willPay declines");
    }

    function testNonAllowlistedSelectorDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.calls[0].data = abi.encodeWithSignature("reset()");
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "other selector declines");
        _assertEq(reason, sponsor.REASON_NOT_ALLOWLISTED(), "other selector reason");
        _assertFalse(_willPayAs(A, ctx), "other selector willPay declines");
    }

    function testValueTooHighDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.calls[0].value = 1; // maxValue = 0: sponsor pays gas, never value
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "value declines");
        _assertEq(reason, sponsor.REASON_VALUE_TOO_HIGH(), "value reason");
        _assertFalse(_willPayAs(A, ctx), "value willPay declines");
    }

    function testGasCapExceededDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.gasLimit = uint64(GAS_CAP) + 1;
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "gas over cap declines");
        _assertEq(reason, sponsor.REASON_GAS_CAP_EXCEEDED(), "gas cap reason");
        _assertFalse(_willPayAs(A, ctx), "gas over cap willPay declines");

        ctx.gasLimit = uint64(GAS_CAP); // exactly at cap: allowed
        ctx.maxFeePerGas = 1 gwei; // keep reservation inside budget
        _assertTrue(_willPayAs(A, ctx), "gas exactly at cap approves");
    }

    function testFeeCapExceededDeclined() public {
        ISponsor.PaymentContext memory ctx = _ctx(A);
        ctx.maxFeePerGas = FEE_CAP + 1;
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "fee over cap declines");
        _assertEq(reason, sponsor.REASON_FEE_CAP_EXCEEDED(), "fee cap reason");
        _assertFalse(_willPayAs(A, ctx), "fee over cap willPay declines");

        ctx.maxFeePerGas = FEE_CAP; // exactly at cap: allowed
        ctx.gasLimit = 50_000; // 50k * 20 gwei = 0.001 ether, inside budget
        _assertTrue(_willPayAs(A, ctx), "fee exactly at cap approves");
    }

    // ---------------- quota boundaries ----------------

    function testExactWeiBudgetThenOver() public {
        // Budget exactly one reservation: first approves, second declines.
        sponsor.grantBudget(A, 20, DEFAULT_RESERVED);
        ISponsor.PaymentContext memory ctx = _ctx(A);
        _assertTrue(_willPayAs(A, ctx), "exact-budget call approves");
        _assertEq(sponsor.remainingBudgetWei(A), 0, "budget fully reserved");

        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "over-budget preview declines");
        _assertEq(reason, sponsor.REASON_QUOTA_EXHAUSTED(), "over-budget reason");
        _assertFalse(_willPayAs(A, ctx), "over-budget willPay declines");
    }

    function testCountLimitExactThenOver() public {
        sponsor.grantBudget(A, 1, 1 ether); // wei plentiful, count is the bind
        ISponsor.PaymentContext memory ctx = _ctx(A);
        _assertTrue(_willPayAs(A, ctx), "first call within count limit");
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "second call over count limit declines");
        _assertEq(reason, sponsor.REASON_QUOTA_EXHAUSTED(), "count limit reason");
        _assertFalse(_willPayAs(A, ctx), "count limit willPay declines");
    }

    function testPerSenderIsolation() public {
        // Exhaust A completely; B's quota must be untouched and usable.
        sponsor.grantBudget(A, 1, DEFAULT_RESERVED);
        _assertTrue(_willPayAs(A, _ctx(A)), "A spends its whole quota");
        _assertFalse(_willPayAs(A, _ctx(A)), "A now exhausted");

        _assertEq(sponsor.remainingBudgetWei(B), 0.01 ether, "B budget untouched");
        (, , uint64 bUsed, , ) = sponsor.accounts(B);
        _assertEq(bUsed, 0, "B count untouched");
        _assertTrue(_willPayAs(B, _ctx(B)), "B control still approves");
    }

    // ---------------- admin behaviour ----------------

    function testPausedDeclinesThenUnpauseApproves() public {
        sponsor.setPaused(true);
        ISponsor.PaymentContext memory ctx = _ctx(A);
        (bool ok, uint8 reason) = sponsor.checkPayment(ctx);
        _assertFalse(ok, "paused preview declines");
        _assertEq(reason, sponsor.REASON_PAUSED(), "paused reason");
        _assertFalse(_willPayAs(A, ctx), "paused willPay declines");

        sponsor.setPaused(false);
        _assertTrue(_willPayAs(A, ctx), "unpaused approves again");
    }

    function testResetUsageStartsNewEpoch() public {
        sponsor.grantBudget(A, 1, DEFAULT_RESERVED);
        _assertTrue(_willPayAs(A, _ctx(A)), "spend quota");
        _assertFalse(_willPayAs(A, _ctx(A)), "exhausted");
        sponsor.resetUsage(A);
        _assertEq(sponsor.remainingBudgetWei(A), DEFAULT_RESERVED, "budget restored");
        _assertTrue(_willPayAs(A, _ctx(A)), "approves in new epoch");
    }

    function testRevokeBudgetDeclines() public {
        _assertTrue(_willPayAs(B, _ctx(B)), "B approves before revoke");
        sponsor.revokeBudget(B);
        (bool ok, uint8 reason) = sponsor.checkPayment(_ctx(B));
        _assertFalse(ok, "revoked preview declines");
        _assertEq(reason, sponsor.REASON_UNAUTHORIZED(), "revoked reason");
        _assertFalse(_willPayAs(B, _ctx(B)), "revoked willPay declines");
    }

    function testOnlyOwnerAdmin() public {
        vm.startPrank(C);
        vm.expectRevert();
        sponsor.setPaused(true);
        vm.expectRevert();
        sponsor.grantBudget(C, 100, 1 ether);
        vm.expectRevert();
        sponsor.setAllowlist(OTHER_APP, bytes4(0x12345678), true);
        vm.expectRevert();
        sponsor.resetUsage(A);
        vm.stopPrank();
        // And C still has no quota after trying to grant itself some.
        _assertFalse(_willPayAs(C, _ctx(C)), "C cannot self-grant");
    }

    // ---------------- SponsorRegistry vault wrappers ----------------

    function testVaultCapStartsZeroThenSet() public {
        // The exact failure Code flagged: cap 0 = no 0x53 admission.
        _assertEq(registry.maxGasPriceOf(address(sponsor)), 0, "cap starts at 0");
        sponsor.setVaultMaxGasPrice(10 gwei);
        _assertEq(
            registry.maxGasPriceOf(address(sponsor)), 10 gwei, "cap set via wrapper"
        );
    }

    function testFundAndLockAndLockedBalance() public {
        vm.deal(address(this), 300 ether);
        sponsor.fundAndLock{value: 205 ether}();
        _assertEq(sponsor.lockedBalance(), 205 ether, "locked via fundAndLock");
        _assertEq(
            registry.lockedBalanceOf(address(sponsor)), 205 ether, "registry agrees"
        );
    }

    function testWithdrawFullBalanceThenClaimSweepsToOwner() public {
        vm.deal(address(this), 300 ether);
        sponsor.setVaultMaxGasPrice(10 gwei);
        sponsor.fundAndLock{value: 205 ether}();

        sponsor.withdraw();
        _assertEq(sponsor.lockedBalance(), 0, "vault emptied by withdraw");
        (uint256 pendingAmt, ) = registry.withdrawalOf(address(sponsor));
        _assertEq(pendingAmt, 205 ether, "full balance pending exit");

        uint256 ownerBefore = address(this).balance;
        sponsor.claim();
        _assertEq(
            address(this).balance, ownerBefore + 205 ether, "claim swept to owner"
        );
        _assertEq(address(sponsor).balance, 0, "nothing stranded in sponsor");
    }

    function testReceiveAcceptsPlainTransfer() public {
        vm.deal(address(this), 1 ether);
        (bool sent, ) = address(sponsor).call{value: 0.5 ether}("");
        _assertTrue(sent, "receive() accepts PROS");
        _assertEq(address(sponsor).balance, 0.5 ether, "balance held");
    }

    function testClaimSweepsStrayBalanceToo() public {
        vm.deal(address(this), 300 ether);
        sponsor.fundAndLock{value: 10 ether}();
        (bool sent, ) = address(sponsor).call{value: 1 ether}("");
        _assertTrue(sent, "stray transfer in");
        sponsor.withdraw();
        uint256 ownerBefore = address(this).balance;
        sponsor.claim();
        _assertEq(
            address(this).balance,
            ownerBefore + 11 ether,
            "claim sweeps exit + stray balance"
        );
    }

    function testVaultWrappersOnlyOwner() public {
        vm.deal(C, 10 ether);
        vm.startPrank(C);
        vm.expectRevert();
        sponsor.setVaultMaxGasPrice(1 gwei);
        vm.expectRevert();
        sponsor.fundAndLock{value: 1 ether}();
        vm.expectRevert();
        sponsor.withdraw();
        vm.expectRevert();
        sponsor.claim();
        vm.stopPrank();
        _assertEq(registry.maxGasPriceOf(address(sponsor)), 0, "cap untouched by C");
    }

    function testWithdrawWithNothingLockedReverts() public {
        vm.expectRevert();
        sponsor.withdraw();
    }

    function testClaimWithNothingPendingReverts() public {
        vm.expectRevert();
        sponsor.claim();
    }
}
