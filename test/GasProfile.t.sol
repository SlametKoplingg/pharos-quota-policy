// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor} from "../contracts/interfaces/ISponsor.sol";

/// @title Gas profile — per-decision willPay gas measurement
/// @notice Measures willPay gas with gasleft() deltas, per decision path.
///
/// METHODOLOGY (honest): each test function runs in its OWN tx, and setUp
/// runs in a SEPARATE tx before it. setUp performs one warm-up approval for
/// the main sender, so every slot a steady-state approval touches is already
/// INITIALIZED (non-zero) but COLD-accessed in the test tx — exactly like a
/// real sponsored tx on a live chain (each sponsored tx is its own tx, so
/// EIP-2929 cold-access costs apply, but established slots are not
/// re-initialized). The "first approval" test uses a FRESH sender, so it
/// measures the cold-init cost (0 -> non-zero SSTOREs) a brand-new sender
/// pays once. Denial measurements may read ~1-3k LOW: the test's own setup
/// call in the same tx warms the one slot it touches (e.g. `paused` after
/// `pause()`); every other slot is cold, as live.
///
/// Numbers are Foundry test-env gas (solc 0.8.24, forge-std, optimizer
/// ON with 1000 runs in foundry.toml). Live costs will be similar — the same
/// cold-access rules apply per sponsored tx — but the exact figure depends
/// on live state (e.g. whether the voucher-nonce bitmap slot is already
/// initialized for the sender's nonce range). The Anvil fork test
/// (script/harness-fork-test.sh) measures the real live tx costs; see
/// GAS-REPORT.md §1 for the warm-vs-live honesty note.
///
/// Results are printed with console.log and asserted against the bounds in
/// GAS-REPORT.md (regression guard: if a later change makes willPay more
/// expensive than the documented bounds, these tests fail).
contract GasProfileTest is Test {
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
        policy.setCooldownEpochs(0); // isolated; cooldown has its own tests
        vm.deal(address(policy), 10 ether);
        // Warm-up approval (separate tx from the test): initializes the
        // main sender's usage slot, the breaker window, globalGasUsed and
        // the voucher-nonce bitmap slot, so measurements below are
        // steady-state, not first-init.
        vm.prank(sender);
        bool ok; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 50_000); vm.prank(sender); ok = policy.willPay(c); }
        assertTrue(ok, "setUp warm-up approval must succeed");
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

    /// @dev Measure the gas of ONE willPay call. The caller is the test
    ///      contract, so this includes the CALL opcode + calldata like a
    ///      real protocol call would (a real sponsored tx also pays the
    ///      protocol's call into willPay).
    function _measure(ISponsor.PaymentContext memory ctx) internal returns (uint256 used, bool ok) {
        vm.prank(ctx.sender); // native frame calls as the recovered sender
        uint256 g0 = gasleft();
        (ok) = policy.willPay(ctx);
        used = g0 - gasleft();
    }

    function _measurePreview(ISponsor.PaymentContext memory ctx) internal view returns (uint256 used) {
        uint256 g0 = gasleft();
        policy.previewWillPay(ctx);
        used = g0 - gasleft();
    }

    // ---------- approvals ----------

    function test_Gas_ApproveWarm() public {
        // Steady state: sender already has an active window (setUp approval).
        // Three consecutive approvals; each uses a fresh voucher nonce in the
        // already-initialized bitmap slot range.
        // Isolate the approval path from the other rules: setUp already used
        // 1 tx and 50_000 gas, so raise the tx-count window and daily quota.
        policy.setMaxTxPerWindow(100);
        policy.setDailyGasQuota(10_000_000);
        uint256 g1;
        uint256 g2;
        uint256 g3;
        bool ok;
        (g1, ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        (g2, ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        (g3, ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertTrue(ok);
        console.log("approve warm #1:", g1);
        console.log("approve warm #2:", g2);
        console.log("approve warm #3:", g3);
        // Regression bounds (see GAS-REPORT.md for the measured values).
        // Optimized warm approval is ~74.9k (optimizer, 10000 runs); the
        // bound leaves ~25% headroom (tightened §10 from 100,000).
        assertLt(g1, 94_000, "warm approval #1 over bound");
        assertLt(g2, 94_000, "warm approval #2 over bound");
        assertLt(g3, 94_000, "warm approval #3 over bound");
    }

    function test_Gas_ApproveFirstCold() public {
        // Brand-new sender: every per-sender slot initializes (0 -> non-zero).
        (uint256 g, bool ok) = _measure(_signedCtx(sender2, address(target), 50_000));
        assertTrue(ok);
        console.log("approve first (cold init):", g);
        assertLt(g, 115_000, "first approval over bound");
    }

    function test_Gas_ApproveVoucherDisabled() public {
        policy.setVoucherRequired(false);
        (uint256 g, bool ok) = _measure(_bareCtx(sender, address(target), 50_000));
        assertTrue(ok);
        console.log("approve voucher-disabled:", g);
        assertLt(g, 68_000, "voucher-disabled approval over bound");
    }

    function test_Gas_ApproveMinimalMode() public {
        // Cheapest possible configuration: no voucher, no cooldown
        // (already 0 in setUp), no breaker. This is the "minimal mode"
        // (see GAS-REPORT.md §8): a sponsor that turns every optional
        // check off pays this. It skips the voucher decode + ecrecover,
        // the breaker state load and the breaker write.
        policy.setVoucherRequired(false);
        policy.setBreakerThreshold(0);
        (uint256 g, bool ok) = _measure(_bareCtx(sender, address(target), 50_000));
        assertTrue(ok);
        console.log("approve minimal mode (no voucher/cooldown/breaker):", g);
        assertLt(g, 60_000, "minimal-mode approval over bound");
    }

    // ---------- denials (each in its own test = its own tx) ----------

    function test_Gas_DenyPaused() public {
        policy.pause();
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertFalse(ok);
        console.log("deny PAUSED:", g);
        assertLt(g, 48_000, "PAUSED denial over bound");
    }

    function test_Gas_DenyOutsideWindow() public {
        policy.setActiveWindow(2, 3); // epoch window; current epoch is 1
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertFalse(ok);
        console.log("deny OUTSIDE_ACTIVE_WINDOW:", g);
        assertLt(g, 48_000, "OUTSIDE_ACTIVE_WINDOW denial over bound");
    }

    function test_Gas_DenyNotAllowlisted() public {
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(otherTarget), 50_000));
        assertFalse(ok);
        console.log("deny TARGET_NOT_ALLOWLISTED:", g);
        assertLt(g, 51_000, "TARGET_NOT_ALLOWLISTED denial over bound");
    }

    function test_Gas_DenyVoucherInvalidSig() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, WRONG_KEY));
        (uint256 g, bool ok) = _measure(ctx);
        assertFalse(ok);
        console.log("deny VOUCHER_INVALID (bad sig):", g);
        assertLt(g, 71_000, "VOUCHER_INVALID denial over bound");
    }

    function test_Gas_DenyVoucherExpired() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, 0, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        (uint256 g, bool ok) = _measure(ctx);
        assertFalse(ok);
        console.log("deny VOUCHER_EXPIRED:", g);
        // Bound kept §10: measured 41,784, so 53,000 is ~27% headroom
        // (tightened §9 from 65,000 after the two-stage split cut the
        // §8 value 51,500 to 42,157).
        assertLt(g, 53_000, "VOUCHER_EXPIRED denial over bound");
    }

    function test_Gas_DenyVoucherReplayed() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        vm.prank(sender);
        (bool ok1) = policy.willPay(ctx);
        assertTrue(ok1);
        (uint256 g, bool ok2) = _measure(ctx); // same payerData again
        assertFalse(ok2);
        console.log("deny VOUCHER_REPLAYED:", g);
        assertLt(g, 57_000, "VOUCHER_REPLAYED denial over bound");
    }

    function test_Gas_DenyVoucherMalformed() public {
        ISponsor.PaymentContext memory ctx = _bareCtx(sender, address(target), 50_000);
        ctx.payerData = hex"deadbeef";
        (uint256 g, bool ok) = _measure(ctx);
        assertFalse(ok);
        console.log("deny VOUCHER_INVALID (malformed):", g);
        // Bound kept §10: measured 37,815, so 48,000 is ~27% headroom
        // (tightened §9 from 58,000 after the two-stage split cut the
        // §8 value 46,534 to 38,106).
        assertLt(g, 48_000, "malformed-voucher denial over bound");
    }

    function test_Gas_DenyPerTxCap() public {
        uint256 cap = policy.perTxGasCap();
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(target), cap + 1));
        assertFalse(ok);
        console.log("deny PER_TX_GAS_CAP_EXCEEDED:", g);
        assertLt(g, 51_000, "PER_TX_GAS_CAP denial over bound");
    }

    function test_Gas_DenyCooldown() public {
        policy.setCooldownEpochs(1);
        // setUp's warm-up approval was in epoch 1 — bump first, or the
        // FIRST approval here would be denied by the cooldown too.
        policy.bumpEpoch();
        bool ok1; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 10_000); vm.prank(sender); ok1 = policy.willPay(c); }
        assertTrue(ok1);
        (uint256 g, bool ok2) = _measure(_signedCtx(sender, address(target), 10_000));
        assertFalse(ok2);
        console.log("deny COOLDOWN_ACTIVE:", g);
        assertLt(g, 57_000, "COOLDOWN denial over bound");
    }

    function test_Gas_DenyDailyQuota() public {
        // Drain the sender to exactly 0, then measure the denial.
        // (setUp already used 50_000 of the 1_000_000 default quota;
        // maxTxPerWindow is 3 by default, so raise it for the drain.)
        policy.setMaxTxPerWindow(100);
        policy.setBreakerThreshold(0); // 300k approvals would trip the 500k breaker
        bool ok1; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 300_000); vm.prank(sender); ok1 = policy.willPay(c); }
        assertTrue(ok1);
        bool ok2; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 300_000); vm.prank(sender); ok2 = policy.willPay(c); }
        assertTrue(ok2);
        bool ok3; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 300_000); vm.prank(sender); ok3 = policy.willPay(c); }
        assertTrue(ok3);
        bool ok4; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 50_000); vm.prank(sender); ok4 = policy.willPay(c); }
        assertTrue(ok4);
        assertEq(policy.remainingDailyQuota(sender), 0);
        (uint256 g, bool ok5) = _measure(_signedCtx(sender, address(target), 1));
        assertFalse(ok5);
        console.log("deny DAILY_GAS_QUOTA_EXCEEDED:", g);
        assertLt(g, 57_000, "DAILY_QUOTA denial over bound");
    }

    function test_Gas_DenyTxCount() public {
        // setUp used 1 tx; maxTxPerWindow is 3 by default.
        bool ok1; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 10_000); vm.prank(sender); ok1 = policy.willPay(c); }
        assertTrue(ok1);
        bool ok2; { ISponsor.PaymentContext memory c = _signedCtx(sender, address(target), 10_000); vm.prank(sender); ok2 = policy.willPay(c); }
        assertTrue(ok2);
        (uint256 g, bool ok3) = _measure(_signedCtx(sender, address(target), 10_000));
        assertFalse(ok3);
        console.log("deny TX_COUNT_WINDOW_EXCEEDED:", g);
        assertLt(g, 57_000, "TX_COUNT denial over bound");
    }

    function test_Gas_DenyGlobalBudget() public {
        // setUp used 50_000; shrink the budget so the next 50_000 fails.
        policy.setGlobalBudget(16 * 60_000); // 60_000 per bucket
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(target), 50_000));
        assertFalse(ok);
        console.log("deny GLOBAL_BUDGET_EXHAUSTED:", g);
        assertLt(g, 60_000, "GLOBAL_BUDGET denial over bound");
    }

    function test_Gas_DenyCircuitBreaker() public {
        policy.setBreakerThreshold(16 * 100_000); // 100_000 per bucket
        // setUp used 50_000 in the breaker window; +60_000 would exceed 100_000.
        (uint256 g, bool ok) = _measure(_signedCtx(sender, address(target), 60_000));
        assertFalse(ok);
        console.log("deny CIRCUIT_BREAKER:", g);
        assertLt(g, 83_000, "CIRCUIT_BREAKER denial over bound");
    }

    // ---------- preflight (view — free off-chain, shown for completeness) ----------

    function test_Gas_PreviewApprove() public {
        uint256 g = _measurePreview(_signedCtx(sender, address(target), 50_000));
        console.log("preview approve:", g);
        assertLt(g, 42_000, "preview approve over bound");
    }

    function test_Gas_PreviewDeny() public {
        uint256 g = _measurePreview(_signedCtx(sender, address(otherTarget), 50_000));
        console.log("preview deny (not allowlisted):", g);
        assertLt(g, 17_000, "preview deny over bound"); // measured 16,112 after epoch/bucket redesign
    }

    function test_Gas_CheckVoucher() public {
        // Voucher-only preflight (GAS-REPORT.md §9): a relayer calls this
        // off-chain (eth_call, free) to drop bad vouchers before
        // submitting. Same two stages as willPay's voucher check, so it
        // costs roughly the voucher part of a willPay call (no quota
        // SLOADs, no event, no state writes).
        ISponsor.PaymentContext memory good = _signedCtx(sender, address(target), 50_000);
        uint256 g0 = gasleft();
        uint8 reason = policy.checkVoucher(good);
        uint256 gGood = g0 - gasleft();
        assertEq(reason, policy.REASON_OK());
        console.log("checkVoucher valid:", gGood);
        assertLt(gGood, 24_000, "checkVoucher valid over bound");
        QuotaPolicy.Voucher memory vBad =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory badSig =
            _ctxWithVoucher(sender, address(target), sel, 50_000, vBad, _sign(vBad, WRONG_KEY));
        uint256 g1 = gasleft();
        uint8 reasonBad = policy.checkVoucher(badSig);
        uint256 gBad = g1 - gasleft();
        assertEq(reasonBad, policy.REASON_VOUCHER_INVALID());
        console.log("checkVoucher bad sig:", gBad);
        assertLt(gBad, 24_000, "checkVoucher bad sig over bound");
    }
}
