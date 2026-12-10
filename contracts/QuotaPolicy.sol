// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISponsor} from "./interfaces/ISponsor.sol";

/// @title QuotaPolicy — layered-quota willPay policy contract
/// @notice Implements the REAL Pharos Atlantic `ISponsor` interface
///         (official starter kit, commit efd46fd): `willPay(PaymentContext)`
///         returns a single `bool` (selector 0x1e0cf379); `PaymentContext`
///         is the 8-field struct with a `Call[] calls` array (each call:
///         to / value / data). The pre-2026-12-09 placeholder interface
///         (flat target/selector/value fields, `(bool, uint256)` return)
///         is retired — see SPEC-ALIGNMENT.md.
///
/// Layered rules enforced by `willPay`, in check order (CHEAPEST FIRST —
/// see GAS-REPORT.md §8, §9 and §10: every denial exits before the
/// expensive voucher signature check, so a request that fails a quota rule
/// never pays for ecrecover. When a request violates SEVERAL rules at once,
/// the reported reason is the FIRST violated rule in this order;
/// single-fault requests — the ones the proof scenarios use — are
/// unaffected):
///  1. Paused (manual pause or tripped circuit breaker)
///  2. Outside the optional active window
///  3. Malformed calls: not exactly one call, non-zero native value, or
///     call data shorter than 4 bytes (REASON_CALLS_INVALID) — the real
///     `PaymentContext` carries a `Call[]`; the policy sponsors single,
///     zero-value calls only, like the starter template.
///  4. Target + function selector not on the allowlist
///  5. Per-tx gas cap exceeded (§10: the cap moved BEFORE stage 1 — it
///     is cheap and has no voucher dependency, so a request that fails
///     the cap never pays for stage 1, and a request that fails BOTH
///     the cap and the voucher reports the cap)
///  6. EIP-712 voucher, STAGE 1 (when voucherRequired): payerData shape,
///     field binding (sender/target/selector/maxGas), expiry. One Yul
///     block, read straight from calldata — no storage, no ecrecover —
///     so a bad voucher denies before any quota SLOAD (see GAS-REPORT.md
///     §9 and §10).
///  7. Per-sender cooldown still active
///  8. Per-sender daily gas quota exceeded
///  9. Per-sender tx-count window exceeded
///  10. Global sponsor budget exhausted
///  11. EIP-712 voucher, STAGE 2 (when voucherRequired): nonce replay
///      (bitmap SLOAD) + signature well-formedness + ecrecover.
/// 12. Circuit breaker: spend in the rolling window would exceed threshold
///     (checked only when the breaker is armed — threshold > 0; a
///     disabled breaker costs no SLOAD and no SSTORE)
///
/// Every decision emits `SponsorshipApproved` or `SponsorshipDenied` with a
/// reason code, so quota protection is provable from on-chain logs.
/// Denied requests NEVER consume quota (per the Notion fee rules).
///
/// @dev VOUCHER DESIGN (ours, placeholder): the sponsor (owner) signs an
///      EIP-712 `Voucher` off-chain; the user carries it in `payerData` as
///      `abi.encode(voucher, signature)`. The voucher binds sender, target,
///      selector, maxGas, expiry and a nonce (replay protection via a
///      256-nonce bitmap, see `usedVoucherNonces`). This layout is OUR
///      design — `payerData` is part of the unverified interface, so align
///      it with the real spec when it arrives. Set `voucherRequired = false`
///      if the real spec has no voucher support (policy then enforces quotas
///      alone).
///
/// @dev GAS (see GAS-REPORT.md, §8 for the minimization round): willPay
///      is called once per sponsored tx and the sponsor pays for it, so
///      it is optimized for the steady state: no reentrancy guard on
///      willPay (it makes NO external calls — the guard is kept on
///      `withdraw`, which does call the owner); no external self-calls
///      (voucher decode and the cooldown check are inlined); the EIP-712
///      domain separator is an immutable; per-sender usage, breaker
///      state and config values are packed into single slots (config in
///      3 slots; see the layout comment below); voucher nonces live in
///      a 256-per-slot bitmap. Storage loaded for the decision is passed
///      to the recorder instead of being re-read. Checks run cheapest
///      first (quota rules before the voucher); a disabled breaker costs
///      no SLOAD and no SSTORE; the voucher header is read from calldata,
///      not memory; the decision carries only the voucher nonce.
///      Measured floor (live, full features): ~70.7k steady-state,
///      ~104.7k first approval — see GAS-REPORT.md §8.3. The voucher
///      check is split in two (GAS-REPORT.md §9): stage 1 (payerData
///      shape, field binding, expiry — read straight from calldata,
///      no storage, no ecrecover) runs BEFORE the quota checks, stage 2
///      (nonce replay + ecrecover) runs AFTER them — so cheap voucher
///      failures deny before any quota SLOAD, while quota denials never
///      pay for ecrecover.
contract QuotaPolicy is ISponsor {
    // ---- Denial reason codes ----
    uint8 public constant REASON_OK = 0;
    uint8 public constant REASON_PAUSED = 1;
    uint8 public constant REASON_DAILY_GAS_QUOTA_EXCEEDED = 2;
    uint8 public constant REASON_PER_TX_GAS_CAP_EXCEEDED = 3;
    uint8 public constant REASON_TARGET_NOT_ALLOWLISTED = 4;
    uint8 public constant REASON_GLOBAL_BUDGET_EXHAUSTED = 5;
    uint8 public constant REASON_TX_COUNT_WINDOW_EXCEEDED = 6;
    uint8 public constant REASON_OUTSIDE_ACTIVE_WINDOW = 7;
    uint8 public constant REASON_VOUCHER_INVALID = 8;
    uint8 public constant REASON_VOUCHER_EXPIRED = 9;
    uint8 public constant REASON_VOUCHER_REPLAYED = 10;
    uint8 public constant REASON_COOLDOWN_ACTIVE = 11;
    uint8 public constant REASON_CIRCUIT_BREAKER = 12;
    uint8 public constant REASON_CALLS_INVALID = 13;

    uint256 public constant WINDOW = 1 days;

    // ---- EIP-712 voucher ----
    // Type: Voucher(address sender,address target,bytes4 selector,
    //              uint256 maxGas,uint256 expiry,uint256 nonce)
    bytes32 public constant VOUCHER_TYPEHASH =
        keccak256("Voucher(address sender,address target,bytes4 selector,uint256 maxGas,uint256 expiry,uint256 nonce)");
    bytes32 public constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    string public constant EIP712_NAME = "QuotaPolicy";
    string public constant EIP712_VERSION = "1";

    /// @dev secp256k1 curve order n and n/2 (EIP-2 low-s bound), for the
    ///      stage-2 signature well-formedness checks (Claude review, see
    ///      GAS-REPORT.md §9 and §10): v must be 27/28, r and s non-zero,
    ///      r < n, s <= n/2. A well-formed signature from the wrong key
    ///      still passes these and fails ecrecover in stage 2 (same
    ///      reason code); these only catch junk signatures cheaply,
    ///      right before ecrecover. NOTE: rejecting high-s closes the
    ///      ecrecover malleability hole in the sense that a malleated
    ///      signature is denied outright — but the check is not
    ///      load-bearing: the voucher nonce is burned on approval, so a
    ///      malleated replay fails at the nonce anyway (see §10.2 and
    ///      test_HighSValidSignatureDeniedButEcrecoverAccepts).
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 internal constant SECP256K1_N_DIV_2 =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    /// @dev `domainSeparator()` used to recompute it (2 string hashes + 2
    ///      keccak256) on EVERY voucher verification. It only depends on
    ///      values fixed at deployment, so it is an immutable now.
    bytes32 public immutable DOMAIN_SEPARATOR;

    struct Voucher {
        address sender;
        address target;
        bytes4 selector;
        uint256 maxGas;
        uint256 expiry;
        uint256 nonce;
    }

    /// @dev Per-sender usage, packed into ONE storage slot (256 bits):
    ///      gasUsed (128) + txCount (32) + windowStart (48) +
    ///      lastSponsoredAt (48). All four change together on every
    ///      approval, so one SSTORE covers them (previously 4 slots).
    ///      Bounds are generous: 2^128 gas/day, 2^32 txs/day, timestamps
    ///      to year ~8925. The setters cap the config so these bounds can
    ///      never be exceeded (dailyGasQuota <= 2^128-1, maxTxPerWindow
    ///      <= 2^32-1), so the downcasts in `_recordUsage` cannot truncate.
    struct Usage {
        uint128 gasUsed;
        uint32 txCount;
        uint48 windowStart;
        uint48 lastSponsoredAt;
    }

    /// @dev Circuit-breaker state, packed into ONE slot (192 bits):
    ///      spend (128) + windowStart (64).
    struct BreakerState {
        uint128 spend;
        uint64 windowStart;
    }

    /// @dev Everything `_checkAll` needs, loaded ONCE and handed to
    ///      `_recordUsage` so the recorder never re-reads storage.
    ///      NOTE: only the voucher NONCE is carried, not the whole
    ///      `Voucher` struct — `_recordUsage` needs nothing else from
    ///      the voucher (the bitmap burn), and carrying 6 words of
    ///      struct in memory costs gas on every approval.
    struct Decision {
        uint8 reason;
        address target; // target of the single sponsored call (best-effort)
        bytes4 selector; // selector of the single sponsored call (best-effort)
        uint256 voucherNonce; // nonce of the verified voucher (0 if none)
        bool hasVoucher;
        Usage usage; // raw stored per-sender usage
        bool usageExpired; // true if the stored window is over
        BreakerState breaker; // raw stored breaker state
        bool breakerExpired; // true if the breaker window is over
        bool breakerEnabled; // true iff breakerThreshold > 0
    }

    address public owner;
    address public voucherSigner;

    // ---- Config — see GAS-REPORT.md §8 and §10 for the layout.
    //      Every slot willPay reads on the approval path is listed here;
    //      the packing exists ONLY to cut cold SLOADs (2,100 gas each).
    //      `_config` packs the seven values the decision path reads
    //      BEFORE the global-budget check into ONE word (232 bits), so
    //      the paused/window/cap/cooldown/daily/tx-count checks all read
    //      a single cold slot (loaded once in `_checkAll`):
    //        bits   0..7 : paused (uint8; only bit 0 is ever set)
    //        bits  8..55 : activeWindowStart (uint48; 0/0 = always active)
    //        bits 56..103: activeWindowEnd (uint48)
    //        bits 104..135: perTxGasCap (uint32)
    //        bits 136..167: cooldownSeconds (uint32)
    //        bits 168..199: dailyGasQuota (uint32)
    //        bits 200..231: maxTxPerWindow (uint32)
    //        bits 232     : voucherRequired (1 bit)
    //        bits 233..255: reserved (0)
    //      NOTE (§10.2): voucherRequired lives in THIS word on purpose.
    //      In §9 it shared slot C with `paused`, so the `if
    //      (voucherRequired)` read in `_checkAll` was warm (the paused
    //      check had just loaded the slot). Packing it into a separate
    //      slot made every voucher path pay a second cold SLOAD (+2,100)
    //      — measured §10-first-cut: quota denials +~2,400 over model,
    //      while cap/paused/window/allowlist (which deny BEFORE the
    //      voucher check) matched the model exactly. Bit 232 fixes it.
    //      Narrower types are safe: no realistic quota/cap/cooldown/
    //      tx-count exceeds 2^32 (~4.29B gas / txs / seconds); the
    //      setters enforce the new maxima (see §10.1 — this narrowing is
    //      a disclosed config-range change, not a rule change: the
    //      defaults are <= 10M and the demo caps <= 1M). The explicit
    //      getters below return the ORIGINAL types (uint128 for quota/
    //      cap, uint32, uint48, bool), so the ABI is unchanged and every
    //      existing caller (tests, Deploy script, harness) works as-is.
    //      globalBudget/globalGasUsed stay public uint96 (one slot:
    //      96+96); breakerWindow/breakerThreshold stay public (one
    //      slot: 48+96). globalGasUsed lives with
    //      globalBudget so the first approval of a deployment does NOT
    //      pay a 0 -> non-zero SSTORE for it — the slot is already
    //      non-zero from the config.
    uint256 private _config;

    // Bit shifts into `_config` (see the layout above).
    uint256 internal constant CFG_PAUSED_SHIFT = 0;
    uint256 internal constant CFG_WINDOW_START_SHIFT = 8;
    uint256 internal constant CFG_WINDOW_END_SHIFT = 56;
    uint256 internal constant CFG_PER_TX_CAP_SHIFT = 104;
    uint256 internal constant CFG_COOLDOWN_SHIFT = 136;
    uint256 internal constant CFG_DAILY_QUOTA_SHIFT = 168;
    uint256 internal constant CFG_MAX_TX_SHIFT = 200;
    uint256 internal constant CFG_VOUCHER_REQUIRED_BIT = 1 << 232;

    uint96 public globalBudget;
    uint96 public globalGasUsed;
    uint48 public breakerWindow; // seconds, e.g. 1 hours
    uint96 public breakerThreshold; // gas; 0 = breaker disabled

    // ---- Explicit config getters (ABI-identical to the old public
    //      state variables they replace) ----
    function dailyGasQuota() external view returns (uint128) {
        return uint128(uint32(_config >> CFG_DAILY_QUOTA_SHIFT));
    }

    function perTxGasCap() external view returns (uint128) {
        return uint128(uint32(_config >> CFG_PER_TX_CAP_SHIFT));
    }

    function maxTxPerWindow() external view returns (uint32) {
        return uint32(_config >> CFG_MAX_TX_SHIFT);
    }

    function cooldownSeconds() external view returns (uint32) {
        return uint32(_config >> CFG_COOLDOWN_SHIFT);
    }

    function activeWindowStart() external view returns (uint48) {
        return uint48(_config >> CFG_WINDOW_START_SHIFT);
    }

    function activeWindowEnd() external view returns (uint48) {
        return uint48(_config >> CFG_WINDOW_END_SHIFT);
    }

    function paused() external view returns (bool) {
        return (_config & 1) != 0;
    }

    function voucherRequired() external view returns (bool) {
        return (_config & CFG_VOUCHER_REQUIRED_BIT) != 0;
    }

    BreakerState internal _breaker;

    mapping(address => mapping(bytes4 => bool)) public allowlist;
    mapping(address => Usage) private _usage;
    /// @dev Voucher-nonce bitmap: 256 nonces per slot. A plain
    ///      `mapping(uint256 => bool)` pays a fresh 20,000-gas SSTORE for
    ///      EVERY voucher (each nonce is a new slot). Sequential nonces
    ///      (the harness uses ++nonce) fill one bitmap slot for 256
    ///      vouchers: the first costs 20,000, the next 255 cost 5,000.
    mapping(uint256 => uint256) private _voucherNonceBitmap;

    event SponsorshipApproved(
        address indexed sender,
        address indexed target,
        bytes4 indexed selector,
        uint256 gasRequested,
        uint256 amount
    );
    event SponsorshipDenied(
        address indexed sender,
        address indexed target,
        bytes4 indexed selector,
        uint256 gasRequested,
        uint8 reason
    );
    event CircuitBreakerTripped(uint256 spendInWindow, uint256 threshold, uint256 windowSeconds);
    event ConfigUpdated(string indexed what, uint256 value);
    event AllowlistUpdated(address indexed target, bytes4 indexed selector, bool allowed);
    event VoucherSignerUpdated(address indexed signer);
    event VoucherRequiredUpdated(bool required);
    event Funded(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event Paused(address indexed by);
    event Unpaused(address indexed by);

    bool private _locked;

    modifier nonReentrant() {
        require(!_locked, "QuotaPolicy: reentrant call");
        _locked = true;
        _;
        _locked = false;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "QuotaPolicy: not owner");
        _;
    }

    constructor() {
        owner = msg.sender;
        voucherSigner = msg.sender;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH,
                keccak256(bytes(EIP712_NAME)),
                keccak256(bytes(EIP712_VERSION)),
                block.chainid,
                address(this)
            )
        );
        // Defaults (see GAS-REPORT.md for the reasoning): the per-tx cap
        // must comfortably exceed willPay's own cost + a typical target
        // call; the daily quota must allow several txs a day; the global
        // budget must cover the whole round. The DEMO deploy overrides
        // these with much lower values so the proof run stays frugal.
        // Packed into `_config` (see the layout above): window 0/0,
        // paused 0, perTxGasCap 300_000, cooldownSeconds 60,
        // dailyGasQuota 1_000_000, maxTxPerWindow 3, voucherRequired 1.
        _config = CFG_VOUCHER_REQUIRED_BIT | (uint256(3) << CFG_MAX_TX_SHIFT)
            | (uint256(1_000_000) << CFG_DAILY_QUOTA_SHIFT) | (uint256(60) << CFG_COOLDOWN_SHIFT)
            | (uint256(300_000) << CFG_PER_TX_CAP_SHIFT);
        globalBudget = 10_000_000;
        breakerWindow = 1 hours;
        breakerThreshold = 500_000;
        _breaker.windowStart = uint64(block.timestamp);
    }

    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    // ============ EIP-712 helpers ============

    function domainSeparator() public view returns (bytes32) {
        return DOMAIN_SEPARATOR;
    }

    function voucherDigest(Voucher memory v) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(VOUCHER_TYPEHASH, v.sender, v.target, v.selector, v.maxGas, v.expiry, v.nonce)
        );
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
    }

    /// @notice Decode a payerData voucher payload: abi.encode(Voucher, bytes).
    /// @dev Kept as an external helper for reviewers/tools. `willPay` uses
    ///      the internal `_tryDecodeVoucher` instead (no external call).
    ///      Reverts on malformed input, exactly like before.
    function decodeVoucher(bytes calldata data) external pure returns (Voucher memory v, bytes memory sig) {
        (bool ok, Voucher memory decoded, bytes memory decodedSig) = _tryDecodeVoucher(data);
        require(ok, "QuotaPolicy: malformed voucher");
        return (decoded, decodedSig);
    }

    /// @notice Is voucher `nonce` already used?
    function usedVoucherNonces(uint256 nonce) public view returns (bool) {
        return (_voucherNonceBitmap[nonce >> 8] >> (nonce & 0xff)) & 1 == 1;
    }

    // ============ willPay (real ISponsor, selector 0x1e0cf379) ============

    /// @dev NO reentrancy guard here on purpose: willPay makes NO external
    ///      calls (voucher decode and the cooldown check are inlined, the
    ///      rest is storage + events), so there is no reentrancy vector.
    ///      The guard would cost ~20k gas per call for nothing. It is kept
    ///      on `withdraw`, which DOES call the owner.
    function willPay(PaymentContext calldata ctx) external override returns (bool) {
        Decision memory d = _checkAll(ctx);
        if (d.reason != REASON_OK) {
            if (d.reason == REASON_CIRCUIT_BREAKER) {
                _tripBreaker(ctx, d);
            }
            emit SponsorshipDenied(ctx.sender, d.target, d.selector, ctx.gasLimit, d.reason);
            return false;
        }
        _recordUsage(ctx, d);
        // Upfront worst-case sponsorship value in wei (the protocol
        // settles the actual gasUsed * effectiveGasPrice at block end;
        // see the starter-kit pinned rules in SPEC-ALIGNMENT.md).
        uint256 amount = ctx.gasLimit * ctx.maxFeePerGas;
        emit SponsorshipApproved(ctx.sender, d.target, d.selector, ctx.gasLimit, amount);
        return true;
    }

    /// @notice Read-only preflight: what `willPay` would decide, without
    ///         changing any state. Reviewers / a guard CLI can call this
    ///         before submitting a sponsored tx.
    function previewWillPay(PaymentContext calldata ctx) external view returns (uint8 reason, uint256 amount) {
        Decision memory d = _checkAll(ctx);
        amount = d.reason == REASON_OK ? ctx.gasLimit * ctx.maxFeePerGas : 0;
        return (d.reason, amount);
    }

    /// @notice Voucher-only preflight (Claude review): runs the SAME
    ///         voucher verification stages `willPay` uses (`_voucherPrecheck`
    ///         + `_verifyVoucherSig`) and returns the voucher-specific
    ///         reason (OK / INVALID / EXPIRED / REPLAYED). A relayer can
    ///         call this off-chain (eth_call, free) and drop bad vouchers
    ///         before submitting a sponsored tx. It checks ONLY the
    ///         voucher — for the full decision (quotas + breaker) use
    ///         `previewWillPay`. On-chain `willPay` stays authoritative
    ///         (it re-runs the same checks; this view changes no state,
    ///         so a voucher it approves can still be replayed/consumed
    ///         before the real tx lands).
    function checkVoucher(PaymentContext calldata ctx) external view returns (uint8 reason) {
        if ((_config & CFG_VOUCHER_REQUIRED_BIT) == 0) return REASON_OK;
        if (ctx.calls.length != 1 || ctx.calls[0].data.length < 4) return REASON_CALLS_INVALID;
        address target = ctx.calls[0].to;
        bytes4 selector = bytes4(ctx.calls[0].data[:4]);
        (uint8 r, uint256 nonce, ) = _voucherPrecheck(ctx, target, selector);
        if (r != REASON_OK) return r;
        return _verifyVoucherSig(ctx, nonce);
    }

    // ============ On-chain quota views ============

    /// @notice Current-window usage for `sender` (gasUsed, txCount, windowStart).
    /// @dev Returns (0, 0, 0) when the stored window is over — the values a
    ///      reviewer actually wants. (Previously this was the raw stored
    ///      struct, which could show a stale expired window.)
    function usage(address sender) external view returns (uint256 gasUsed, uint256 txCount, uint256 windowStart) {
        (Usage memory u, bool expired) = _loadUsage(sender);
        if (expired) return (0, 0, 0);
        return (u.gasUsed, u.txCount, u.windowStart);
    }

    /// @notice Last time `sender` was sponsored (0 = never).
    function lastSponsoredAt(address sender) external view returns (uint256) {
        return _usage[sender].lastSponsoredAt;
    }

    /// @notice Gas quota left for `sender` in the current 24h window.
    function remainingDailyQuota(address sender) external view returns (uint256) {
        (uint256 gasUsed, ) = _currentUsage(sender);
        uint256 quota = uint32(_config >> CFG_DAILY_QUOTA_SHIFT);
        return gasUsed >= quota ? 0 : quota - gasUsed;
    }

    /// @notice Global sponsor budget left (gas units).
    function remainingGlobalBudget() external view returns (uint256) {
        return globalGasUsed >= globalBudget ? 0 : uint256(globalBudget - globalGasUsed);
    }

    /// @notice Sponsored txs left for `sender` in the current window.
    function remainingTxCount(address sender) external view returns (uint256) {
        (, uint256 txCount) = _currentUsage(sender);
        uint256 maxTx = uint32(_config >> CFG_MAX_TX_SHIFT);
        return txCount >= maxTx ? 0 : maxTx - txCount;
    }

    /// @notice Seconds until `sender` may be sponsored again (0 = ready now).
    function cooldownRemaining(address sender) external view returns (uint256) {
        return _cooldownRemaining(sender);
    }

    /// @notice Is (target, selector) on the sponsorship allowlist?
    function isAllowlisted(address target, bytes4 selector) external view returns (bool) {
        return allowlist[target][selector];
    }

    // ============ Internal checks ============

    function _loadUsage(address sender) internal view returns (Usage memory u, bool expired) {
        u = _usage[sender];
        expired = (u.windowStart == 0 || block.timestamp >= uint256(u.windowStart) + WINDOW);
    }

    function _currentUsage(address sender) internal view returns (uint256 gasUsed, uint256 txCount) {
        (Usage memory u, bool expired) = _loadUsage(sender);
        if (expired) return (0, 0);
        return (u.gasUsed, u.txCount);
    }

    /// @dev Cooldown from an already-loaded last-sponsorship time.
    ///      Shared by the public view (which loads the slot) and
    ///      `_checkAll` (which already loaded the usage struct, so the
    ///      slot is not re-read for the cooldown check).
    function _cooldownRemainingFrom(uint48 last, uint32 cooldown) internal view returns (uint256) {
        if (cooldown == 0 || last == 0) return 0;
        uint256 readyAt = uint256(last) + cooldown;
        return block.timestamp >= readyAt ? 0 : readyAt - block.timestamp;
    }

    /// @dev Internal cooldown check (was `this.cooldownRemaining(...)` —
    ///      an external self-call costing a full CALL frame per check).
    function _cooldownRemaining(address sender) internal view returns (uint256) {
        return _cooldownRemainingFrom(_usage[sender].lastSponsoredAt, uint32(_config >> CFG_COOLDOWN_SHIFT));
    }

    /// @dev Check order is CHEAPEST-FIRST (see the header comment and
    ///      GAS-REPORT.md §8, §9 and §10). The voucher check is split in
    ///      two: stage 1 (payerData shape, field binding, expiry — one
    ///      Yul block, pure calldata reads, no storage, no ecrecover)
    ///      runs right after the PER-TX CAP (§10: the cap is cheap and
    ///      has no voucher dependency, so a request that fails the cap
    ///      never pays for stage 1 — and a request that fails BOTH the
    ///      cap and the voucher reports the cap, as the cap was the
    ///      first violated rule); stage 2 (nonce replay + signature
    ///      well-formedness + ecrecover) runs AFTER the quota checks, so
    ///      a request that fails a quota rule never pays for ecrecover.
    ///      The packed `_config` word is loaded ONCE here and every
    ///      config value is unpacked lazily from it — the paused/window/
    ///      cap/cooldown/daily/tx-count checks all read that one cold
    ///      slot, never a second config slot. The sender's usage slot
    ///      is loaded ONCE and reused by the cooldown, quota and
    ///      tx-count checks. The breaker state is loaded ONLY when the
    ///      breaker is armed.
    function _checkAll(PaymentContext calldata ctx) internal view returns (Decision memory d) {
        // Best-effort target/selector extraction for the decision events
        // (no revert on empty/short calls — the strict check below denies
        // those with REASON_CALLS_INVALID).
        if (ctx.calls.length == 1 && ctx.calls[0].data.length >= 4) {
            d.target = ctx.calls[0].to;
            d.selector = bytes4(ctx.calls[0].data[:4]);
        }
        uint256 cfg = _config;
        if ((cfg & 1) != 0) {
            d.reason = REASON_PAUSED;
            return d;
        }
        uint48 winStart = uint48(cfg >> CFG_WINDOW_START_SHIFT);
        uint48 winEnd = uint48(cfg >> CFG_WINDOW_END_SHIFT);
        if (!(winStart == 0 && winEnd == 0) && !(block.timestamp >= winStart && block.timestamp < winEnd)) {
            d.reason = REASON_OUTSIDE_ACTIVE_WINDOW;
            return d;
        }
        // Strict calls validation: exactly one call, zero native value,
        // at least 4 bytes of calldata (the selector). Multi-call and
        // value-carrying requests are denied, like the starter template.
        if (ctx.calls.length != 1) {
            d.reason = REASON_CALLS_INVALID;
            return d;
        }
        if (ctx.calls[0].value != 0 || ctx.calls[0].data.length < 4) {
            d.reason = REASON_CALLS_INVALID;
            return d;
        }
        if (!allowlist[d.target][d.selector]) {
            d.reason = REASON_TARGET_NOT_ALLOWLISTED;
            return d;
        }
        if (ctx.gasLimit > uint32(cfg >> CFG_PER_TX_CAP_SHIFT)) {
            d.reason = REASON_PER_TX_GAS_CAP_EXCEEDED;
            return d;
        }
        // Voucher flag is bit 232 of the already-loaded `cfg` word —
        // no second SLOAD (see the layout comment above).
        bool voucherReq = (cfg & CFG_VOUCHER_REQUIRED_BIT) != 0;
        if (voucherReq) {
            (d.reason, d.voucherNonce, d.hasVoucher) = _voucherPrecheck(ctx, d.target, d.selector);
            if (d.reason != REASON_OK) return d;
        }
        // Load the sender's usage ONCE: the cooldown, daily-quota and
        // tx-count checks all read it. The cooldown uses the RAW
        // lastSponsoredAt (not window-adjusted): if the daily window
        // expired, the last sponsorship is >= 24h old, so any realistic
        // cooldown has passed — except a cooldown longer than the window,
        // which the raw value still enforces correctly.
        (d.usage, d.usageExpired) = _loadUsage(ctx.sender);
        if (_cooldownRemainingFrom(d.usage.lastSponsoredAt, uint32(cfg >> CFG_COOLDOWN_SHIFT)) > 0) {
            d.reason = REASON_COOLDOWN_ACTIVE;
            return d;
        }
        uint256 gasUsed = d.usageExpired ? 0 : d.usage.gasUsed;
        uint256 txCount = d.usageExpired ? 0 : d.usage.txCount;
        if (gasUsed + ctx.gasLimit > uint32(cfg >> CFG_DAILY_QUOTA_SHIFT)) {
            d.reason = REASON_DAILY_GAS_QUOTA_EXCEEDED;
            return d;
        }
        if (txCount + 1 > uint32(cfg >> CFG_MAX_TX_SHIFT)) {
            d.reason = REASON_TX_COUNT_WINDOW_EXCEEDED;
            return d;
        }
        if (globalGasUsed + ctx.gasLimit > globalBudget) {
            d.reason = REASON_GLOBAL_BUDGET_EXHAUSTED;
            return d;
        }
        if (voucherReq && d.hasVoucher) {
            d.reason = _verifyVoucherSig(ctx, d.voucherNonce);
            if (d.reason != REASON_OK) return d;
        }
        d.breakerEnabled = breakerThreshold > 0;
        if (d.breakerEnabled) {
            (d.breaker, d.breakerExpired) = _loadBreaker();
            uint256 breakerSpend = d.breakerExpired ? 0 : d.breaker.spend;
            if (breakerSpend + ctx.gasLimit > breakerThreshold) {
                d.reason = REASON_CIRCUIT_BREAKER;
                return d;
            }
        }
        d.reason = REASON_OK;
        return d;
    }

    /// @dev STAGE 1 of the voucher check (GAS-REPORT.md §9 and §10):
    ///      the cheap checks — payerData shape, field binding, expiry.
    ///      ONE Yul block OR-accumulates three flags from the calldata
    ///      words (fixed layout — see `_tryDecodeVoucher`): sender at
    ///      +0, target at +32, selector at +64 (left-aligned), maxGas at
    ///      +96, expiry at +128, nonce at +160, sig header at +192/+224.
    ///      No storage read, no ecrecover, no abi.decode, no memory
    ///      copy of the 352-byte payload, ONE branch — the reason code is
    ///      decided only on the denial path (lazy classification), so
    ///      the happy path and the quota denials never pay for it.
    ///      The encoded words are compared raw: addresses are
    ///      right-aligned in their word (== uint160 value), the selector
    ///      is left-aligned (== bytes4 value, i.e. uint32 << 224).
    ///      Dirty high bits fail closed (mismatch → INVALID, never a
    ///      revert — see test_DirtySenderHighBitsDeniedNotRevert).
    ///      Boundary rules are copied EXACTLY from the old stage 1:
    ///      expired iff block.timestamp > expiry (expiry == timestamp
    ///      is still valid); binding fails iff gasLimit > maxGas.
    ///      `calldataload` past the end returns zeros and never reverts,
    ///      so reading before the shape check is safe: a short/empty
    ///      payload just sets the shape flag. Returns the decoded nonce
    ///      (needed by stage 2 and by `_recordUsage` on approval); on
    ///      denial the nonce is the decoded value, unused. `hasVoucher`
    ///      is false only when the shape is wrong (the payload cannot be
    ///      decoded at all), true otherwise. Signature well-formedness
    ///      (v ∈ {27,28}, r/s non-zero, r < n, s ≤ n/2) used to live
    ///      here; it moved to stage 2 (§10) — it only catches junk
    ///      signatures, and a deliberate attacker passes it trivially.
    function _voucherPrecheck(PaymentContext calldata ctx, address target, bytes4 selector)
        internal
        view
        returns (uint8 reason, uint256 nonce, bool hasVoucher)
    {
        bytes calldata data = ctx.payerData;
        // Cheap length gate BEFORE the Yul block (and before loading
        // the ctx fields): a short/empty payload denies here for ~10
        // gas instead of paying the full flag block. The Yul block
        // still handles the length check itself (badShape) for the
        // classification — this gate is only an early exit.
        if (data.length != 352) return (REASON_VOUCHER_INVALID, 0, false);
        address sender = ctx.sender;
        uint256 gasLimit = ctx.gasLimit;
        uint256 badShape;
        uint256 badBind;
        uint256 badExpiry;
        assembly {
            let p := data.offset
            // Shape: total length 352, sig offset 224, sig length 65.
            badShape := xor(data.length, 352)
            badShape := or(badShape, xor(calldataload(add(p, 192)), 224))
            badShape := or(badShape, xor(calldataload(add(p, 224)), 65))
            // Binding: sender / target / selector / gasLimit <= maxGas.
            // `sender`/`target` are uint160 values (right-aligned);
            // `selector` is a bytes4 (left-aligned in its word).
            badBind := or(xor(calldataload(p), sender), xor(calldataload(add(p, 32)), target))
            badBind := or(badBind, xor(calldataload(add(p, 64)), selector))
            badBind := or(badBind, gt(gasLimit, calldataload(add(p, 96))))
            // Expiry: bad iff expiry < block.timestamp (== is valid).
            badExpiry := lt(calldataload(add(p, 128)), timestamp())
            nonce := calldataload(add(p, 160))
        }
        if (badShape != 0) return (REASON_VOUCHER_INVALID, 0, false);
        if (badBind != 0) return (REASON_VOUCHER_INVALID, nonce, true);
        if (badExpiry != 0) return (REASON_VOUCHER_EXPIRED, nonce, true);
        return (REASON_OK, nonce, true);
    }

    /// @dev STAGE 2 of the voucher check (GAS-REPORT.md §9 and §10):
    ///      the expensive checks — nonce replay (one bitmap SLOAD),
    ///      signature well-formedness, then the ecrecover signature
    ///      verification. Runs AFTER the quota checks, so a request
    ///      that fails a quota rule never pays for ecrecover. The
    ///      well-formedness checks (v ∈ {27,28}, r/s non-zero, r < n,
    ///      s ≤ n/2 low-s — EIP-2) moved here from stage 1 (§10): they
    ///      only catch junk signatures, so making quota denials pay for
    ///      them was waste; here they run right before ecrecover and
    ///      return the SAME VOUCHER_INVALID as an ecrecover mismatch
    ///      (verified §10.2 — the pre-split path also returned
    ///      VOUCHER_INVALID for these inputs, because ecrecover returns
    ///      address(0) for them). NOTE on low-s: the pre-split path had
    ///      NO low-s check, so a valid high-s signature was APPROVED
    ///      there; §9 introduced the rejection and §10 keeps it (moved
    ///      here). It is defense-in-depth, not load-bearing: the nonce
    ///      is burned on approval, so a malleated replay fails at the
    ///      nonce anyway — see test_HighSValidSignatureDeniedButEcrecoverAccepts.
    ///      The digest and the signature are rebuilt from the calldata
    ///      fields (no abi.decode, no memory copy of the payload) — the
    ///      digest must match `voucherDigest` exactly, which the approval
    ///      tests prove (a wrong digest fails every valid voucher).
    ///      Stage 2 is reachable ONLY after stage 1 passes (both in
    ///      `_checkAll` and in `checkVoucher`), so the fixed-offset
    ///      calldata reads below always see a well-shaped payload.
    function _verifyVoucherSig(PaymentContext calldata ctx, uint256 nonce)
        internal
        view
        returns (uint8 reason)
    {
        if (usedVoucherNonces(nonce)) return REASON_VOUCHER_REPLAYED;
        bytes calldata data = ctx.payerData;
        uint256 r;
        uint256 s;
        uint256 vWord;
        assembly {
            r := calldataload(add(data.offset, 256))
            s := calldataload(add(data.offset, 288))
            vWord := calldataload(add(data.offset, 320))
        }
        uint8 v = uint8(vWord >> 248); // v is the first byte of the word at +320
        if (v != 27 && v != 28 || r == 0 || s == 0 || r >= SECP256K1_N || s > SECP256K1_N_DIV_2) {
            return REASON_VOUCHER_INVALID;
        }
        bytes32 digest = _voucherDigestFromCalldata(data);
        address recovered = _recoverFromCalldata(data, digest);
        if (recovered == address(0) || recovered != voucherSigner) {
            return REASON_VOUCHER_INVALID;
        }
        return REASON_OK;
    }

    /// @dev Recompute the EIP-712 voucher digest from the calldata fields
    ///      (same layout as stage 1). Identical to `voucherDigest` for the
    ///      same voucher — the only difference is where the fields come
    ///      from (calldata words instead of a decoded struct).
    function _voucherDigestFromCalldata(bytes calldata data) internal view returns (bytes32) {
        uint256 senderWord;
        uint256 targetWord;
        uint256 selectorWord;
        uint256 maxGas;
        uint256 expiry;
        uint256 nonce;
        assembly {
            senderWord := calldataload(data.offset)
            targetWord := calldataload(add(data.offset, 32))
            selectorWord := calldataload(add(data.offset, 64))
            maxGas := calldataload(add(data.offset, 96))
            expiry := calldataload(add(data.offset, 128))
            nonce := calldataload(add(data.offset, 160))
        }
        bytes32 structHash = keccak256(
            abi.encode(
                VOUCHER_TYPEHASH,
                address(uint160(senderWord)),
                address(uint160(targetWord)),
                bytes4(uint32(selectorWord >> 224)),
                maxGas,
                expiry,
                nonce
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
    }

    /// @dev ecrecover with r/s/v read straight from the calldata signature
    ///      (payerData offset 256 = r, 288 = s, 320 = v). No memory copy
    ///      of the signature. `v` is the first byte of the word at offset
    ///      320 (the signature is 65 bytes: r || s || v).
    function _recoverFromCalldata(bytes calldata data, bytes32 digest) internal pure returns (address) {
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(add(data.offset, 256))
            s := calldataload(add(data.offset, 288))
            v := byte(0, calldataload(add(data.offset, 320)))
        }
        return ecrecover(digest, v, r, s);
    }

    /// @dev Validate + decode a payerData voucher payload WITHOUT an
    ///      external call (the old `try this.decodeVoucher(...)` cost a
    ///      full CALL frame per verification). Layout of
    ///      abi.encode(Voucher, bytes): 6 words for the tuple (sender,
    ///      target, selector, maxGas, expiry, nonce), 1 word offset
    ///      (= 224) to the bytes, 1 word length (= 65), 65 bytes of
    ///      signature padded to 96 — exactly 352 bytes total. We validate
    ///      the length + the two header words, after which abi.decode
    ///      cannot revert — so a malformed payload is a denial, never a
    ///      crash. The header words are read straight from calldata with
    ///      `calldataload` (words 6 and 7 = bytes 192-223 and 224-255) —
    ///      the previous version copied the whole 352-byte payload to
    ///      memory first, which cost ~1k gas for nothing: `abi.decode`
    ///      below copies what it needs anyway.
    ///      NOTE: `willPay` itself no longer decodes the payload at all
    ///      (GAS-REPORT.md §9: both voucher stages read the fields
    ///      straight from calldata). This helper survives only for the
    ///      external `decodeVoucher` reviewer tool above.
    function _tryDecodeVoucher(bytes calldata data)
        internal
        pure
        returns (bool ok, Voucher memory v, bytes memory sig)
    {
        if (data.length != 352) return (false, v, sig);
        uint256 off;
        uint256 len;
        assembly {
            off := calldataload(add(data.offset, 192))
            len := calldataload(add(data.offset, 224))
        }
        if (off != 224 || len != 65) return (false, v, sig);
        (v, sig) = abi.decode(data, (Voucher, bytes));
        return (true, v, sig);
    }

    function _loadBreaker() internal view returns (BreakerState memory b, bool expired) {
        b = _breaker;
        expired = (block.timestamp >= uint256(b.windowStart) + breakerWindow);
    }

    /// @dev Trip the breaker: auto-pause all approvals. The owner must
    ///      `unpause()` (which resets the breaker window) to resume.
    function _tripBreaker(PaymentContext calldata ctx, Decision memory d) internal {
        _config |= 1; // set the paused bit
        uint256 spend = (d.breakerExpired ? 0 : d.breaker.spend) + ctx.gasLimit;
        emit CircuitBreakerTripped(spend, breakerThreshold, breakerWindow);
    }

    /// @dev Record an approval using the state `_checkAll` already loaded
    ///      (no storage re-reads). Writes, per approval: the packed usage
    ///      slot (1 SSTORE), the config slot B carrying globalGasUsed (1),
    ///      the voucher-nonce bitmap slot (1, voucher only), the packed
    ///      breaker slot (1, breaker armed only — with threshold 0 the
    ///      breaker is disabled and the write is skipped entirely).
    ///      Denials write nothing (except the breaker trip, which sets
    ///      `paused`).
    function _recordUsage(PaymentContext calldata ctx, Decision memory d) internal {
        Usage memory u = d.usage;
        if (d.usageExpired) {
            u.gasUsed = 0;
            u.txCount = 0;
            u.windowStart = uint48(block.timestamp);
        }
        // Safe downcasts: `_checkAll` already proved gasUsed + gasLimit
        // <= dailyGasQuota (<= 2^128-1) and txCount + 1 <= maxTxPerWindow
        // (<= 2^32-1, enforced by the setter).
        u.gasUsed = uint128(uint256(u.gasUsed) + ctx.gasLimit);
        u.txCount += 1;
        u.lastSponsoredAt = uint48(block.timestamp);
        _usage[ctx.sender] = u;
        // Safe downcast: `_checkAll` already proved globalGasUsed +
        // gasLimit <= globalBudget (<= 2^96-1, enforced by the setter).
        globalGasUsed = uint96(globalGasUsed + ctx.gasLimit);
        if (d.hasVoucher) {
            _voucherNonceBitmap[d.voucherNonce >> 8] |= (uint256(1) << (d.voucherNonce & 0xff));
        }
        // The breaker slot is written ONLY when the breaker is armed.
        // With threshold 0 the breaker is disabled: skipping the write
        // saves one 5,000-gas SSTORE per approval (and `_checkAll`
        // already skipped loading the breaker state).
        if (d.breakerEnabled) {
            BreakerState memory b = d.breaker;
            if (d.breakerExpired) {
                b.windowStart = uint48(block.timestamp);
                b.spend = 0;
            }
            b.spend = uint128(uint256(b.spend) + ctx.gasLimit);
            _breaker = b;
        }
    }

    // ============ Owner admin ============

    /// @dev Replace one 32-bit field of the packed `_config` word.
    function _setCfgU32(uint256 shift, uint256 value) internal {
        _config = (_config & ~(uint256(0xFFFFFFFF) << shift)) | (value << shift);
    }

    function setDailyGasQuota(uint256 q) external onlyOwner {
        require(q <= type(uint32).max, "QuotaPolicy: quota too large");
        _setCfgU32(CFG_DAILY_QUOTA_SHIFT, q);
        emit ConfigUpdated("dailyGasQuota", q);
    }

    function setPerTxGasCap(uint256 c) external onlyOwner {
        require(c <= type(uint32).max, "QuotaPolicy: cap too large");
        _setCfgU32(CFG_PER_TX_CAP_SHIFT, c);
        emit ConfigUpdated("perTxGasCap", c);
    }

    function setGlobalBudget(uint256 b) external onlyOwner {
        require(b <= type(uint96).max, "QuotaPolicy: budget too large");
        globalBudget = uint96(b);
        emit ConfigUpdated("globalBudget", b);
    }

    function setMaxTxPerWindow(uint256 m) external onlyOwner {
        require(m <= type(uint32).max, "QuotaPolicy: maxTx too large");
        _setCfgU32(CFG_MAX_TX_SHIFT, m);
        emit ConfigUpdated("maxTxPerWindow", m);
    }

    function setCooldownSeconds(uint256 s) external onlyOwner {
        require(s <= type(uint32).max, "QuotaPolicy: cooldown too large");
        _setCfgU32(CFG_COOLDOWN_SHIFT, s);
        emit ConfigUpdated("cooldownSeconds", s);
    }

    function setActiveWindow(uint256 start, uint256 end) external onlyOwner {
        require(start <= type(uint48).max && end <= type(uint48).max, "QuotaPolicy: window too large");
        _config = (_config & ~((uint256(0xFFFFFFFFFFFF) << CFG_WINDOW_START_SHIFT) | (uint256(0xFFFFFFFFFFFF) << CFG_WINDOW_END_SHIFT)))
            | (start << CFG_WINDOW_START_SHIFT) | (end << CFG_WINDOW_END_SHIFT);
        emit ConfigUpdated("activeWindowStart", start);
        emit ConfigUpdated("activeWindowEnd", end);
    }

    function setAllowlist(address target, bytes4 selector, bool allowed) external onlyOwner {
        allowlist[target][selector] = allowed;
        emit AllowlistUpdated(target, selector, allowed);
    }

    function setVoucherSigner(address signer) external onlyOwner {
        voucherSigner = signer;
        emit VoucherSignerUpdated(signer);
    }

    function setVoucherRequired(bool required) external onlyOwner {
        if (required) {
            _config |= CFG_VOUCHER_REQUIRED_BIT;
        } else {
            _config &= ~CFG_VOUCHER_REQUIRED_BIT;
        }
        emit VoucherRequiredUpdated(required);
    }

    function setBreakerWindow(uint256 w) external onlyOwner {
        require(w <= type(uint48).max, "QuotaPolicy: breaker window too large");
        breakerWindow = uint48(w);
        emit ConfigUpdated("breakerWindow", w);
    }

    function setBreakerThreshold(uint256 t) external onlyOwner {
        require(t <= type(uint96).max, "QuotaPolicy: breaker threshold too large");
        breakerThreshold = uint96(t);
        emit ConfigUpdated("breakerThreshold", t);
    }

    function pause() external onlyOwner {
        _config |= 1; // set the paused bit
        emit Paused(msg.sender);
    }

    /// @notice Resume approvals. Also resets the breaker spend window so the
    ///         owner can restart with a clean window instead of instantly
    ///         re-tripping.
    function unpause() external onlyOwner {
        _config &= ~uint256(1); // clear the paused bit
        _breaker = BreakerState({spend: 0, windowStart: uint48(block.timestamp)});
        emit Unpaused(msg.sender);
    }

    function withdraw(uint256 amount) external onlyOwner nonReentrant {
        require(amount <= address(this).balance, "QuotaPolicy: insufficient balance");
        (bool ok, ) = payable(owner).call{value: amount}("");
        require(ok, "QuotaPolicy: withdraw failed");
        emit Withdrawn(owner, amount);
    }
}
