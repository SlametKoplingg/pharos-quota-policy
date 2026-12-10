// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor} from "../contracts/interfaces/ISponsor.sol";

/// @title Invariant tests — quota accounting under fuzzed willPay sequences
/// @notice A handler fuzzes sequences of willPay calls (random senders,
///         targets, selectors, gas amounts, voucher on/off, time warps) and
///         the test asserts the accounting invariants hold after every run.
///
/// Invariants proved:
///  (a) total approved gas never exceeds the global budget.
///  (b) per-sender daily usage never exceeds the daily quota.
///  (c) approved txs never exceed the per-tx cap.
///  (d) denied requests never change usage/budget state — checked
///      IN-HANDLER per call (usage + globalGasUsed + the voucher-nonce
///      bit are snapshotted before the call and asserted unchanged on
///      denial). Voucher nonces burn on APPROVAL only.
///  (e) sum of per-sender usage equals globalGasUsed.
///  (f) cooldown respected — checked IN-HANDLER per approval (no two
///      approvals for the same sender within the cooldown window).
///
/// SCOPE NOTES (read before extending):
///  - The handler caps the TOTAL time warp at 12h, so no per-sender
///    daily window ever resets during a fuzz run (the window is 24h).
///    This is what makes (e) meaningful: globalGasUsed is cumulative
///    while per-sender usage is per-window, so a window reset would
///    break the equality BY DESIGN. The daily-reset logic itself is
///    unit-tested (test_DailyQuotaResetsAfter24h).
///  - The circuit breaker is DISABLED (threshold 0) so it never pauses
///    the contract mid-run and starves the approval coverage. The
///    breaker is unit-tested separately (test_CircuitBreaker*).
///  - The fuzzer is restricted (targetSelector) to the handler's three
///    state-changing functions, so it never calls inherited Test
///    assertion helpers by accident.
contract InvariantsTest is Test {
    QuotaPolicy internal policy;
    DemoTarget internal targetA;
    DemoTarget internal targetB;
    InvariantHandler internal handler;

    uint256 internal constant SIGNER_KEY = 0xA11CE;

    function setUp() public {
        // The handler deploys + owns the policy (so its setVoucherRequired
        // fuzz function passes the onlyOwner check) and configures it.
        handler = new InvariantHandler(SIGNER_KEY);
        policy = handler.policyContract();
        targetA = handler.targetAContract();
        targetB = handler.targetBContract();

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = InvariantHandler.sponsoredCall.selector;
        selectors[1] = InvariantHandler.warpTime.selector;
        selectors[2] = InvariantHandler.setVoucherRequired.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// (a) Total approved gas never exceeds the global budget, and the
    /// on-chain counter matches the ghost total exactly.
    function invariant_GlobalBudget() public view {
        assertLe(handler.ghostTotalApproved(), policy.globalBudget(), "approved gas exceeded global budget");
        assertEq(policy.globalGasUsed(), handler.ghostTotalApproved(), "on-chain globalGasUsed != ghost total");
    }

    /// (b) Per-sender daily usage never exceeds the daily quota, and the
    /// on-chain per-sender counter matches the ghost exactly.
    function invariant_PerSenderQuota() public view {
        for (uint256 i = 0; i < handler.numSenders(); i++) {
            address s = handler.senderAt(i);
            assertLe(handler.ghostUsage(s), policy.dailyGasQuota(), "per-sender usage exceeded daily quota");
            (uint256 onChain, , ) = policy.usage(s);
            assertEq(onChain, handler.ghostUsage(s), "on-chain per-sender usage != ghost");
        }
    }

    /// (c) Approved txs never exceed the per-tx cap.
    function invariant_PerTxCap() public view {
        assertLe(handler.ghostMaxApproved(), policy.perTxGasCap(), "an approved tx exceeded the per-tx cap");
    }

    /// (e) Sum of per-sender usage equals globalGasUsed (and the ghost total).
    function invariant_UsageSumEqualsGlobal() public view {
        uint256 sum;
        for (uint256 i = 0; i < handler.numSenders(); i++) {
            sum += handler.ghostUsage(handler.senderAt(i));
        }
        assertEq(sum, policy.globalGasUsed(), "sum of per-sender usage != globalGasUsed");
        assertEq(sum, handler.ghostTotalApproved(), "sum of per-sender usage != ghost total");
    }
}

/// @notice Fuzz handler: drives willPay with random inputs and tracks
///         ghost accounting state. Invariants (d) and (f) are asserted
///         here per call (they need before/after snapshots); (a), (b),
///         (c) and (e) are asserted by the test contract after each run.
contract InvariantHandler is Test {
    QuotaPolicy internal policy;
    address internal targetA;
    address internal targetB;
    uint256 internal signerKey;

    address[] internal senders;
    mapping(address => uint256) internal _ghostUsage;
    uint256 internal _ghostTotalApproved;
    uint256 internal _ghostMaxApproved;
    uint256 internal _totalWarped;
    uint256 internal _nonceCounter;

    /// Total time warp cap: 12h < the 24h daily window, so no per-sender
    /// window ever resets mid-run (see the test header).
    uint256 internal constant MAX_TOTAL_WARP = 12 hours;
    uint256 internal constant MAX_WARP_PER_CALL = 30 minutes;

    constructor(uint256 _signerKey) {
        signerKey = _signerKey;
        // The handler deploys the policy, so it IS the owner (its
        // setVoucherRequired fuzz function passes onlyOwner).
        policy = new QuotaPolicy();
        targetA = address(new DemoTarget());
        targetB = address(new DemoTarget());
        // Config chosen for good fuzz coverage: daily quota 1M, per-tx
        // cap 300k, budget 10M (the contract defaults); max 10 tx per
        // sender per window (so the tx-count rule can bind but rarely
        // starves approvals); cooldown 60s; breaker OFF (see header).
        policy.setMaxTxPerWindow(10);
        policy.setBreakerThreshold(0);
        policy.setAllowlist(targetA, DemoTarget.submit.selector, true);
        policy.setAllowlist(targetB, DemoTarget.submit.selector, true);
        policy.setVoucherSigner(vm.addr(signerKey));
        vm.deal(address(policy), 10 ether);
        senders.push(address(0x1001));
        senders.push(address(0x1002));
        senders.push(address(0x1003));
        senders.push(address(0x1004));
        senders.push(address(0x1005));
        senders.push(address(0x1006));
        senders.push(address(0x1007));
        senders.push(address(0x1008));
    }

    // ---- views for the test contract ----
    function policyContract() external view returns (QuotaPolicy) {
        return policy;
    }

    function targetAContract() external view returns (DemoTarget) {
        return DemoTarget(targetA);
    }

    function targetBContract() external view returns (DemoTarget) {
        return DemoTarget(targetB);
    }

    // ---- ghost-state views (for the test contract's invariants) ----
    function numSenders() external view returns (uint256) {
        return senders.length;
    }

    function senderAt(uint256 i) external view returns (address) {
        return senders[i];
    }

    function ghostUsage(address s) external view returns (uint256) {
        return _ghostUsage[s];
    }

    function ghostTotalApproved() external view returns (uint256) {
        return _ghostTotalApproved;
    }

    function ghostMaxApproved() external view returns (uint256) {
        return _ghostMaxApproved;
    }

    // ---- fuzzable functions (restricted via targetSelector) ----

    /// Advance chain time by up to 30 minutes (total capped at 12h).
    function warpTime(uint256 secs) public {
        uint256 w = secs % MAX_WARP_PER_CALL;
        if (_totalWarped + w > MAX_TOTAL_WARP) {
            w = MAX_TOTAL_WARP > _totalWarped ? MAX_TOTAL_WARP - _totalWarped : 0;
        }
        if (w > 0) {
            vm.warp(block.timestamp + w);
            _totalWarped += w;
        }
    }

    /// Toggle the voucher requirement (the handler owns the policy).
    function setVoucherRequired(bool required) public {
        policy.setVoucherRequired(required);
    }

    /// One fuzzed willPay call: random sender / target / gas / warp /
    /// voucher. Asserts (d) and (f) around the call; updates ghost state
    /// on approval.
    function sponsoredCall(
        uint256 senderSeed,
        uint256 gasSeed,
        uint256 warpSeed,
        uint256 targetSeed,
        bool useVoucher
    ) public {
        // 1. Warp time (bounded; total capped so no daily window resets).
        warpTime(warpSeed);

        // 2. Pick sender / target / gas.
        address sender = senders[senderSeed % senders.length];
        address target;
        bytes4 sel;
        uint256 t = targetSeed % 10;
        if (t < 8) {
            target = targetA;
            sel = DemoTarget.submit.selector;
        } else if (t < 9) {
            target = targetB;
            sel = DemoTarget.submit.selector;
        } else {
            // Random (almost certainly NOT allowlisted) target+selector.
            target = address(uint160(targetSeed));
            sel = bytes4(uint32(targetSeed >> 128));
            if (target == address(0)) target = address(0xDEAD);
        }
        // gasLimit in [1, 400,000]: above the 300k per-tx cap a quarter
        // of the time (cap-denial coverage), below it otherwise.
        uint256 gasLimit = (gasSeed % 400_000) + 1;

        // 3. Build the PaymentContext (voucher or bare).
        ISponsor.PaymentContext memory ctx;
        uint256 nonce;
        if (useVoucher) {
            nonce = ++_nonceCounter;
            QuotaPolicy.Voucher memory v = QuotaPolicy.Voucher({
                sender: sender,
                target: target,
                selector: sel,
                maxGas: gasLimit,
                expiry: block.timestamp + 1 days,
                nonce: nonce
            });
            bytes32 digest = policy.voucherDigest(v);
            (uint8 vv, bytes32 r, bytes32 ss) = vm.sign(signerKey, digest);
            bytes memory sig = abi.encodePacked(r, ss, vv);
            ISponsor.Call[] memory calls = new ISponsor.Call[](1);
            calls[0] = ISponsor.Call({to: target, value: 0, data: abi.encodePacked(sel)});
            ctx = ISponsor.PaymentContext({
                chainId: block.chainid,
                sender: sender,
                nonce: 0,
                gasLimit: uint64(gasLimit),
                maxFeePerGas: 1 gwei,
                effectivePriorityFeePerGas: 0,
                calls: calls,
                payerData: abi.encode(v, sig)
            });
        } else {
            ISponsor.Call[] memory calls = new ISponsor.Call[](1);
            calls[0] = ISponsor.Call({to: target, value: 0, data: abi.encodePacked(sel)});
            ctx = ISponsor.PaymentContext({
                chainId: block.chainid,
                sender: sender,
                nonce: 0,
                gasLimit: uint64(gasLimit),
                maxFeePerGas: 1 gwei,
                effectivePriorityFeePerGas: 0,
                calls: calls,
                payerData: ""
            });
        }

        // 4. Snapshot state for invariant (d), and the on-chain last
        //    approval time for invariant (f). Also snapshot whether the
        //    voucher is actually required: when it is OFF, the policy
        //    ignores payerData entirely (no verification, no nonce burn),
        //    so the nonce assertions below must not fire.
        bool voucherWasRequired = policy.voucherRequired();
        (uint256 usageBefore, , ) = policy.usage(sender);
        uint256 globalBefore = policy.globalGasUsed();
        bool nonceUsedBefore = (useVoucher && voucherWasRequired) ? policy.usedVoucherNonces(nonce) : false;
        uint256 lastOnChain = policy.lastSponsoredAt(sender);

        // 5. Call willPay.
        (bool approved) = policy.willPay(ctx);

        if (approved) {
            // (f) Cooldown respected: this approval must be at least
            // `cooldownSeconds` after the sender's previous approval
            // (or it is the sender's first approval, lastOnChain == 0).
            if (lastOnChain != 0) {
                require(
                    block.timestamp >= lastOnChain + policy.cooldownSeconds(),
                    "invariant (f): two approvals within cooldown"
                );
            }
            // Update ghost state.
            _ghostUsage[sender] += gasLimit;
            _ghostTotalApproved += gasLimit;
            if (gasLimit > _ghostMaxApproved) _ghostMaxApproved = gasLimit;
            // The voucher nonce must now be burned (approval consumes
            // it) — but only when the voucher was actually required and
            // verified; with voucherRequired OFF the policy ignores
            // payerData and burns nothing.
            if (useVoucher && voucherWasRequired) {
                require(policy.usedVoucherNonces(nonce), "approved voucher nonce not burned");
            }
        } else {
            // (d) Denied: usage + budget + nonce must be unchanged.
            // (Voucher nonces burn on APPROVAL only — and only when the
            // voucher was required; with voucherRequired OFF the policy
            // ignores payerData entirely.)
            (uint256 usageAfter, , ) = policy.usage(sender);
            require(usageAfter == usageBefore, "invariant (d): denied call changed per-sender usage");
            require(policy.globalGasUsed() == globalBefore, "invariant (d): denied call changed globalGasUsed");
            if (useVoucher && voucherWasRequired) {
                require(
                    policy.usedVoucherNonces(nonce) == nonceUsedBefore,
                    "invariant (d): denied call burned the voucher nonce"
                );
            }
        }
    }
}
