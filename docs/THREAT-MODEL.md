# Threat Model — QuotaPolicy.willPay

Short, honest, clear. What this policy defends against, what it does
not, and what it assumes. This is a policy contract for a testnet
challenge (Pharos Build Gasless, Track 1), not an audited production
sponsor.

## What it defends against

**Quota drain by one sender.** A single sender cannot eat the whole
sponsor budget: per-sender daily gas quota (default 1,000,000),
per-sender tx-count window (default 3/day), per-tx gas cap (default
300,000), and a global sponsor budget (default 10,000,000) are all
checked on every `willPay` call, in that order. An over-quota request
is denied, not partially sponsored. Verified by the invariant tests:
total approved gas never exceeds the budget, per-sender usage never
exceeds the daily quota, and approved txs never exceed the per-tx cap.

**Griefing via revert spam.** An application-level revert still
consumes quota and the payer is still billed gas (that is the
protocol's fee rule, and scenario S6 proves it) — so an attacker
cannot make the sponsor pay for reverted calls for free. But the
reverse also holds: a denied request (willPay returns false) consumes
NOTHING — no quota, no budget, no voucher nonce. So an attacker cannot
drain quota just by submitting requests that get denied. Verified by
invariant (d): denied requests never change usage/budget state.

**Voucher replay.** A voucher is a signed authorization (sender,
target, selector, maxGas, expiry, nonce). Each nonce is burned on
approval (256 nonces per bitmap slot) and a replayed voucher is
denied with `VOUCHER_REPLAYED`. The voucher also binds the exact
target + selector + maxGas, so a voucher for one call cannot be reused
for a different call. The signature is checked against the owner-set
`voucherSigner` (ecrecover); a bad signature is denied, never
accepted. Vouchers expire (`VOUCHER_EXPIRED`).

**Sponsor insolvency / budget exhaustion.** The global budget is a
hard cap: once `globalGasUsed + gasLimit` would exceed it, every
further request is denied with `GLOBAL_BUDGET_EXHAUSTED`. The sponsor
cannot be made to pay more than the budget, even if every per-sender
quota is still open. The circuit breaker adds a second layer: if spend
in the rolling window (default 1h) would exceed the threshold
(default 500,000 gas), the contract auto-pauses and the owner must
`unpause()` (which resets the breaker window) to resume.

**Allowlist bypass.** Only (target, selector) pairs the owner put on
the allowlist can be sponsored. A request to any other target — or to
an allowlisted target with a different selector — is denied with
`TARGET_NOT_ALLOWLISTED`. The allowlist is checked before the voucher,
so an attacker cannot use a valid voucher for an unlisted target.

**Front-running considerations.** There is little to front-run here:
quotas are per-sender, so another sender's tx cannot steal your quota.
A voucher is bound to one sender, so it cannot be stolen and used by
someone else (the voucher's `sender` must equal `ctx.sender`). The one
ordering-sensitive case is the global budget / breaker threshold: if
two senders race for the last budget, the first tx wins and the second
is denied. That is the intended behaviour (first-come, first-served),
not a vulnerability — the loser pays nothing (denied requests consume
nothing) and can retry.

**Admin-key scope.** The owner can change caps, the allowlist, the
voucher signer, and the breaker, and can fund/withdraw/pause. That is
deliberate (a sponsor must be able to tune its own policy), and every
admin action emits an event, so changes are visible on-chain. The
owner CANNOT rewrite history: usage counters, `globalGasUsed`, and
burned voucher nonces are append-only; there is no function that
resets them (except the natural 24h window rollover and `unpause()`
resetting the breaker window).

## What it does NOT defend against (out of scope)

**Quantum / ECDSA break.** If elliptic-curve signatures are broken,
the whole chain breaks — every EOA, every contract, every sponsor.
One policy contract cannot fix that, and this contract does not try.
The voucher scheme uses ECDSA (ecrecover) like everything else on
EVM. (Our PQC hybrid toolkit — ML-KEM-768 / ML-DSA-65 — lives on its
own track; EVM has no PQ precompiles, and pure-Solidity PQ
verification would cost far more gas than the sponsorship it protects.
If Pharos later adds PQ auth, the policy design is ready: the voucher
check is a single isolated function. See TRACK1-PLAN.md.)

**Protocol-level issues.** This contract is the *policy* that answers
`willPay`. It does not implement the sponsored-tx transport (type
0x53), the PaymentContext layout, or the sponsor funding pool — those
belong to the Pharos protocol, whose spec is still unverified
(Quickstart repo 404, Notion Section 6 missing). If the real protocol
calls `willPay` via STATICCALL, the quota accounting must move to a
separate execution hook (noted in README-SKELETON.md); if the real
`amount` semantics differ from our placeholder (`gasLimit *
maxFeePerGas`), only that line changes. A bug in the protocol itself
is out of this contract's scope.

**A compromised owner key.** The owner is trusted. If the owner key
is compromised, the attacker can raise all caps, allowlist anything,
change the voucher signer, and withdraw the sponsor's funds. There is
no timelock, no multisig, and no second admin — that is a deliberate
simplicity choice for a testnet challenge, not a claim that it is safe
for mainnet. For a production sponsor, put the owner behind a multisig
and/or timelock before funding it with real value.

**No oracles are used, so there is no oracle risk.** Every check reads
only on-chain state (quotas, allowlist, voucher bitmap, timestamps).
There is no price feed, no off-chain data, and no dependency that can
be manipulated to change a decision — except the voucher signer, which
is the owner's own key (see above).

**Denial-of-service by the owner.** The owner can pause the contract
at any time, which denies all sponsorship. That is a feature (an
emergency stop), but it means users of this sponsor depend on the
owner staying honest and available. Same trust assumption as the
admin-key scope above.

## Residual risks (known, accepted)

- **Voucher signer key management.** Vouchers are only as safe as the
  key that signs them. If the signer key leaks, anyone can mint valid
  vouchers — but they are still bounded by the quotas, caps, allowlist
  and budget, so the damage is capped at the budget, not unlimited.
- **`amount` semantics are a placeholder.** We return `gasLimit *
  maxFeePerGas` (max sponsorship value in wei). If the real spec
  defines `amount` differently, the return value changes — the quota
  logic does not.
- **No audit.** This contract has unit tests (27), strengthened
  scenario tests (8), gas-profile bounds (18) and invariant/fuzz
  tests (4 invariants, 256 runs × depth 64) — but no independent
  security audit. Do not fund it with mainnet value.

## Addendum — 9 Des 2026 (penyelarasan spec asli)

`willPay` TIDAK memeriksa `ctx.sender == msg.sender` (starter template
memeriksanya). Di jalur protokol asli, frame native memanggil `willPay`
sebagai sender yang ter-recovery, jadi cek itu redundan di sana; di jalur
harness/test, operator memanggil langsung. Dampak terburuk pemanggil
langsung yang jahat: membakar kuota milik `ctx.sender` lain (griefing
kuota), BUKAN mencuri dana — `willPay` tidak memindahkan ETH dan tidak
mengubah allowlist/config. Mitigasi saat deploy: kontrak policy hanya
dipanggil frame protokol; panggilan langsung bukan jalur produksi.
