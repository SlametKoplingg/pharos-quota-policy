// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor} from "../contracts/interfaces/ISponsor.sol";

/// @title QuotaPolicy tests — boundary rules + voucher + cooldown + breaker + views + micro-pool
/// @notice Test setup isolates one rule at a time:
///         - setUp disables cooldown (0) so the quota/budget/count tests are
///           not polluted by it; cooldown has its own dedicated tests.
///         - All requests carry a valid owner-signed EIP-712 voucher unless
///           a test explicitly targets the voucher rules (then it builds its
///           own voucher) or disables vouchers (micro-pool test).
contract QuotaPolicyTest is Test {
    QuotaPolicy internal policy;
    DemoTarget internal target;
    DemoTarget internal otherTarget;

    uint256 internal constant SIGNER_KEY = 0xA11CE;
    uint256 internal constant WRONG_KEY = 0xBAD;
    address internal signer;
    address internal sender = address(0xBEEF);
    address internal sender2 = address(0xCAFE);
    uint256 internal nonceCounter;

    bytes4 internal sel;

    function setUp() public {
        signer = vm.addr(SIGNER_KEY);
        policy = new QuotaPolicy(address(0x6971878D08a820dCd2ac83a879752788aDE4F6C5));
        target = new DemoTarget();
        otherTarget = new DemoTarget();
        sel = DemoTarget.submit.selector;
        policy.setAllowlist(address(target), sel, true);
        policy.setVoucherSigner(signer);
        policy.setCooldownEpochs(0); // isolated; see cooldown tests
        vm.deal(address(policy), 10 ether);
    }

    // ---------- helpers ----------

    function _voucher(
        address s,
        address t,
        bytes4 s_,
        uint256 maxGas,
        uint256 expiry,
        uint256 nonce
    ) internal pure returns (QuotaPolicy.Voucher memory) {
        return QuotaPolicy.Voucher({
            sender: s,
            target: t,
            selector: s_,
            maxGas: maxGas,
            expiry: expiry,
            nonce: nonce
        });
    }

    function _sign(QuotaPolicy.Voucher memory v, uint256 key) internal view returns (bytes memory) {
        bytes32 digest = policy.voucherDigest(v);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, vv);
    }

    function _ctxWithVoucher(
        address s,
        address t,
        bytes4 s_,
        uint256 gas,
        QuotaPolicy.Voucher memory v,
        bytes memory sig
    ) internal view returns (ISponsor.PaymentContext memory) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: t, value: 0, data: abi.encodePacked(s_)});
        return ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: s,
            nonce: 0,
            gasLimit: uint64(gas),
            maxFeePerGas: 1 gwei,
            effectivePriorityFeePerGas: 0,
            calls: calls,
            payerData: abi.encode(v, sig)
        });
    }

    /// @dev Standard request: valid voucher, signed by the authorized signer.
    function _signedCtx(address s, address t, bytes4 s_, uint256 gas)
        internal
        returns (ISponsor.PaymentContext memory)
    {
        QuotaPolicy.Voucher memory v =
            _voucher(s, t, s_, gas, policy.currentEpoch() + 1, ++nonceCounter);
        return _ctxWithVoucher(s, t, s_, gas, v, _sign(v, SIGNER_KEY));
    }

    function _signedCtx(address s, address t, uint256 gas)
        internal
        returns (ISponsor.PaymentContext memory)
    {
        return _signedCtx(s, t, sel, gas);
    }

    function _bareCtx(address s, address t, uint256 gas) internal view returns (ISponsor.PaymentContext memory) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: t, value: 0, data: abi.encodePacked(sel)});
        return ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: s,
            nonce: 0,
            gasLimit: uint64(gas),
            maxFeePerGas: 1 gwei,
            effectivePriorityFeePerGas: 0,
            calls: calls,
            payerData: ""
        });
    }

    function _willPay(ISponsor.PaymentContext memory ctx) internal returns (bool ok) {
        // Native frame calls willPay as the recovered sender (fix 1).
        vm.prank(ctx.sender);
        return policy.willPay(ctx);
    }

    function _reason(ISponsor.PaymentContext memory ctx) internal view returns (uint8 reason, uint256 amount) {
        return policy.previewWillPay(ctx);
    }

    // ---------- original boundary rules ----------

    function test_WithinQuotaApproved() public {
        vm.expectEmit(true, true, true, true, address(policy));
        emit QuotaPolicy.SponsorshipApproved(sender, address(target), sel, 50_000, 50_000 * 1 gwei);
        (bool ok) = _willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        (uint256 gasUsed, uint256 txCount, ) = policy.usage(sender);
        assertEq(gasUsed, 50_000);
        assertEq(txCount, 1);
        assertEq(policy.remainingDailyQuota(sender), 950_000);
        assertEq(policy.remainingGlobalBudget(), 159_950_000); // 160M total, bucketed
        assertEq(policy.remainingTxCount(sender), 2);
    }

    function test_AtPerTxCapApproved() public {
        (bool ok) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok); // exactly at the cap is allowed
    }

    function test_OverDailyQuotaDenied() public {
        policy.setMaxTxPerWindow(100); // isolate the daily-quota rule
        policy.setBreakerThreshold(0); // 300k approvals would trip the 500k breaker
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok1);
        (bool ok2) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok2);
        (bool ok3) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok3); // 900_000 used of the 1_000_000 daily quota
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 150_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_DAILY_GAS_QUOTA_EXCEEDED());
        (bool ok4) = _willPay(ctx);
        assertFalse(ok4);
        (uint256 gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 900_000); // denial consumed nothing
    }

    function test_OverPerTxCapDenied() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 300_001);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
        (uint256 gasUsed, uint256 txCount, ) = policy.usage(sender);
        assertEq(gasUsed, 0);
        assertEq(txCount, 0);
    }

    function test_NonAllowlistedTargetDenied() public {
        // Different contract, same selector.
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(otherTarget), 50_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_TARGET_NOT_ALLOWLISTED());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
        // Allowlisted contract, wrong selector.
        ISponsor.PaymentContext memory ctx2 = _signedCtx(sender, address(target), bytes4(0xdeadbeef), 50_000);
        (uint8 reason2, ) = _reason(ctx2);
        assertEq(reason2, policy.REASON_TARGET_NOT_ALLOWLISTED());
    }

    function test_GlobalBudgetExhaustedDenied() public {
        // Bucketed budget (fix 3): total 16 x 120_000 => 120_000 per bucket.
        policy.setGlobalBudget(16 * 120_000);
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 100_000));
        assertTrue(ok1);
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_GLOBAL_BUDGET_EXHAUSTED());
        (bool ok2) = _willPay(ctx);
        assertFalse(ok2);
        assertEq(policy.globalGasUsed(), 100_000);
    }

    function test_OverTxCountWindowDenied() public {
        for (uint256 i = 0; i < 3; i++) {
            (bool okEach) = _willPay(_signedCtx(sender, address(target), 10_000));
            assertTrue(okEach);
        }
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 10_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_TX_COUNT_WINDOW_EXCEEDED());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
    }

    function test_OutsideActiveWindowDenied() public {
        // Active window is an epoch range [start, end) (fix 3).
        policy.setActiveWindow(2, 3);
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_OUTSIDE_ACTIVE_WINDOW());
        policy.bumpEpoch(); // epoch 2: inside the window
        (bool ok) = _willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        policy.bumpEpoch(); // epoch 3: past the end
        ISponsor.PaymentContext memory ctx2 = _signedCtx(sender, address(target), 50_000);
        (uint8 reason2, ) = _reason(ctx2);
        assertEq(reason2, policy.REASON_OUTSIDE_ACTIVE_WINDOW());
    }

    function test_PausedDenied() public {
        policy.pause();
        assertTrue(policy.paused());
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_PAUSED());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
        policy.unpause();
        (bool ok2) = _willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok2);
    }

    function test_EpochQuotaResetsOnBump() public {
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok1);
        policy.bumpEpoch(); // owner bumps once per day
        (uint256 gasUsed, uint256 txCount, ) = policy.usage(sender);
        assertEq(gasUsed, 0);
        assertEq(txCount, 0);
        (bool ok2) = _willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok2); // fresh epoch, full quota again
    }

    function test_OnlyOwnerCanSetCaps() public {
        vm.prank(sender2);
        vm.expectRevert("QuotaPolicy: not owner");
        policy.setDailyGasQuota(1);
    }

    // ---------- DemoTarget ----------

    function test_DemoTargetAcceptsPositiveAndRevertsOnZero() public {
        target.submit(5);
        assertEq(target.lastValue(), 5);
        assertEq(target.callCount(), 1);
        vm.expectRevert(DemoTarget.ZeroNotAccepted.selector);
        target.submit(0);
    }

    // ---------- EIP-712 voucher ----------

    function test_VoucherValidMarksNonceUsed() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (bool ok) = _willPay(ctx);
        assertTrue(ok);
        assertTrue(policy.usedVoucherNonces(nonceCounter));
    }

    function test_VoucherInvalidSignature() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, WRONG_KEY));
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_VOUCHER_INVALID());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
    }

    function test_VoucherExpired() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, 0, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_VOUCHER_EXPIRED());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
    }

    function test_VoucherReplayed() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (bool ok1) = _willPay(ctx);
        assertTrue(ok1);
        (uint8 reason, ) = _reason(ctx); // same payerData again
        assertEq(reason, policy.REASON_VOUCHER_REPLAYED());
        (bool ok2) = _willPay(ctx);
        assertFalse(ok2);
    }

    function test_VoucherGasOverMax() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 40_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_VOUCHER_INVALID());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
    }

    function test_VoucherFieldMismatch() public {
        // Voucher is for otherTarget, ctx targets the allowlisted target.
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(otherTarget), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_VOUCHER_INVALID());
    }

    function test_VoucherNotRequired() public {
        policy.setVoucherRequired(false);
        (bool ok) = _willPay(_bareCtx(sender, address(target), 50_000));
        assertTrue(ok);
    }

    function test_MalformedPayerDataDeniedNotRevert() public {
        ISponsor.PaymentContext memory ctx = _bareCtx(sender, address(target), 50_000);
        ctx.payerData = hex"deadbeef";
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_VOUCHER_INVALID());
        (bool ok) = _willPay(ctx);
        assertFalse(ok);
    }

    // ---------- cooldown ----------

    function test_CooldownDeniedThenAllowed() public {
        // Cooldown is epoch-granular (fix 3): 1 epoch between approvals.
        policy.setCooldownEpochs(1);
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 10_000));
        assertTrue(ok1);
        assertEq(policy.cooldownRemaining(sender), 1);
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 10_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_COOLDOWN_ACTIVE());
        (bool ok2) = _willPay(ctx);
        assertFalse(ok2);
        policy.bumpEpoch();
        assertEq(policy.cooldownRemaining(sender), 0);
        (bool ok3) = _willPay(_signedCtx(sender, address(target), 10_000));
        assertTrue(ok3);
    }

    // ---------- circuit breaker ----------

    function test_BreakerBucketExhaustsAndIsolates() public {
        // Bucketed breaker (fix 3): total 16 x 100_000 => 100_000 per bucket.
        policy.setBreakerThreshold(16 * 100_000);
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 60_000));
        assertTrue(ok1);
        // This request would push the bucket window spend to 120_000 > 100_000.
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 60_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_CIRCUIT_BREAKER());
        vm.expectEmit(true, false, false, true, address(policy));
        emit QuotaPolicy.CircuitBreakerTripped(120_000, 100_000, 1);
        (bool ok2) = _willPay(ctx);
        assertFalse(ok2);
        // No auto-pause: denial writes roll back under the native frame,
        // so the bucket simply stays exhausted for its window. A sender
        // in a DIFFERENT bucket is unaffected (no global hot slot).
        assertFalse(policy.paused());
        assertTrue(policy.bucketOf(sender) != policy.bucketOf(sender2));
        (bool okOther) = _willPay(_signedCtx(sender2, address(target), 60_000));
        assertTrue(okOther);
        // Next epoch the bucket window rolls over and approvals resume.
        policy.bumpEpoch();
        (bool ok3) = _willPay(_signedCtx(sender, address(target), 60_000));
        assertTrue(ok3);
    }

    function test_BreakerDisabledWhenThresholdZero() public {
        policy.setBreakerThreshold(0);
        policy.setGlobalBudget(16 * 10_000_000); // 10M per bucket
        policy.setDailyGasQuota(10_000_000);
        policy.setMaxTxPerWindow(100);
        for (uint256 i = 0; i < 5; i++) {
            (bool ok) = _willPay(_signedCtx(sender, address(target), 150_000));
            assertTrue(ok);
        }
        assertFalse(policy.paused());
    }

    function test_BreakerWindowRollsOver() public {
        policy.setBreakerThreshold(16 * 100_000);
        (bool ok1) = _willPay(_signedCtx(sender, address(target), 60_000));
        assertTrue(ok1);
        policy.bumpEpoch(); // past the 1-epoch breaker window
        (bool ok2) = _willPay(_signedCtx(sender, address(target), 60_000));
        assertTrue(ok2); // fresh window, spend back to 60_000
        assertFalse(policy.paused());
    }

    // ---------- view functions ----------

    function test_ViewFunctions() public {
        policy.setCooldownEpochs(1);
        assertEq(policy.remainingDailyQuota(sender), 1_000_000);
        assertEq(policy.remainingGlobalBudget(), 160_000_000);
        assertEq(policy.remainingTxCount(sender), 3);
        assertEq(policy.cooldownRemaining(sender), 0);
        assertTrue(policy.isAllowlisted(address(target), sel));
        assertFalse(policy.isAllowlisted(address(otherTarget), sel));
        assertFalse(policy.paused());
        (bool ok) = _willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        assertEq(policy.remainingDailyQuota(sender), 950_000);
        assertEq(policy.remainingGlobalBudget(), 159_950_000); // 160M total, bucketed
        assertEq(policy.remainingTxCount(sender), 2);
        assertEq(policy.cooldownRemaining(sender), 1);
    }

    function test_PreviewMatchesWillPayAndDoesNotMutate() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        (uint8 reason, uint256 amount) = _reason(ctx);
        assertEq(reason, policy.REASON_OK());
        assertEq(amount, 50_000 * 1 gwei);
        (uint256 gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 0); // preview changed nothing
        (bool ok) = _willPay(ctx);
        assertTrue(ok);
        // Same voucher again: preview now says REPLAYED (nonce used).
        (uint8 reason2, ) = _reason(ctx);
        assertEq(reason2, policy.REASON_VOUCHER_REPLAYED());
    }

    function test_CheckVoucherMatchesPreviewForVoucherFailures() public {
        // Valid voucher: OK on both.
        ISponsor.PaymentContext memory good = _signedCtx(sender, address(target), 50_000);
        assertEq(policy.checkVoucher(good), policy.REASON_OK());
        // Bad signature (wrong key): INVALID on both.
        QuotaPolicy.Voucher memory vBad =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory badSig =
            _ctxWithVoucher(sender, address(target), sel, 50_000, vBad, _sign(vBad, WRONG_KEY));
        assertEq(policy.checkVoucher(badSig), policy.REASON_VOUCHER_INVALID());
        (uint8 reasonBad, ) = _reason(badSig);
        assertEq(reasonBad, policy.REASON_VOUCHER_INVALID());
        // Expired: EXPIRED on both.
        QuotaPolicy.Voucher memory vExp =
            _voucher(sender, address(target), sel, 50_000, 0, ++nonceCounter);
        ISponsor.PaymentContext memory expired =
            _ctxWithVoucher(sender, address(target), sel, 50_000, vExp, _sign(vExp, SIGNER_KEY));
        assertEq(policy.checkVoucher(expired), policy.REASON_VOUCHER_EXPIRED());
        // Malformed payerData: INVALID on both.
        ISponsor.PaymentContext memory malformed = _bareCtx(sender, address(target), 50_000);
        malformed.payerData = hex"deadbeef";
        assertEq(policy.checkVoucher(malformed), policy.REASON_VOUCHER_INVALID());
        // Replayed: consume the good voucher, then both say REPLAYED.
        (bool ok) = _willPay(good);
        assertTrue(ok);
        assertEq(policy.checkVoucher(good), policy.REASON_VOUCHER_REPLAYED());
        (uint8 reasonReplay, ) = _reason(good);
        assertEq(reasonReplay, policy.REASON_VOUCHER_REPLAYED());
        // Voucher not required: checkVoucher says OK even with no voucher.
        policy.setVoucherRequired(false);
        assertEq(policy.checkVoucher(_bareCtx(sender, address(target), 50_000)), policy.REASON_OK());
    }

    // ---------- scenario 7: concurrent-requests micro-pool ----------

    function test_ConcurrentMicroPoolAccounting() public {
        // Isolate pure accounting: no vouchers, no cooldown, breaker off.
        policy.setVoucherRequired(false);
        policy.setCooldownEpochs(0);
        policy.setBreakerThreshold(0);
        // Bucketed pool (fix 3): total 16 x 120_000 => 120_000 per bucket.
        // Senders 0xA001..0xA005 sit in distinct buckets 1..5.
        policy.setGlobalBudget(16 * 120_000);

        address[5] memory senders = [
            address(0xA001),
            address(0xA002),
            address(0xA003),
            address(0xA004),
            address(0xA005)
        ];
        uint256 approved;
        // Round-robin: 5 senders x 3 rounds x 60_000 gas. Each bucket
        // fits exactly 2 approvals (120_000), so round 3 is denied for
        // every sender: 10 approvals, 600_000 total.
        for (uint256 r = 0; r < 3; r++) {
            for (uint256 i = 0; i < 5; i++) {
                (bool ok) = _willPay(_bareCtx(senders[i], address(target), 60_000));
                if (ok) approved++;
            }
        }
        assertEq(approved, 10);
        assertEq(policy.globalGasUsed(), 600_000);

        uint256 total;
        for (uint256 i = 0; i < 5; i++) {
            (uint256 g, uint256 c, ) = policy.usage(senders[i]);
            assertEq(g, 120_000);
            assertEq(c, 2);
            assertEq(policy.bucketGasUsed(policy.bucketOf(senders[i])), 120_000);
            total += g;
        }
        // No double-counting, no leakage: per-sender sum == global spend.
        assertEq(total, policy.globalGasUsed());
        assertLe(policy.globalGasUsed(), policy.globalBudget());

        // Every bucket is exhausted: further requests denied (budget).
        ISponsor.PaymentContext memory ctx = _bareCtx(senders[0], address(target), 60_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_GLOBAL_BUDGET_EXHAUSTED());
    }

    // ---------- real-spec calls validation (REASON_CALLS_INVALID) ----------

    function _ctxWithCalls(ISponsor.Call[] memory calls, uint256 gas)
        internal
        view
        returns (ISponsor.PaymentContext memory)
    {
        return ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: sender,
            nonce: 0,
            gasLimit: uint64(gas),
            maxFeePerGas: 1 gwei,
            effectivePriorityFeePerGas: 0,
            calls: calls,
            payerData: ""
        });
    }

    function _oneCall(address t, bytes4 s_, uint256 value, bytes memory data)
        internal
        pure
        returns (ISponsor.Call[] memory calls)
    {
        calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: t, value: value, data: data});
    }

    function test_MultiCallDenied() public {
        ISponsor.Call[] memory calls = new ISponsor.Call[](2);
        calls[0] = ISponsor.Call({to: address(target), value: 0, data: abi.encodePacked(sel)});
        calls[1] = ISponsor.Call({to: address(target), value: 0, data: abi.encodePacked(sel)});
        (uint8 reason, ) = _reason(_ctxWithCalls(calls, 50_000));
        assertEq(reason, policy.REASON_CALLS_INVALID());
        (bool ok) = _willPay(_ctxWithCalls(calls, 50_000));
        assertFalse(ok);
    }

    function test_EmptyCallsDenied() public {
        ISponsor.Call[] memory calls = new ISponsor.Call[](0);
        (uint8 reason, ) = _reason(_ctxWithCalls(calls, 50_000));
        assertEq(reason, policy.REASON_CALLS_INVALID());
    }

    function test_ValueCarryingCallDenied() public {
        ISponsor.Call[] memory calls = _oneCall(address(target), sel, 1 wei, abi.encodePacked(sel));
        (uint8 reason, ) = _reason(_ctxWithCalls(calls, 50_000));
        assertEq(reason, policy.REASON_CALLS_INVALID());
    }

    function test_ShortCalldataDenied() public {
        ISponsor.Call[] memory calls = _oneCall(address(target), sel, 0, hex"1234");
        (uint8 reason, ) = _reason(_ctxWithCalls(calls, 50_000));
        assertEq(reason, policy.REASON_CALLS_INVALID());
    }
}
