// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor, ISponsorRegistry} from "../contracts/interfaces/ISponsor.sol";

/// @notice Minimal SponsorRegistry mock: records cap/lock/exit exactly
///         like the real registry's interface contract (full-balance
///         withdraw, claim after exit). Delay blocks are not modelled —
///         the wiring, not the registry's timing, is under test.
contract MockRegistry is ISponsorRegistry {
    mapping(address => uint256) public locked;
    mapping(address => uint256) public cap;
    mapping(address => uint256) public pendingExit;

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
        cap[msg.sender] = maxGasPrice;
    }

    function maxGasPriceOf(address sponsor) external view returns (uint256) {
        return cap[sponsor];
    }

    function withdraw(uint256 amount) external {
        require(amount == locked[msg.sender], "MockRegistry: full exit only");
        locked[msg.sender] = 0;
        pendingExit[msg.sender] = amount;
    }

    function claim() external {
        uint256 amount = pendingExit[msg.sender];
        require(amount > 0, "MockRegistry: nothing to claim");
        pendingExit[msg.sender] = 0;
        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        require(ok, "MockRegistry: claim transfer failed");
    }

    function withdrawalOf(address sponsor) external view returns (uint256 amount, uint256 readyBlock) {
        return (pendingExit[sponsor], 0);
    }

    function getWithdrawDelayBlocks() external pure returns (uint256) {
        return 256;
    }
}

/// @title Code-review fixes — sender binding, registry wiring, determinism
/// @notice One test group per critical issue from Code Cao's 11 Dec 2026
///         review of QuotaPolicy.sol.
contract CodeReviewFixesTest is Test {
    MockRegistry internal registry;
    QuotaPolicy internal policy;
    DemoTarget internal target;

    address internal alice = address(0xA11CE1);
    address internal attacker = address(0xBAD001);
    bytes4 internal sel;

    receive() external payable {}

    function setUp() public {
        registry = new MockRegistry();
        policy = new QuotaPolicy(address(registry));
        target = new DemoTarget();
        sel = DemoTarget.submit.selector;
        policy.setAllowlist(address(target), sel, true);
        policy.setVoucherRequired(false); // isolate the fixes from vouchers
        vm.deal(address(this), 100 ether);
        vm.deal(attacker, 10 ether);
    }

    function _bareCtx(address s, uint256 gas) internal view returns (ISponsor.PaymentContext memory) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: address(target), value: 0, data: abi.encodePacked(sel)});
        return ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: s,
            nonce: 0,
            gasLimit: uint64(gas),
            maxFeePerGas: 2 gwei,
            effectivePriorityFeePerGas: 0,
            calls: calls,
            payerData: ""
        });
    }

    // ---------- Fix 1: msg.sender == ctx.sender ----------

    function test_SenderMismatchDirectCallerDenied() public {
        ISponsor.PaymentContext memory ctx = _bareCtx(alice, 50_000);
        // Preview evaluates as if alice sent it: OK.
        (uint8 reason, ) = policy.previewWillPay(ctx);
        assertEq(reason, policy.REASON_OK());
        // Direct call from this contract (msg.sender != alice): denied,
        // nothing consumed.
        vm.expectEmit(true, true, true, true, address(policy));
        emit QuotaPolicy.SponsorshipDenied(
            alice, address(target), sel, 50_000, policy.REASON_SENDER_MISMATCH()
        );
        bool ok = policy.willPay(ctx);
        assertFalse(ok);
        (uint256 gasUsed, uint256 txCount, ) = policy.usage(alice);
        assertEq(gasUsed, 0);
        assertEq(txCount, 0);
        assertEq(policy.globalGasUsed(), 0);
        // Called as alice (the native frame): approved.
        vm.prank(alice);
        assertTrue(policy.willPay(ctx));
        (gasUsed, txCount, ) = policy.usage(alice);
        assertEq(gasUsed, 50_000);
        assertEq(txCount, 1);
    }

    function test_AttackerCannotDrainVictimQuota() public {
        policy.setBreakerThreshold(16 * 60_000); // 60k per breaker bucket
        // Attacker names alice as ctx.sender, repeatedly: every call is
        // denied at the binding check, alice's quota/breaker untouched.
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(attacker);
            assertFalse(policy.willPay(_bareCtx(alice, 50_000)));
        }
        (uint256 gasUsed, , ) = policy.usage(alice);
        assertEq(gasUsed, 0);
        assertEq(policy.breakerBucketSpend(alice), 0);
        assertEq(policy.globalGasUsed(), 0);
        // Alice herself can still be sponsored.
        vm.prank(alice);
        assertTrue(policy.willPay(_bareCtx(alice, 50_000)));
    }

    // ---------- Fix 2: SponsorRegistry wiring ----------

    function test_RegistryWiringCapLockExitClaim() public {
        assertEq(address(policy.registry()), address(registry));
        // Cap first (without it the cap stays 0 and locked PROS is stuck).
        policy.setVaultMaxGasPrice(2 gwei);
        assertEq(registry.maxGasPriceOf(address(policy)), 2 gwei);
        // Lock 45 PROS for this payer.
        policy.fundAndLock{value: 45 ether}();
        assertEq(policy.lockedBalance(), 45 ether);
        (uint256 lockedWei, uint256 capWei, uint256 pendingWei, ) = policy.vaultStatus();
        assertEq(lockedWei, 45 ether);
        assertEq(capWei, 2 gwei);
        assertEq(pendingWei, 0);
        // Full exit, then claim sweeps back to the owner.
        policy.requestVaultExit();
        assertEq(policy.lockedBalance(), 0);
        (, , pendingWei, ) = policy.vaultStatus();
        assertEq(pendingWei, 45 ether);
        uint256 ownerBefore = address(this).balance;
        policy.claimVaultExit();
        assertEq(address(this).balance, ownerBefore + 45 ether);
        (, , pendingWei, ) = policy.vaultStatus();
        assertEq(pendingWei, 0);
    }

    function test_RegistryWiringOwnerOnly() public {
        vm.startPrank(attacker);
        vm.expectRevert("QuotaPolicy: not owner");
        policy.setVaultMaxGasPrice(2 gwei);
        vm.expectRevert("QuotaPolicy: not owner");
        policy.fundAndLock{value: 1 ether}();
        vm.expectRevert("QuotaPolicy: not owner");
        policy.requestVaultExit();
        vm.expectRevert("QuotaPolicy: not owner");
        policy.claimVaultExit();
        vm.expectRevert("QuotaPolicy: not owner");
        policy.bumpEpoch();
        vm.stopPrank();
    }

    // ---------- Fix 3: determinism + bucketed accounting ----------

    function test_DeterministicAcrossTimeAndBlocks() public {
        vm.prank(alice);
        assertTrue(policy.willPay(_bareCtx(alice, 50_000)));
        // Warping time and rolling blocks changes NOTHING: same epoch,
        // same usage, same decision inputs.
        vm.warp(block.timestamp + 365 days);
        vm.roll(block.number + 1_000_000);
        assertEq(policy.currentEpoch(), 1);
        (uint256 gasUsed, uint256 txCount, uint256 epoch) = policy.usage(alice);
        assertEq(gasUsed, 50_000);
        assertEq(txCount, 1);
        assertEq(epoch, 1);
        vm.prank(alice);
        assertTrue(policy.willPay(_bareCtx(alice, 50_000)));
        (gasUsed, txCount, ) = policy.usage(alice);
        assertEq(gasUsed, 100_000);
        assertEq(txCount, 2);
        // Only the owner's epoch bump resets the window.
        policy.bumpEpoch();
        (gasUsed, txCount, epoch) = policy.usage(alice);
        assertEq(gasUsed, 0);
        assertEq(txCount, 0);
        assertEq(epoch, 0);
    }

    function test_BucketIsolationGlobalBudgetAndBreaker() public {
        // 100k per budget bucket and per breaker bucket.
        policy.setGlobalBudget(16 * 100_000);
        policy.setBreakerThreshold(16 * 100_000);
        address sameBucket = address(uint160(alice) + 16); // same bucket
        address otherBucket = address(uint160(alice) + 1); // next bucket
        assertEq(policy.bucketOf(alice), policy.bucketOf(sameBucket));
        assertTrue(policy.bucketOf(alice) != policy.bucketOf(otherBucket));

        vm.prank(alice);
        assertTrue(policy.willPay(_bareCtx(alice, 100_000))); // bucket full
        // Same bucket: denied (budget bucket exhausted).
        (uint8 reason, ) = policy.previewWillPay(_bareCtx(sameBucket, 1));
        assertEq(reason, policy.REASON_GLOBAL_BUDGET_EXHAUSTED());
        vm.prank(sameBucket);
        assertFalse(policy.willPay(_bareCtx(sameBucket, 1)));
        // Other bucket: unaffected — no shared hot slot serialises them.
        vm.prank(otherBucket);
        assertTrue(policy.willPay(_bareCtx(otherBucket, 100_000)));
        assertEq(policy.globalGasUsed(), 200_000);
        assertLe(policy.globalGasUsed(), policy.globalBudget());
    }
}
