// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISponsor, ISponsorRegistry} from "./interfaces/ISponsor.sol";

/// @title QuotaPolicy — layered-quota willPay policy contract
/// @notice Implements the REAL Pharos Atlantic `ISponsor` interface
///         (official starter kit, commit efd46fd): `willPay(PaymentContext)`
///         returns a single `bool` (selector 0x1e0cf379); `PaymentContext`
///         is the 8-field struct with a `Call[] calls` array.
///
/// @dev CODE-REVIEW FIXES (11 Dec 2026, review by Code Cao / Pharos):
///
///  1. SENDER BINDING. `willPay` first requires `ctx.sender == msg.sender`
///     and declines otherwise (REASON_SENDER_MISMATCH). During native
///     sponsorship the node calls `willPay` as the recovered sender, so a
///     direct external caller can now describe only itself — it can no
///     longer drain another user's quota or trip their breaker bucket by
///     naming them in `ctx.sender`. `previewWillPay` / `checkVoucher` are
///     read-only preflights and intentionally evaluate the context as if
///     `ctx.sender` sent it (same pattern as ChallengeSponsor.checkPayment).
///
///  2. SPONSOR REGISTRY WIRING. The registry address is an immutable
///     constructor argument. Owner-only vault functions mirror
///     ChallengeSponsor: `setVaultMaxGasPrice` -> `registry.setMaxGasPrice`
///     (call BEFORE locking, or the cap stays 0 and locked PROS can never
///     sponsor), `fundAndLock` -> `registry.lockFor{value}(address(this))`,
///     `requestVaultExit` -> `registry.withdraw(full locked balance)`,
///     `claimVaultExit` -> `registry.claim()` + sweep to owner.
///     `withdraw(amount)` remains for the contract's own native balance
///     only; registry-locked funds exit via request/claim above.
///
///  3. DETERMINISM + NO GLOBAL HOT SLOTS. `willPay` reads no block time,
///     block number or block hash, and makes no external calls, so every
///     node reaches the same decision. All time-shaped rules are now
///     OWNER-BUMPED EPOCH rules: the owner calls `bumpEpoch()` (intended
///     once per day) and per-sender quota / tx-count / cooldown, the
///     active window, voucher expiry and the breaker window are all
///     measured in epochs. Writes on approval touch only the sender's own
///     usage slot, the sender's voucher-nonce bitmap slot, and the
///     sender's BUCKET slots (see below) — never a slot shared by every
///     sender, so sponsored transactions do not serialise on this payer.
///
///     Bucketed global limits: `globalBudget` and `breakerThreshold` are
///     totals split across BUCKET_COUNT = 16 buckets
///     (`bucket = uint160(sender) % 16`); each bucket's cap is
///     `total / 16`. A bucket can exhaust while others still have room —
///     that is the accepted cost of removing the shared hot slot, and the
///     totals still bound aggregate spend. Defaults are pre-scaled by 16
///     so the effective per-bucket limits match the original design
///     (budget 160M total = 10M/bucket; breaker 8M total = 500k/bucket).
///     The breaker no longer auto-pauses: a denial's writes roll back
///     under the native frame, so the old trip-and-pause could never
///     persist. An exhausted breaker bucket simply declines until its
///     epoch window rolls over (or the owner resets it).
///
/// Layered rules enforced by `willPay`, in check order (cheapest first):
///  0. Sender mismatch: `ctx.sender != msg.sender`
///  1. Paused (manual owner pause)
///  2. Outside the optional active epoch window
///  3. Malformed calls: not exactly one call, non-zero native value, or
///     call data shorter than 4 bytes (REASON_CALLS_INVALID)
///  4. Target + function selector not on the allowlist
///  5. Per-tx gas cap exceeded
///  6. EIP-712 voucher, STAGE 1 (when voucherRequired): payerData shape,
///     field binding (sender/target/selector/maxGas), expiry epoch.
///     One Yul block, read straight from calldata — no storage, no
///     ecrecover — so a bad voucher denies before any quota SLOAD.
///  7. Per-sender cooldown (in epochs) still active
///  8. Per-sender per-epoch gas quota exceeded
///  9. Per-sender tx-count window exceeded
///  10. Sender's global-budget bucket exhausted
///  11. EIP-712 voucher, STAGE 2 (when voucherRequired): nonce replay
///      (bitmap SLOAD) + signature well-formedness + ecrecover.
///  12. Sender's circuit-breaker bucket would exceed its threshold
///      (checked only when the breaker is armed — threshold > 0)
///
/// Every decision emits `SponsorshipApproved` or `SponsorshipDenied` with a
/// reason code. Note the native frame drops denial events/writes on a
/// `false` return; approval events persist even if the target reverts.
/// Denied requests NEVER consume quota.
///
/// @dev VOUCHER DESIGN: the sponsor (owner) signs an EIP-712 `Voucher`
///      off-chain; the user carries it in `payerData` as
///      `abi.encode(voucher, signature)`. The voucher binds sender, target,
///      selector, maxGas, expiry (an EPOCH number: valid while
///      `currentEpoch <= expiry`) and a nonce (replay protection via a
///      256-nonce bitmap). Set `voucherRequired = false` to enforce
///      quotas alone.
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
    uint8 public constant REASON_SENDER_MISMATCH = 14;

    /// @notice Number of accounting buckets for the global limits.
    uint256 public constant BUCKET_COUNT = 16;
    /// @notice One quota window = one owner-bumped epoch.
    uint256 public constant WINDOW = 1;

    // ---- EIP-712 voucher ----
    // Type: Voucher(address sender,address target,bytes4 selector,
    //              uint256 maxGas,uint256 expiry,uint256 nonce)
    // `expiry` is an epoch number (valid while currentEpoch <= expiry).
    bytes32 public constant VOUCHER_TYPEHASH =
        keccak256("Voucher(address sender,address target,bytes4 selector,uint256 maxGas,uint256 expiry,uint256 nonce)");
    bytes32 public constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    string public constant EIP712_NAME = "QuotaPolicy";
    string public constant EIP712_VERSION = "1";

    /// @dev secp256k1 curve order n and n/2 (EIP-2 low-s bound), for the
    ///      stage-2 signature well-formedness checks: v must be 27/28, r
    ///      and s non-zero, r < n, s <= n/2. Rejecting high-s is
    ///      defense-in-depth, not load-bearing: the voucher nonce is
    ///      burned on approval, so a malleated replay fails at the nonce
    ///      anyway (see test_HighSValidSignatureDeniedButEcrecoverAccepts).
    uint256 internal constant SECP256K1_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
    uint256 internal constant SECP256K1_N_DIV_2 =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    bytes32 public immutable DOMAIN_SEPARATOR;

    /// @notice The SponsorRegistry this payer locks funds in (immutable).
    ISponsorRegistry public immutable registry;

    struct Voucher {
        address sender;
        address target;
        bytes4 selector;
        uint256 maxGas;
        uint256 expiry; // epoch number, inclusive
        uint256 nonce;
    }

    /// @dev Per-sender usage, packed into ONE storage slot (256 bits):
    ///      gasUsed (128) + txCount (32) + epoch (48) +
    ///      lastSponsoredEpoch (48). Usage from an older epoch reads as
    ///      zero and is overwritten on the next approval.
    struct Usage {
        uint128 gasUsed;
        uint32 txCount;
        uint48 epoch;
        uint48 lastSponsoredEpoch;
    }

    /// @dev Per-bucket accounting, packed into ONE slot (256 bits):
    ///      cumulative budget gasUsed (96) + breaker-window spend (96) +
    ///      breaker epochStart (64). One SLOAD/SSTORE covers both global
    ///      limits for the sender's bucket.
    struct BucketState {
        uint96 gasUsed;
        uint96 breakerSpend;
        uint64 breakerEpochStart;
    }

    /// @dev Everything `_checkAll` needs, loaded ONCE and handed to
    ///      `_recordUsage` so the recorder never re-reads storage.
    struct Decision {
        uint8 reason;
        address target;
        bytes4 selector;
        uint256 voucherNonce;
        bool hasVoucher;
        Usage usage;
        bool usageStale; // stored usage is from an older epoch
        BucketState bucketState;
        bool breakerStale; // breaker bucket window has rolled over
        bool breakerEnabled; // breakerThreshold > 0
        uint256 bucket; // sender's accounting bucket
        uint256 breakerSpend; // current-window breaker bucket spend
    }

    address public owner;
    address public voucherSigner;

    /// @notice Current epoch. Starts at 1; the owner bumps it (intended
    ///         daily) to reset per-epoch quotas. Read-only in `willPay`.
    uint64 public currentEpoch;

    // ---- Packed config word (one cold SLOAD for the decision path):
    //        bits   0..7 : paused (uint8; only bit 0 is ever set)
    //        bits  8..55 : activeWindowStart (uint48 epoch; 0/0 = always)
    //        bits 56..103: activeWindowEnd (uint48 epoch, exclusive)
    //        bits 104..135: perTxGasCap (uint32)
    //        bits 136..167: cooldownEpochs (uint32)
    //        bits 168..199: dailyGasQuota (uint32, per epoch)
    //        bits 200..231: maxTxPerWindow (uint32, per epoch)
    //        bit  232     : voucherRequired
    //        bits 233..255: reserved (0)
    uint256 private _config;

    uint256 internal constant CFG_PAUSED_SHIFT = 0;
    uint256 internal constant CFG_WINDOW_START_SHIFT = 8;
    uint256 internal constant CFG_WINDOW_END_SHIFT = 56;
    uint256 internal constant CFG_PER_TX_CAP_SHIFT = 104;
    uint256 internal constant CFG_COOLDOWN_SHIFT = 136;
    uint256 internal constant CFG_DAILY_QUOTA_SHIFT = 168;
    uint256 internal constant CFG_MAX_TX_SHIFT = 200;
    uint256 internal constant CFG_VOUCHER_REQUIRED_BIT = 1 << 232;

    /// @notice Total global budget across all buckets (gas units).
    ///         Each bucket's cap is `globalBudget / BUCKET_COUNT`.
    uint96 public globalBudget;
    /// @notice Breaker window length in epochs (>= 1).
    uint48 public breakerWindow;
    /// @notice Total breaker threshold across all buckets (gas units);
    ///         each bucket's cap is `breakerThreshold / BUCKET_COUNT`.
    ///         0 = breaker disabled.
    uint96 public breakerThreshold;

    // ---- Explicit config getters ----
    function dailyGasQuota() external view returns (uint128) {
        return uint128(uint32(_config >> CFG_DAILY_QUOTA_SHIFT));
    }

    function perTxGasCap() external view returns (uint128) {
        return uint128(uint32(_config >> CFG_PER_TX_CAP_SHIFT));
    }

    function maxTxPerWindow() external view returns (uint32) {
        return uint32(_config >> CFG_MAX_TX_SHIFT);
    }

    /// @notice Cooldown between approvals, in epochs (0 = disabled).
    function cooldownEpochs() external view returns (uint32) {
        return uint32(_config >> CFG_COOLDOWN_SHIFT);
    }

    /// @notice Legacy alias: the value is now measured in EPOCHS, not
    ///         seconds (sub-epoch pacing is not deterministic).
    function cooldownSeconds() external view returns (uint32) {
        return uint32(_config >> CFG_COOLDOWN_SHIFT);
    }

    /// @notice Active-window start epoch (0/0 = always active).
    function activeWindowStart() external view returns (uint48) {
        return uint48(_config >> CFG_WINDOW_START_SHIFT);
    }

    /// @notice Active-window end epoch, exclusive.
    function activeWindowEnd() external view returns (uint48) {
        return uint48(_config >> CFG_WINDOW_END_SHIFT);
    }

    function paused() external view returns (bool) {
        return (_config & 1) != 0;
    }

    function voucherRequired() external view returns (bool) {
        return (_config & CFG_VOUCHER_REQUIRED_BIT) != 0;
    }

    mapping(address => mapping(bytes4 => bool)) public allowlist;
    mapping(address => Usage) private _usage;
    /// @dev Bucketed accounting: bucket -> cumulative budget gas +
    ///      breaker window spend (one slot per bucket).
    mapping(uint256 => BucketState) private _buckets;
    /// @dev Voucher-nonce bitmap: 256 nonces per slot.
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
    event CircuitBreakerTripped(uint256 spendInWindow, uint256 threshold, uint256 windowEpochs);
    event ConfigUpdated(string indexed what, uint256 value);
    event AllowlistUpdated(address indexed target, bytes4 indexed selector, bool allowed);
    event VoucherSignerUpdated(address indexed signer);
    event VoucherRequiredUpdated(bool required);
    event Funded(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event Paused(address indexed by);
    event Unpaused(address indexed by);
    event EpochBumped(uint64 indexed epoch);
    event VaultMaxGasPriceSet(uint256 priceWei);
    event VaultFunded(uint256 amount);
    event VaultExitRequested(uint256 amount);
    event VaultExitClaimed(uint256 amount);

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

    /// @param registry_ SponsorRegistry address (Atlantic:
    ///        0x6971878D08a820dCd2ac83a879752788aDE4F6C5).
    constructor(address registry_) {
        require(registry_ != address(0), "QuotaPolicy: zero registry");
        registry = ISponsorRegistry(registry_);
        owner = msg.sender;
        voucherSigner = msg.sender;
        currentEpoch = 1;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH,
                keccak256(bytes(EIP712_NAME)),
                keccak256(bytes(EIP712_VERSION)),
                block.chainid,
                address(this)
            )
        );
        // Defaults: perTxGasCap 300_000, cooldownEpochs 0 (sub-epoch
        // pacing is not deterministic; per-epoch tx-count + quota pace
        // instead), dailyGasQuota 1_000_000/epoch, maxTxPerWindow 3,
        // voucherRequired 1, active window 0/0 (always).
        _config = CFG_VOUCHER_REQUIRED_BIT | (uint256(3) << CFG_MAX_TX_SHIFT)
            | (uint256(1_000_000) << CFG_DAILY_QUOTA_SHIFT) | (uint256(300_000) << CFG_PER_TX_CAP_SHIFT);
        // Pre-scaled by BUCKET_COUNT: 10M gas per bucket, 500k breaker
        // spend per bucket per epoch window.
        globalBudget = 160_000_000;
        breakerWindow = 1;
        breakerThreshold = 8_000_000;
    }

    /// @dev Receives native funds and registry claim proceeds.
    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    // ============ Epoch ============

    /// @notice Advance to the next epoch, resetting per-epoch quotas,
    ///         tx counts, cooldowns and breaker windows. Intended to be
    ///         called once per day by the owner (or an owner cron).
    function bumpEpoch() external onlyOwner returns (uint64 epoch) {
        epoch = ++currentEpoch;
        emit EpochBumped(epoch);
    }

    /// @notice Accounting bucket for `sender`.
    function bucketOf(address sender) public pure returns (uint256) {
        return uint160(sender) % BUCKET_COUNT;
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
    /// @dev External helper for reviewers/tools; `willPay` reads the
    ///      fields straight from calldata. Reverts on malformed input.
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

    /// @dev No reentrancy guard: willPay makes NO external calls, so there
    ///      is no reentrancy vector. The guard is kept on `withdraw` and
    ///      the vault exit, which do call out.
    function willPay(PaymentContext calldata ctx) external override returns (bool) {
        // FIX 1: the node calls as the recovered sender; a direct caller
        // may describe only itself.
        if (ctx.sender != msg.sender) {
            address target;
            bytes4 selector;
            if (ctx.calls.length == 1 && ctx.calls[0].data.length >= 4) {
                target = ctx.calls[0].to;
                selector = bytes4(ctx.calls[0].data[:4]);
            }
            emit SponsorshipDenied(ctx.sender, target, selector, ctx.gasLimit, REASON_SENDER_MISMATCH);
            return false;
        }
        Decision memory d = _checkAll(ctx);
        if (d.reason != REASON_OK) {
            if (d.reason == REASON_CIRCUIT_BREAKER) {
                emit CircuitBreakerTripped(
                    d.breakerSpend + ctx.gasLimit, breakerThreshold / BUCKET_COUNT, breakerWindow
                );
            }
            emit SponsorshipDenied(ctx.sender, d.target, d.selector, ctx.gasLimit, d.reason);
            return false;
        }
        _recordUsage(ctx, d);
        // Upfront worst-case sponsorship value in wei (the registry
        // settles actual gasUsed * effectiveGasPrice afterwards).
        uint256 amount = ctx.gasLimit * ctx.maxFeePerGas;
        emit SponsorshipApproved(ctx.sender, d.target, d.selector, ctx.gasLimit, amount);
        return true;
    }

    /// @notice Read-only preflight: what `willPay` would decide if
    ///         `ctx.sender` sent this context, without changing state.
    ///         (It does not enforce the sender binding — that is
    ///         `willPay`'s job at execution.)
    function previewWillPay(PaymentContext calldata ctx) external view returns (uint8 reason, uint256 amount) {
        Decision memory d = _checkAll(ctx);
        amount = d.reason == REASON_OK ? ctx.gasLimit * ctx.maxFeePerGas : 0;
        return (d.reason, amount);
    }

    /// @notice Voucher-only preflight: same voucher stages `willPay`
    ///         uses, returning the voucher-specific reason. Checks ONLY
    ///         the voucher; use `previewWillPay` for the full decision.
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

    /// @notice Current-epoch usage for `sender` (gasUsed, txCount, epoch).
    /// @dev Returns (0, 0, 0) when the stored usage is from an older epoch.
    function usage(address sender) external view returns (uint256 gasUsed, uint256 txCount, uint256 epoch) {
        (Usage memory u, bool stale) = _loadUsage(sender);
        if (stale) return (0, 0, 0);
        return (u.gasUsed, u.txCount, u.epoch);
    }

    /// @notice Epoch of `sender`'s last sponsorship (0 = never).
    function lastSponsoredEpoch(address sender) external view returns (uint256) {
        return _usage[sender].lastSponsoredEpoch;
    }

    /// @notice Legacy alias of `lastSponsoredEpoch` (value is an epoch).
    function lastSponsoredAt(address sender) external view returns (uint256) {
        return _usage[sender].lastSponsoredEpoch;
    }

    /// @notice Gas quota left for `sender` in the current epoch.
    function remainingDailyQuota(address sender) external view returns (uint256) {
        (uint256 gasUsed, ) = _currentUsage(sender);
        uint256 quota = uint32(_config >> CFG_DAILY_QUOTA_SHIFT);
        return gasUsed >= quota ? 0 : quota - gasUsed;
    }

    /// @notice Cumulative gas approved across all buckets.
    function globalGasUsed() public view returns (uint256 total) {
        for (uint256 i = 0; i < BUCKET_COUNT; i++) {
            total += _buckets[i].gasUsed;
        }
    }

    /// @notice Per-bucket global-budget cap.
    function bucketBudget() public view returns (uint256) {
        return globalBudget / BUCKET_COUNT;
    }

    /// @notice Cumulative gas approved in `bucket`.
    function bucketGasUsed(uint256 bucket) external view returns (uint256) {
        return _buckets[bucket].gasUsed;
    }

    /// @notice Global budget left across all buckets (aggregate view;
    ///         a single sender is bound by its bucket, see below).
    function remainingGlobalBudget() external view returns (uint256) {
        uint256 used = globalGasUsed();
        return used >= globalBudget ? 0 : uint256(globalBudget) - used;
    }

    /// @notice Budget left in `sender`'s bucket — the binding limit.
    function remainingBucketBudget(address sender) external view returns (uint256) {
        uint256 cap = bucketBudget();
        uint256 used = _buckets[bucketOf(sender)].gasUsed;
        return used >= cap ? 0 : cap - used;
    }

    /// @notice Per-bucket breaker threshold.
    function breakerBucketThreshold() public view returns (uint256) {
        return breakerThreshold / BUCKET_COUNT;
    }

    /// @notice Current-window breaker spend in `sender`'s bucket.
    function breakerBucketSpend(address sender) external view returns (uint256) {
        BucketState memory b = _buckets[bucketOf(sender)];
        return _breakerStale(b) ? 0 : b.breakerSpend;
    }

    /// @notice Sponsored txs left for `sender` in the current epoch.
    function remainingTxCount(address sender) external view returns (uint256) {
        (, uint256 txCount) = _currentUsage(sender);
        uint256 maxTx = uint32(_config >> CFG_MAX_TX_SHIFT);
        return txCount >= maxTx ? 0 : maxTx - txCount;
    }

    /// @notice Epochs until `sender` may be sponsored again (0 = ready).
    function cooldownRemaining(address sender) external view returns (uint256) {
        return _cooldownRemainingEpochs(
            _usage[sender].lastSponsoredEpoch, uint32(_config >> CFG_COOLDOWN_SHIFT)
        );
    }

    /// @notice Is (target, selector) on the sponsorship allowlist?
    function isAllowlisted(address target, bytes4 selector) external view returns (bool) {
        return allowlist[target][selector];
    }

    // ============ Internal checks ============

    function _loadUsage(address sender) internal view returns (Usage memory u, bool stale) {
        u = _usage[sender];
        stale = (u.epoch != currentEpoch);
    }

    function _currentUsage(address sender) internal view returns (uint256 gasUsed, uint256 txCount) {
        (Usage memory u, bool stale) = _loadUsage(sender);
        if (stale) return (0, 0);
        return (u.gasUsed, u.txCount);
    }

    function _cooldownRemainingEpochs(uint48 lastEpoch, uint32 cooldown) internal view returns (uint256) {
        if (cooldown == 0 || lastEpoch == 0) return 0;
        uint256 readyEpoch = uint256(lastEpoch) + cooldown;
        return currentEpoch >= readyEpoch ? 0 : readyEpoch - currentEpoch;
    }

    /// @dev Cheapest-first check order (see header). The packed `_config`
    ///      word is loaded once; the sender's usage slot once; bucket
    ///      slots only for the sender's own bucket.
    function _checkAll(PaymentContext calldata ctx) internal view returns (Decision memory d) {
        if (ctx.calls.length == 1 && ctx.calls[0].data.length >= 4) {
            d.target = ctx.calls[0].to;
            d.selector = bytes4(ctx.calls[0].data[:4]);
        }
        d.bucket = bucketOf(ctx.sender);
        uint256 cfg = _config;
        if ((cfg & 1) != 0) {
            d.reason = REASON_PAUSED;
            return d;
        }
        uint48 winStart = uint48(cfg >> CFG_WINDOW_START_SHIFT);
        uint48 winEnd = uint48(cfg >> CFG_WINDOW_END_SHIFT);
        if (!(winStart == 0 && winEnd == 0) && !(currentEpoch >= winStart && currentEpoch < winEnd)) {
            d.reason = REASON_OUTSIDE_ACTIVE_WINDOW;
            return d;
        }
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
        bool voucherReq = (cfg & CFG_VOUCHER_REQUIRED_BIT) != 0;
        if (voucherReq) {
            (d.reason, d.voucherNonce, d.hasVoucher) = _voucherPrecheck(ctx, d.target, d.selector);
            if (d.reason != REASON_OK) return d;
        }
        (d.usage, d.usageStale) = _loadUsage(ctx.sender);
        if (_cooldownRemainingEpochs(d.usage.lastSponsoredEpoch, uint32(cfg >> CFG_COOLDOWN_SHIFT)) > 0) {
            d.reason = REASON_COOLDOWN_ACTIVE;
            return d;
        }
        uint256 gasUsed = d.usageStale ? 0 : d.usage.gasUsed;
        uint256 txCount = d.usageStale ? 0 : d.usage.txCount;
        if (gasUsed + ctx.gasLimit > uint32(cfg >> CFG_DAILY_QUOTA_SHIFT)) {
            d.reason = REASON_DAILY_GAS_QUOTA_EXCEEDED;
            return d;
        }
        if (txCount + 1 > uint32(cfg >> CFG_MAX_TX_SHIFT)) {
            d.reason = REASON_TX_COUNT_WINDOW_EXCEEDED;
            return d;
        }
        d.bucketState = _buckets[d.bucket];
        if (uint256(d.bucketState.gasUsed) + ctx.gasLimit > globalBudget / BUCKET_COUNT) {
            d.reason = REASON_GLOBAL_BUDGET_EXHAUSTED;
            return d;
        }
        if (voucherReq && d.hasVoucher) {
            d.reason = _verifyVoucherSig(ctx, d.voucherNonce);
            if (d.reason != REASON_OK) return d;
        }
        d.breakerEnabled = breakerThreshold > 0;
        if (d.breakerEnabled) {
            d.breakerStale = _breakerStale(d.bucketState);
            d.breakerSpend = d.breakerStale ? 0 : d.bucketState.breakerSpend;
            if (d.breakerSpend + ctx.gasLimit > breakerThreshold / BUCKET_COUNT) {
                d.reason = REASON_CIRCUIT_BREAKER;
                return d;
            }
        }
        d.reason = REASON_OK;
        return d;
    }

    /// @dev STAGE 1 of the voucher check: payerData shape, field binding,
    ///      expiry epoch. One Yul block OR-accumulates flags from the
    ///      calldata words (sender +0, target +32, selector +64, maxGas
    ///      +96, expiry +128, nonce +160, sig header +192/+224). No
    ///      storage read, no ecrecover. Expired iff expiry < currentEpoch
    ///      (expiry == currentEpoch is still valid). Dirty high bits fail
    ///      closed (mismatch -> INVALID, never a revert).
    function _voucherPrecheck(PaymentContext calldata ctx, address target, bytes4 selector)
        internal
        view
        returns (uint8 reason, uint256 nonce, bool hasVoucher)
    {
        bytes calldata data = ctx.payerData;
        if (data.length != 352) return (REASON_VOUCHER_INVALID, 0, false);
        address sender = ctx.sender;
        uint256 gasLimit = ctx.gasLimit;
        uint256 epoch = currentEpoch;
        uint256 badShape;
        uint256 badBind;
        uint256 badExpiry;
        assembly {
            let p := data.offset
            badShape := xor(data.length, 352)
            badShape := or(badShape, xor(calldataload(add(p, 192)), 224))
            badShape := or(badShape, xor(calldataload(add(p, 224)), 65))
            badBind := or(xor(calldataload(p), sender), xor(calldataload(add(p, 32)), target))
            badBind := or(badBind, xor(calldataload(add(p, 64)), selector))
            badBind := or(badBind, gt(gasLimit, calldataload(add(p, 96))))
            // Expiry epoch: bad iff expiry < currentEpoch (== is valid).
            badExpiry := lt(calldataload(add(p, 128)), epoch)
            nonce := calldataload(add(p, 160))
        }
        if (badShape != 0) return (REASON_VOUCHER_INVALID, 0, false);
        if (badBind != 0) return (REASON_VOUCHER_INVALID, nonce, true);
        if (badExpiry != 0) return (REASON_VOUCHER_EXPIRED, nonce, true);
        return (REASON_OK, nonce, true);
    }

    /// @dev STAGE 2 of the voucher check: nonce replay (one bitmap
    ///      SLOAD), signature well-formedness (v in {27,28}, r/s non-zero,
    ///      r < n, s <= n/2 low-s), then ecrecover. Runs AFTER the quota
    ///      checks, so a quota denial never pays for ecrecover. Reachable
    ///      only after stage 1 passes, so the fixed-offset calldata reads
    ///      always see a well-shaped payload.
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
        uint8 v = uint8(vWord >> 248);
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

    /// @dev Recompute the EIP-712 voucher digest from the calldata fields.
    ///      Identical to `voucherDigest` for the same voucher.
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

    /// @dev ecrecover with r/s/v read straight from the calldata signature.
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

    /// @dev Validate + decode a payerData voucher payload. Layout of
    ///      abi.encode(Voucher, bytes): 6 tuple words, 1 offset word
    ///      (= 224), 1 length word (= 65), 65 signature bytes padded to
    ///      96 — exactly 352 bytes. Survives for the external
    ///      `decodeVoucher` reviewer tool; `willPay` reads calldata
    ///      fields directly.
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

    function _breakerStale(BucketState memory b) internal view returns (bool) {
        return (b.breakerEpochStart == 0 || currentEpoch >= uint256(b.breakerEpochStart) + breakerWindow);
    }

    /// @dev Record an approval using state `_checkAll` already loaded.
    ///      Writes: sender usage slot, sender's budget-bucket slot,
    ///      voucher-nonce bitmap slot (voucher only), sender's
    ///      breaker-bucket slot (breaker armed only). No slot shared by
    ///      every sender is ever written.
    function _recordUsage(PaymentContext calldata ctx, Decision memory d) internal {
        Usage memory u = d.usage;
        if (d.usageStale) {
            u.gasUsed = 0;
            u.txCount = 0;
            u.epoch = uint48(currentEpoch);
        }
        // Safe downcasts: `_checkAll` proved gasUsed + gasLimit <=
        // dailyGasQuota (<= 2^32-1) and txCount + 1 <= maxTxPerWindow.
        u.gasUsed = uint128(uint256(u.gasUsed) + ctx.gasLimit);
        u.txCount += 1;
        u.lastSponsoredEpoch = uint48(currentEpoch);
        _usage[ctx.sender] = u;
        if (d.hasVoucher) {
            _voucherNonceBitmap[d.voucherNonce >> 8] |= (uint256(1) << (d.voucherNonce & 0xff));
        }
        BucketState memory b = d.bucketState;
        // Safe downcasts: `_checkAll` proved both sums fit their caps.
        b.gasUsed = uint96(uint256(b.gasUsed) + ctx.gasLimit);
        if (d.breakerEnabled) {
            if (d.breakerStale) {
                b.breakerEpochStart = uint64(currentEpoch);
                b.breakerSpend = 0;
            }
            b.breakerSpend = uint96(uint256(b.breakerSpend) + ctx.gasLimit);
        }
        _buckets[d.bucket] = b;
    }

    // ============ SponsorRegistry vault (owner) ============

    /// @notice Set this payer's gas-price cap in the registry. Call
    ///         BEFORE locking: without it the cap stays 0 and locked
    ///         funds can never sponsor. Raising the cap also raises the
    ///         water level the locked balance must stay above.
    function setVaultMaxGasPrice(uint256 priceWei) external onlyOwner {
        registry.setMaxGasPrice(priceWei);
        emit VaultMaxGasPriceSet(priceWei);
    }

    /// @notice Lock `msg.value` in the registry for this payer.
    ///         Set the gas-price cap first.
    function fundAndLock() external payable onlyOwner {
        registry.lockFor{value: msg.value}(address(this));
        emit VaultFunded(msg.value);
    }

    /// @notice Start a full registry exit (amount must equal the whole
    ///         locked balance). Sponsorship stops while exit is pending.
    function requestVaultExit() external onlyOwner {
        uint256 amount = registry.lockedBalanceOf(address(this));
        registry.withdraw(amount);
        emit VaultExitRequested(amount);
    }

    /// @notice Claim a matured registry exit and sweep proceeds to owner.
    function claimVaultExit() external onlyOwner nonReentrant {
        registry.claim();
        uint256 amount = address(this).balance;
        if (amount > 0) {
            (bool ok, ) = payable(owner).call{value: amount}("");
            require(ok, "QuotaPolicy: claim sweep failed");
        }
        emit VaultExitClaimed(amount);
    }

    /// @notice PROS locked for this payer in the registry.
    function lockedBalance() external view returns (uint256) {
        return registry.lockedBalanceOf(address(this));
    }

    /// @notice Registry status: locked, cap, pending exit, exit block.
    function vaultStatus()
        external
        view
        returns (uint256 lockedWei, uint256 maxGasPriceWei, uint256 pendingExitWei, uint256 exitReadyBlock)
    {
        lockedWei = registry.lockedBalanceOf(address(this));
        maxGasPriceWei = registry.maxGasPriceOf(address(this));
        (pendingExitWei, exitReadyBlock) = registry.withdrawalOf(address(this));
    }

    // ============ Owner admin ============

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

    /// @notice Set the TOTAL global budget; each bucket's cap becomes
    ///         `b / BUCKET_COUNT`. Set a multiple of 16 to use it fully.
    function setGlobalBudget(uint256 b) external onlyOwner {
        require(b <= type(uint96).max, "QuotaPolicy: budget too large");
        require(b == 0 || b >= BUCKET_COUNT, "QuotaPolicy: budget below bucket count");
        globalBudget = uint96(b);
        emit ConfigUpdated("globalBudget", b);
    }

    function setMaxTxPerWindow(uint256 m) external onlyOwner {
        require(m <= type(uint32).max, "QuotaPolicy: maxTx too large");
        _setCfgU32(CFG_MAX_TX_SHIFT, m);
        emit ConfigUpdated("maxTxPerWindow", m);
    }

    /// @notice Set the cooldown between approvals, in epochs.
    function setCooldownEpochs(uint256 e) external onlyOwner {
        require(e <= type(uint32).max, "QuotaPolicy: cooldown too large");
        _setCfgU32(CFG_COOLDOWN_SHIFT, e);
        emit ConfigUpdated("cooldownEpochs", e);
    }

    /// @notice Legacy alias of `setCooldownEpochs` (value is epochs).
    function setCooldownSeconds(uint256 e) external onlyOwner {
        require(e <= type(uint32).max, "QuotaPolicy: cooldown too large");
        _setCfgU32(CFG_COOLDOWN_SHIFT, e);
        emit ConfigUpdated("cooldownEpochs", e);
    }

    /// @notice Set the active epoch window [start, end); 0/0 = always.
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

    /// @notice Set the breaker window length in epochs (>= 1).
    function setBreakerWindow(uint256 w) external onlyOwner {
        require(w >= 1 && w <= type(uint48).max, "QuotaPolicy: breaker window too large");
        breakerWindow = uint48(w);
        emit ConfigUpdated("breakerWindow", w);
    }

    /// @notice Set the TOTAL breaker threshold; each bucket's cap
    ///         becomes `t / BUCKET_COUNT`. 0 disables the breaker.
    function setBreakerThreshold(uint256 t) external onlyOwner {
        require(t <= type(uint96).max, "QuotaPolicy: breaker threshold too large");
        require(t == 0 || t >= BUCKET_COUNT, "QuotaPolicy: threshold below bucket count");
        breakerThreshold = uint96(t);
        emit ConfigUpdated("breakerThreshold", t);
    }

    /// @notice Clear every breaker bucket (owner recovery after a trip,
    ///         without waiting for the epoch window to roll over).
    function resetBreakerBuckets() external onlyOwner {
        for (uint256 i = 0; i < BUCKET_COUNT; i++) {
            _buckets[i].breakerSpend = 0;
            _buckets[i].breakerEpochStart = 0;
        }
        emit ConfigUpdated("breakerReset", currentEpoch);
    }

    function pause() external onlyOwner {
        _config |= 1;
        emit Paused(msg.sender);
    }

    /// @notice Resume approvals. Breaker buckets reset on epoch rollover
    ///         or via `resetBreakerBuckets`.
    function unpause() external onlyOwner {
        _config &= ~uint256(1);
        emit Unpaused(msg.sender);
    }

    /// @notice Withdraw this contract's own native balance (NOT
    ///         registry-locked funds — those exit via
    ///         `requestVaultExit` + `claimVaultExit`).
    function withdraw(uint256 amount) external onlyOwner nonReentrant {
        require(amount <= address(this).balance, "QuotaPolicy: insufficient balance");
        (bool ok, ) = payable(owner).call{value: amount}("");
        require(ok, "QuotaPolicy: withdraw failed");
        emit Withdrawn(owner, amount);
    }
}
