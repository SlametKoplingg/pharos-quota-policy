// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor} from "../contracts/interfaces/ISponsor.sol";

/// @title Strengthened proof scenarios — two-sided boundary tests + balance snapshots
/// @notice This file STRENGTHENS the 7 proof scenarios (it does not add new
///         ones). Principle per scenario: every boundary is tested two-sided
///         (just below passes, just above fails), balances are snapshotted
///         before/after, and the exact denial reason code is asserted.
///         The live Atlantic run executes the same 7 scenarios with the CLI
///         harness (`script/run-scenarios.mjs`); the harness mirrors these
///         assertions against real balances and tx receipts.
///
///         Foundry cannot simulate protocol-level gas billing (a pranked
///         caller's balance never decreases in the test env), so the
///         "sender pays 0 gas" / "payer is billed" balance assertions are
///         proven here at the POLICY level (usage accounting + events) and
///         proven against REAL balances by the CLI harness on a live chain.
///         Where a Foundry balance assertion would be vacuous it is marked
///         as such in a comment instead of asserted.
contract StrengthenedScenariosTest is Test {
    QuotaPolicy internal policy;
    DemoTarget internal target;
    DemoTarget internal otherTarget;

    uint256 internal constant SIGNER_KEY = 0xA11CE;
    address internal signer;
    address internal sender = address(0xBEEF);
    address internal sender2 = address(0xCAFE);
    uint256 internal nonceCounter;

    bytes4 internal sel;

    function setUp() public {
        signer = vm.addr(SIGNER_KEY);
        policy = new QuotaPolicy();
        target = new DemoTarget();
        otherTarget = new DemoTarget();
        sel = DemoTarget.submit.selector;
        policy.setAllowlist(address(target), sel, true);
        policy.setVoucherSigner(signer);
        policy.setCooldownSeconds(0); // isolated; cooldown has its own tests
        vm.deal(address(policy), 10 ether);
    }

    // ---------- helpers (same pattern as QuotaPolicy.t.sol) ----------

    function _voucher(address s, address t, bytes4 s_, uint256 maxGas, uint256 expiry, uint256 nonce)
        internal
        pure
        returns (QuotaPolicy.Voucher memory)
    {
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

    function _signedCtx(address s, address t, bytes4 s_, uint256 gas)
        internal
        returns (ISponsor.PaymentContext memory)
    {
        QuotaPolicy.Voucher memory v =
            _voucher(s, t, s_, gas, vm.getBlockTimestamp() + 1 days, ++nonceCounter);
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

    function _reason(ISponsor.PaymentContext memory ctx) internal view returns (uint8 reason, uint256 amount) {
        return policy.previewWillPay(ctx);
    }

    // =====================================================================
    // Scenario 1 — Control tx (Account B): same call via B self-paid vs
    // via A sponsored — same result, different payer.
    // =====================================================================

    function test_S1_ControlVsSponsored_SameResultDifferentPayer() public {
        vm.deal(sender, 1 ether);
        vm.deal(address(policy), 10 ether);

        // --- Control: direct call, no policy involvement at all. ---
        uint256 balBefore = sender.balance;
        vm.prank(sender);
        target.submit(5);
        assertEq(target.lastValue(), 5);
        assertEq(target.callCount(), 1);
        (uint256 g0, uint256 c0, ) = policy.usage(sender);
        assertEq(g0, 0, "control tx must not consume sponsorship quota");
        assertEq(c0, 0);
        assertEq(policy.globalGasUsed(), 0);
        // Foundry does not deduct gas from a pranked caller, so this balance
        // assertion is vacuous here — the REAL balance proof (B's balance
        // decreases by exactly gasUsed * gasPrice) is done by the CLI
        // harness on a live chain. Here we only assert the policy moved
        // no funds at all.
        assertEq(sender.balance, balBefore);

        // --- Sponsored: same args, through willPay. Same target result. ---
        vm.expectEmit(true, true, true, true, address(policy));
        emit QuotaPolicy.SponsorshipApproved(sender, address(target), sel, 50_000, 50_000 * 1 gwei);
        (bool ok) = policy.willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        (uint256 g1, uint256 c1, ) = policy.usage(sender);
        assertEq(g1, 50_000, "sponsored path records exactly the requested gas");
        assertEq(c1, 1);
        assertEq(policy.globalGasUsed(), 50_000);
        // The policy itself moves no ETH on approval either: billing happens
        // at protocol execution, not inside willPay.
        assertEq(sender.balance, balBefore, "willPay must not move sender funds");
        assertEq(address(policy).balance, 10 ether);

        // Same call again, direct: identical target result, policy untouched.
        vm.prank(sender);
        target.submit(5);
        assertEq(target.lastValue(), 5);
        assertEq(target.callCount(), 2);
        (uint256 g2, , ) = policy.usage(sender);
        assertEq(g2, 50_000, "direct calls never touch policy usage");
    }

    // =====================================================================
    // Scenario 2 — Gasless within quota: sender balance unchanged (0 gas
    // paid), sponsor balance decreases by the gas cost, SponsorshipApproved
    // emitted with the exact amount.
    // =====================================================================

    function test_S2_GaslessWithinQuota_BalancesAndEvent() public {
        vm.deal(sender, 10 ether);
        uint256 senderBefore = sender.balance;
        uint256 policyBefore = address(policy).balance;

        // Exact event: SponsorshipApproved(sender, target, selector, 50_000, 50_000 * 1 gwei).
        vm.expectEmit(true, true, true, true, address(policy));
        emit QuotaPolicy.SponsorshipApproved(sender, address(target), sel, 50_000, 50_000 * 1 gwei);
        (bool ok) = policy.willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);

        // Policy-level balances: willPay itself moves no ETH (billing is
        // protocol-level). The CLI harness asserts the REAL balances live:
        // sender delta == 0, sponsor delta == -(gasUsed * gasPrice).
        assertEq(sender.balance, senderBefore, "sender pays 0 gas in the sponsored flow");
        assertEq(address(policy).balance, policyBefore);

        // Quota accounting is exact, not approximate.
        assertEq(policy.remainingDailyQuota(sender), 950_000);
        assertEq(policy.remainingGlobalBudget(), 9_950_000);
        assertEq(policy.remainingTxCount(sender), 2);

        // Preflight agrees with the real decision (reviewers can pre-check).
        ISponsor.PaymentContext memory ctx2 = _signedCtx(sender, address(target), 50_000);
        (uint8 reason, uint256 previewAmount) = _reason(ctx2);
        assertEq(reason, policy.REASON_OK());
        assertEq(previewAmount, 50_000 * 1 gwei);
    }

    // =====================================================================
    // Scenario 3 — Over daily quota: bracket to EXACTLY 0, next tx denied
    // with the daily-quota reason; the SAME call from a fresh sender with
    // fresh quota SUCCEEDS (proves the denial was quota, not a broken
    // contract).
    // =====================================================================

    function test_S3_DailyQuotaBracketAndFreshSender() public {
        policy.setMaxTxPerWindow(10); // isolate the daily-quota rule
        policy.setBreakerThreshold(0); // 300k approvals would trip the 500k breaker
        // Drain to exactly 0: 300_000 + 300_000 + 300_000 + 99_999 + 1
        // == 1_000_000 == daily quota.
        (bool ok1) = policy.willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok1);
        assertEq(policy.remainingDailyQuota(sender), 700_000);
        (bool ok2) = policy.willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok2);
        assertEq(policy.remainingDailyQuota(sender), 400_000);
        (bool ok3) = policy.willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(ok3);
        assertEq(policy.remainingDailyQuota(sender), 100_000);
        (bool ok4) = policy.willPay(_signedCtx(sender, address(target), 99_999));
        assertTrue(ok4);
        assertEq(policy.remainingDailyQuota(sender), 1, "one gas unit of quota left");
        (bool ok5) = policy.willPay(_signedCtx(sender, address(target), 1));
        assertTrue(ok5, "the last gas unit of quota is still usable");
        assertEq(policy.remainingDailyQuota(sender), 0, "quota drained to exactly 0");

        // One more gas unit: denied, with the exact reason code.
        ISponsor.PaymentContext memory deniedCtx = _signedCtx(sender, address(target), 1);
        (uint8 reason, ) = _reason(deniedCtx);
        assertEq(reason, policy.REASON_DAILY_GAS_QUOTA_EXCEEDED());
        vm.expectEmit(true, true, true, true, address(policy));
        emit QuotaPolicy.SponsorshipDenied(
            sender, address(target), sel, 1, policy.REASON_DAILY_GAS_QUOTA_EXCEEDED()
        );
        (bool okDenied) = policy.willPay(deniedCtx);
        assertFalse(okDenied);
        (uint256 gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 1_000_000, "denial consumed nothing");

        // Fresh sender, same call: SUCCEEDS — the denial was quota, not a
        // broken contract or a bad target.
        (bool okFresh) = policy.willPay(_signedCtx(sender2, address(target), 1));
        assertTrue(okFresh, "fresh sender with fresh quota must succeed");
        (uint256 gFresh, , ) = policy.usage(sender2);
        assertEq(gFresh, 1);
        assertEq(policy.remainingDailyQuota(sender2), 999_999);
    }

    // =====================================================================
    // Scenario 4 — Over per-tx cap: bracket — just under approved, exactly
    // at the cap approved, just over denied with the cap reason code.
    // Also proves the policy responds to an admin cap change.
    // =====================================================================

    function test_S4_PerTxCapBracket() public {
        // Isolate the cap rule from every other rule.
        policy.setDailyGasQuota(10_000_000);
        policy.setGlobalBudget(10_000_000);
        policy.setMaxTxPerWindow(100);
        policy.setBreakerThreshold(0);

        (bool okUnder) = policy.willPay(_signedCtx(sender, address(target), 299_999));
        assertTrue(okUnder, "1 gas under the cap must pass");
        (bool okAt) = policy.willPay(_signedCtx(sender, address(target), 300_000));
        assertTrue(okAt, "exactly at the cap must pass");

        ISponsor.PaymentContext memory overCtx = _signedCtx(sender, address(target), 300_001);
        (uint8 reason, ) = _reason(overCtx);
        assertEq(reason, policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (bool okOver) = policy.willPay(overCtx);
        assertFalse(okOver, "1 gas over the cap must fail");
        (uint256 gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 599_999, "denial consumed nothing; approvals sum exactly");

        // Admin lowers the cap: the boundary moves with it.
        policy.setPerTxGasCap(200_000);
        (bool okNewAt) = policy.willPay(_signedCtx(sender, address(target), 200_000));
        assertTrue(okNewAt, "exactly at the NEW cap must pass");
        ISponsor.PaymentContext memory overNew = _signedCtx(sender, address(target), 200_001);
        (uint8 reasonNew, ) = _reason(overNew);
        assertEq(reasonNew, policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 799_999);
    }

    // =====================================================================
    // Scenario 5 — Allowlist, two directions: same target + different
    // selector denied, same selector + different target denied; then the
    // owner adds the target to the allowlist and the same tx SUCCEEDS
    // (and removing it denies again).
    // =====================================================================

    function test_S5_AllowlistTwoDirectionsAndAdminAdd() public {
        // Direction 1: allowlisted target, wrong selector.
        ISponsor.PaymentContext memory wrongSel =
            _signedCtx(sender, address(target), bytes4(0xdeadbeef), 50_000);
        (uint8 r1, ) = _reason(wrongSel);
        assertEq(r1, policy.REASON_TARGET_NOT_ALLOWLISTED());
        (bool ok1) = policy.willPay(wrongSel);
        assertFalse(ok1);

        // Direction 2: non-allowlisted target, correct selector.
        ISponsor.PaymentContext memory wrongTarget = _signedCtx(sender, address(otherTarget), 50_000);
        (uint8 r2, ) = _reason(wrongTarget);
        assertEq(r2, policy.REASON_TARGET_NOT_ALLOWLISTED());
        (bool ok2) = policy.willPay(wrongTarget);
        assertFalse(ok2);

        // Owner adds the other target: the SAME tx now succeeds.
        policy.setAllowlist(address(otherTarget), sel, true);
        assertTrue(policy.isAllowlisted(address(otherTarget), sel));
        (bool ok3) = policy.willPay(_signedCtx(sender, address(otherTarget), 50_000));
        assertTrue(ok3, "admin-added target must be sponsored");
        (uint256 gasUsed, , ) = policy.usage(sender);
        assertEq(gasUsed, 50_000, "only the approved tx consumed quota");

        // Owner removes the original target: it is denied again.
        policy.setAllowlist(address(target), sel, false);
        assertFalse(policy.isAllowlisted(address(target), sel));
        ISponsor.PaymentContext memory removed = _signedCtx(sender, address(target), 50_000);
        (uint8 r3, ) = _reason(removed);
        assertEq(r3, policy.REASON_TARGET_NOT_ALLOWLISTED());
    }

    // =====================================================================
    // Scenario 6 — App-level revert + the fee-rule PAIR (with scenario 3):
    // an approval followed by an app revert STILL consumes quota (the
    // Notion fee rule), while a willPay DENIAL consumes nothing.
    // =====================================================================

    function test_S6_AppRevertConsumesQuota_AndDenialConsumesNothing() public {
        // Baseline target state.
        target.submit(5);
        assertEq(target.lastValue(), 5);
        assertEq(target.callCount(), 1);

        // Simulate the protocol flow: willPay approves FIRST, then the app
        // call executes and reverts. Quota was already recorded.
        (bool ok) = policy.willPay(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        (uint256 gasBefore, uint256 txBefore, ) = policy.usage(sender);
        assertEq(gasBefore, 50_000);
        assertEq(txBefore, 1);
        assertEq(policy.globalGasUsed(), 50_000);

        vm.expectRevert(DemoTarget.ZeroNotAccepted.selector);
        target.submit(0); // application-level revert, exactly like the reference app
        // The revert changed nothing on the target...
        assertEq(target.lastValue(), 5);
        assertEq(target.callCount(), 1);
        // ...but the quota is STILL consumed (fee rule, side A).
        (uint256 gasAfter, uint256 txAfter, ) = policy.usage(sender);
        assertEq(gasAfter, 50_000, "app revert must NOT refund quota");
        assertEq(txAfter, 1);
        assertEq(policy.globalGasUsed(), 50_000);

        // Fee rule, side B (pair with scenario 3): a willPay DENIAL
        // consumes nothing at all.
        ISponsor.PaymentContext memory deniedCtx = _signedCtx(sender, address(target), 300_001);
        (uint8 reason, ) = _reason(deniedCtx);
        assertEq(reason, policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (bool okDenied) = policy.willPay(deniedCtx);
        assertFalse(okDenied);
        (uint256 gasFinal, uint256 txFinal, ) = policy.usage(sender);
        assertEq(gasFinal, 50_000, "denial consumed nothing");
        assertEq(txFinal, 1);
        assertEq(policy.globalGasUsed(), 50_000);
    }

    // =====================================================================
    // Scenario 7 — Concurrent-requests micro-pool, ENLARGED: 8 senders x
    // 4 rounds x 50_000 gas = 1,600,000 requested against a 500,000 pool.
    // Plus a heterogeneous variant (different gas per sender).
    // =====================================================================

    function test_S7_MicroPoolEnlarged() public {
        policy.setVoucherRequired(false);
        policy.setCooldownSeconds(0);
        policy.setBreakerThreshold(0);
        policy.setGlobalBudget(500_000); // total pool

        address[8] memory senders = [
            address(0xA001),
            address(0xA002),
            address(0xA003),
            address(0xA004),
            address(0xA005),
            address(0xA006),
            address(0xA007),
            address(0xA008)
        ];
        uint256 approved;
        for (uint256 r = 0; r < 4; r++) {
            for (uint256 i = 0; i < 8; i++) {
                (bool ok) = policy.willPay(_bareCtx(senders[i], address(target), 50_000));
                if (ok) approved++;
            }
        }
        // Round 1: 8 approvals (400_000). Round 2: 2 more (500_000 exactly).
        // Everything after is denied: the pool is exhausted, exactly.
        assertEq(approved, 10, "exactly 10 x 50_000 fit in a 500_000 pool");
        assertEq(policy.globalGasUsed(), 500_000);

        // Per-sender accounting: senders 1-2 got 2 txs, senders 3-8 got 1.
        uint256 total;
        uint256[8] memory expectedGas = [
            uint256(100_000),
            100_000,
            50_000,
            50_000,
            50_000,
            50_000,
            50_000,
            50_000
        ];
        uint256[8] memory expectedTx = [uint256(2), 2, 1, 1, 1, 1, 1, 1];
        for (uint256 i = 0; i < 8; i++) {
            (uint256 g, uint256 c, ) = policy.usage(senders[i]);
            assertEq(g, expectedGas[i]);
            assertEq(c, expectedTx[i]);
            total += g;
            // Flood invariant: no sender ever broke another rule.
            assertLe(g, policy.dailyGasQuota(), "per-sender daily quota never exceeded");
            assertLe(c, policy.maxTxPerWindow(), "per-sender tx-count window never exceeded");
        }
        // No double-counting, no leakage: per-sender sum == global spend.
        assertEq(total, policy.globalGasUsed());
        assertEq(total, 500_000);
        assertLe(policy.globalGasUsed(), policy.globalBudget(), "spend never exceeds the pool");

        // Pool exhausted: every further request is denied (budget reason).
        ISponsor.PaymentContext memory ctx = _bareCtx(senders[0], address(target), 50_000);
        (uint8 reason, ) = _reason(ctx);
        assertEq(reason, policy.REASON_GLOBAL_BUDGET_EXHAUSTED());
    }

    function test_S7_MicroPoolHeterogeneous() public {
        policy.setVoucherRequired(false);
        policy.setCooldownSeconds(0);
        policy.setBreakerThreshold(0);
        policy.setGlobalBudget(400_000); // total pool

        address[5] memory senders = [
            address(0xB001),
            address(0xB002),
            address(0xB003),
            address(0xB004),
            address(0xB005)
        ];
        uint256[5] memory reqGas = [uint256(30_000), 40_000, 50_000, 60_000, 70_000];
        uint256 approved;
        for (uint256 r = 0; r < 3; r++) {
            for (uint256 i = 0; i < 5; i++) {
                (bool ok) = policy.willPay(_bareCtx(senders[i], address(target), reqGas[i]));
                if (ok) approved++;
            }
        }
        // Round 1: all 5 (250_000). Round 2: first 3 (370_000). Round 3:
        // sender 1 fits exactly (400_000). Total: 9 approvals, pool exact.
        assertEq(approved, 9, "9 heterogeneous requests fit in a 400_000 pool");
        assertEq(policy.globalGasUsed(), 400_000);

        uint256 total;
        uint256[5] memory expectedGas = [uint256(90_000), 80_000, 100_000, 60_000, 70_000];
        uint256[5] memory expectedTx = [uint256(3), 2, 2, 1, 1];
        for (uint256 i = 0; i < 5; i++) {
            (uint256 g, uint256 c, ) = policy.usage(senders[i]);
            assertEq(g, expectedGas[i]);
            assertEq(c, expectedTx[i]);
            total += g;
            assertLe(g, policy.dailyGasQuota());
            assertLe(c, policy.maxTxPerWindow());
        }
        assertEq(total, policy.globalGasUsed());
        assertEq(total, 400_000);
    }
}
