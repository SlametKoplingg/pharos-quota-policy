// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuotaPolicy} from "../contracts/QuotaPolicy.sol";
import {DemoTarget} from "../contracts/DemoTarget.sol";
import {ISponsor} from "../contracts/interfaces/ISponsor.sol";

/// @title Round 10 tests — Claude's reorder + Yul stage 1 + config packing
/// @notice Verifies the §10 changes (see GAS-REPORT.md §10):
///         (1) stage 1 runs AFTER the per-tx cap, so a request that fails
///             BOTH the cap and the voucher reports the cap reason;
///         (2) dirty-high-bits payerData is denied (VOUCHER_INVALID),
///             never a revert — fail-closed, as in §9;
///         (3) a valid high-s signature is denied (VOUCHER_INVALID) while
///             ecrecover itself still accepts it — i.e. the pre-split (§8)
///             path would have APPROVED it. This is the explicit behaviour
///             change Claude flagged: low-s rejection was introduced in §9
///             and is KEPT (moved to stage 2) — the nonce is burned on
///             approval, so a malleated replay fails at the nonce anyway,
///             and our signer only ever issues low-s signatures;
///         (4) malformed-signature codes match the ecrecover-failure code
///             (VOUCHER_INVALID in all cases — same as the pre-split path,
///             where ecrecover returns address(0) for these inputs);
///         (5) config packing round-trips through the public getters, and
///             the narrowed setter maxima (uint32 for cap/quota/cooldown/
 ///            tx-count — see GAS-REPORT.md §10.1) are enforced.
contract Round10Test is Test {
    QuotaPolicy internal policy;
    DemoTarget internal target;
    DemoTarget internal otherTarget;

    uint256 internal constant SIGNER_KEY = 0xA11CE;
    uint256 internal constant WRONG_KEY = 0xBAD;
    address internal signer;
    address internal sender = address(0xBEEF);
    uint256 internal nonceCounter;

    bytes4 internal sel;

    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function setUp() public {
        signer = vm.addr(SIGNER_KEY);
        policy = new QuotaPolicy(address(0x6971878D08a820dCd2ac83a879752788aDE4F6C5));
        target = new DemoTarget();
        otherTarget = new DemoTarget();
        sel = DemoTarget.submit.selector;
        policy.setAllowlist(address(target), sel, true);
        policy.setVoucherSigner(signer);
        policy.setCooldownEpochs(0);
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

    function _ctxWithVoucher(address s, address t, bytes4 s_, uint256 gas, QuotaPolicy.Voucher memory v, bytes memory sig)
        internal view returns (ISponsor.PaymentContext memory)
    {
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

    function _signedCtx(address s, address t, uint256 gas) internal returns (ISponsor.PaymentContext memory) {
        QuotaPolicy.Voucher memory v =
            _voucher(s, t, sel, gas, policy.currentEpoch() + 1, ++nonceCounter);
        return _ctxWithVoucher(s, t, sel, gas, v, _sign(v, SIGNER_KEY));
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

    function _wp(ISponsor.PaymentContext memory ctx) internal returns (bool ok) {
        vm.prank(ctx.sender);
        return policy.willPay(ctx);
    }

    function _reason(ISponsor.PaymentContext memory ctx) internal view returns (uint8) {
        (uint8 reason, ) = policy.previewWillPay(ctx);
        return reason;
    }

    // ---------- (1) cap runs before stage 1 ----------

    function test_CapBeforeStage1_ExpiredVoucherReportsCap() public {
        // Expired voucher AND over the per-tx cap: the cap fires first now.
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 400_000, 0, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 300_001, v, _sign(v, SIGNER_KEY));
        assertEq(_reason(ctx), policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (bool ok) = _wp(ctx);
        assertFalse(ok);
    }

    function test_CapBeforeStage1_MalformedVoucherReportsCap() public {
        ISponsor.PaymentContext memory ctx = _bareCtx(sender, address(target), 300_001);
        ctx.payerData = hex"deadbeef";
        assertEq(_reason(ctx), policy.REASON_PER_TX_GAS_CAP_EXCEEDED());
        (bool ok) = _wp(ctx);
        assertFalse(ok);
    }

    function test_ExpiredUnderCapStillExpired() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, 0, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        assertEq(_reason(ctx), policy.REASON_VOUCHER_EXPIRED());
    }

    function test_MismatchUnderCapStillInvalid() public {
        // Voucher bound to otherTarget, ctx targets the allowlisted one.
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(otherTarget), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, SIGNER_KEY));
        assertEq(_reason(ctx), policy.REASON_VOUCHER_INVALID());
    }

    // ---------- (2) dirty high bits: denied, never a revert ----------

    function test_DirtySenderHighBitsDeniedNotRevert() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        bytes memory pd = ctx.payerData;
        pd[0] = 0xFF; // dirty the high bits of the sender word
        ctx.payerData = pd;
        // The digest truncates to uint160, so the signature is still
        // valid for the clean fields — but stage 1's raw-word comparison
        // must fail closed with INVALID, not revert and not approve.
        assertEq(_reason(ctx), policy.REASON_VOUCHER_INVALID());
        (bool ok) = _wp(ctx);
        assertFalse(ok);
    }

    function test_DirtySelectorLowBitsDeniedNotRevert() public {
        ISponsor.PaymentContext memory ctx = _signedCtx(sender, address(target), 50_000);
        bytes memory pd = ctx.payerData;
        pd[68] = 0xFF; // first byte AFTER the 4-byte selector (bytes 64..68)
        ctx.payerData = pd;
        assertEq(_reason(ctx), policy.REASON_VOUCHER_INVALID());
        (bool ok) = _wp(ctx);
        assertFalse(ok);
    }

    // ---------- (3) high-s: denied by the policy, accepted by ecrecover ----------

    function test_HighSValidSignatureDeniedButEcrecoverAccepts() public {
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        bytes32 digest = policy.voucherDigest(v);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, digest);
        // Malleate: s' = n - s, v' = v ^ 1. ecrecover accepts both forms
        // (same signer) — the pre-split (§8) path, which had no low-s
        // check, would have APPROVED this voucher.
        bytes32 sHigh = bytes32(SECP256K1_N - uint256(s));
        uint8 vHigh = vv == 27 ? 28 : 27;
        assertEq(ecrecover(digest, vHigh, r, sHigh), signer, "malleated sig must recover the signer");
        bytes memory sigHigh = abi.encodePacked(r, sHigh, vHigh);
        ISponsor.PaymentContext memory ctx =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, sigHigh);
        assertEq(_reason(ctx), policy.REASON_VOUCHER_INVALID(), "policy must reject high-s");
        (bool ok) = _wp(ctx);
        assertFalse(ok);
    }

    // ---------- (4) malformed-sig codes match the ecrecover-failure code ----------

    function test_MalformedSigCodesMatchEcrecoverFailure() public {
        // v = 29: no valid v. Must be VOUCHER_INVALID (same as a
        // wrong-key well-formed signature, which fails ecrecover).
        QuotaPolicy.Voucher memory v =
            _voucher(sender, address(target), sel, 50_000, policy.currentEpoch() + 1, ++nonceCounter);
        bytes32 digest = policy.voucherDigest(v);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, digest);
        ISponsor.PaymentContext memory badV =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, abi.encodePacked(r, s, uint8(29)));
        assertEq(_reason(badV), policy.REASON_VOUCHER_INVALID());
        // r = 0: ecrecover returns address(0). Same code.
        ISponsor.PaymentContext memory zeroR =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, abi.encodePacked(bytes32(0), s, vv));
        assertEq(_reason(zeroR), policy.REASON_VOUCHER_INVALID());
        // Wrong key, well-formed: ecrecover mismatch. Same code.
        ISponsor.PaymentContext memory wrongKey =
            _ctxWithVoucher(sender, address(target), sel, 50_000, v, _sign(v, WRONG_KEY));
        assertEq(_reason(wrongKey), policy.REASON_VOUCHER_INVALID());
    }

    // ---------- (5) config packing round-trip + narrowed maxima ----------

    function test_ConfigPackingRoundTrip() public {
        // Constructor defaults read back exactly.
        assertEq(policy.dailyGasQuota(), 1_000_000);
        assertEq(policy.perTxGasCap(), 300_000);
        assertEq(policy.globalBudget(), 160_000_000); // 10M per bucket x16
        assertEq(policy.maxTxPerWindow(), 3);
        assertEq(policy.cooldownEpochs(), 0); // constructor default: sub-epoch cooldown is not deterministic
        assertEq(policy.activeWindowStart(), 0);
        assertEq(policy.activeWindowEnd(), 0);
        assertFalse(policy.paused());
        // Set each field; neighbours must not move (no clobbering).
        policy.setDailyGasQuota(123_456);
        assertEq(policy.dailyGasQuota(), 123_456);
        assertEq(policy.perTxGasCap(), 300_000);
        assertEq(policy.maxTxPerWindow(), 3);
        policy.setPerTxGasCap(77_000);
        assertEq(policy.perTxGasCap(), 77_000);
        assertEq(policy.dailyGasQuota(), 123_456);
        policy.setMaxTxPerWindow(9);
        assertEq(policy.maxTxPerWindow(), 9);
        policy.setCooldownEpochs(7);
        assertEq(policy.cooldownEpochs(), 7);
        assertEq(policy.cooldownSeconds(), 7); // legacy alias, value is epochs
        assertEq(policy.maxTxPerWindow(), 9);
        policy.setActiveWindow(1_000, 2_000);
        assertEq(policy.activeWindowStart(), 1_000);
        assertEq(policy.activeWindowEnd(), 2_000);
        assertEq(policy.dailyGasQuota(), 123_456);
        policy.pause();
        assertTrue(policy.paused());
        assertEq(policy.dailyGasQuota(), 123_456);
        policy.unpause();
        assertFalse(policy.paused());
        assertEq(policy.activeWindowStart(), 1_000);
    }

    function test_ConfigMaximaNarrowedToUint32() public {
        // Documented narrowing (§10.1): cap/quota/cooldown/tx-count now
        // cap at 2^32-1 (~4.29B) instead of 2^128-1. No realistic quota
        // exceeds that (defaults are <= 10M); globalBudget stays uint96.
        policy.setDailyGasQuota(type(uint32).max);
        assertEq(policy.dailyGasQuota(), type(uint32).max);
        vm.expectRevert("QuotaPolicy: quota too large");
        policy.setDailyGasQuota(uint256(type(uint32).max) + 1);
        policy.setPerTxGasCap(type(uint32).max);
        vm.expectRevert("QuotaPolicy: cap too large");
        policy.setPerTxGasCap(uint256(type(uint32).max) + 1);
        policy.setCooldownSeconds(type(uint32).max);
        vm.expectRevert("QuotaPolicy: cooldown too large");
        policy.setCooldownSeconds(uint256(type(uint32).max) + 1);
        policy.setMaxTxPerWindow(type(uint32).max);
        vm.expectRevert("QuotaPolicy: maxTx too large");
        policy.setMaxTxPerWindow(uint256(type(uint32).max) + 1);
    }
}
