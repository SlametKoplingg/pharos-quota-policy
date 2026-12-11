# QuotaPolicy — Custom willPay Policy Contract (Pharos Build Gasless, Track 1)

A reusable sponsor policy contract for Pharos Atlantic testnet (chain ID 688689)
that decides, on-chain, whether a sponsored (type `0x53`) transaction's gas is
paid by the sponsor. It enforces layered quota protection and records every
decision with a reason code, so quota protection is provable from on-chain logs
— not just claimed in a README.

Team: Slamet Kopling. Challenge: Build Gasless on Pharos (Atlantic testnet
v0.19.0). Submission deadline: Sat Dec 19, 2026, 23:59 UTC+8.

## What was built

`contracts/QuotaPolicy.sol` implements `ISponsor.willPay` (selector
`0x1e0cf379`, 8-field `PaymentContext` with `Call[]`, per the official starter
kit v0.20.0). Rules, enforced in order:

0. Sender binding — `ctx.sender` must equal `msg.sender` (the node calls
   `willPay` as the recovered sender; a direct caller can describe only
   itself, never drain another user's quota).
1. Active epoch window — the policy only sponsors inside its configured
   owner-bumped epoch range.
2. Single-call shape — exactly one call, zero native value, calldata ≥ 4 bytes.
3. Allowlist — only approved target contracts + function selectors.
4. Per-transaction gas cap.
5. Per-sender per-epoch gas quota.
6. Per-sender per-epoch transaction count.
7. Global sponsor budget, bucketed across 16 accounting buckets
   (`uint160(sender) % 16`; each bucket's cap is `globalBudget / 16`).
8. Cooldown between sponsored transactions per sender, in epochs.
9. Optional EIP-712 voucher authorisation (signed off-chain, replay-protected
   via bitmap nonces, low-s enforced, expiry measured in epochs).
10. Circuit breaker — per-bucket spend cap per epoch window; the owner can
    also pause sponsorship instantly.

`willPay` is deterministic: it reads no block time/number/hash and makes no
external calls. All time-shaped rules use the owner-bumped epoch
(`bumpEpoch()`, intended daily). Approval writes touch only the sender's own
usage slot, its voucher-nonce bitmap slot, and its bucket slot — never a slot
shared by every sender, so sponsored transactions do not serialise on this
payer. The contract is wired to the SponsorRegistry (immutable constructor
argument): `setVaultMaxGasPrice` (before locking), `fundAndLock`,
`requestVaultExit`, `claimVaultExit`, mirroring ChallengeSponsor.

Every decision emits `SponsorshipApproved` (with the reserved amount
`gasLimit × maxFeePerGas`) or `SponsorshipDenied` (with a reason code).

`contracts/DemoTarget.sol` mirrors the official ReferenceApp behaviour:
`submit(n)` succeeds for `n > 0` and reverts for `n == 0` — the exact shape
needed to prove the app-revert fee rule.

## Local verification (Foundry)

```bash
forge test   # 77 tests, 0 failures
```

Coverage: unit tests per rule (approve + every denial reason), strengthened
two-sided boundary scenarios, gas-profile regression bounds, and invariant /
stateful fuzzing (`test/Invariants.t.sol`, 256 runs × depth 64) proving:
total approved never exceeds the global budget, per-sender usage never exceeds
the daily quota, approved transactions never exceed the per-tx cap, and denied
requests never change state. Gas: warm approval ~80k, steady-state live
~70.7k. Full numbers in `docs/GAS-REPORT.md`; threat model in
`docs/THREAT-MODEL.md`; spec alignment notes in `docs/SPEC-ALIGNMENT.md`.

## On-chain evidence (Atlantic testnet, ChallengeSponsor)

The policy's rules were proven on-chain against the official ChallengeSponsor
(`0xfa219F1493D5ee63cEbC266327E40F0A299D431B`) and ReferenceApp
(`0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`), using the issued A/B/C
wallets. Quotas at start (block 34286946): A 0.02 PROS, B 0.01 PROS, C 0.

### Boundary 1 — Identity & call isolation (challenge 01, allPassed)

| Attempt | Tx | Block | Result |
| --- | --- | --- | --- |
| C spoofs A inside `payerData` | `0x72413729c24849c75282fe739888757d3b9226a21d8d5fac0dd9900ab1137c7f` | 34287035 | Included, status `0x0`, sponsor declined; sender C paid its own gas (29,120 gas) |
| A tampers with `value = 1 wei` | `0x48ce89777944af771abf194af727f7cd98bfa2ddee04c24793671671670b8475` | 34287047 | Included, status `0x0`, sponsor declined (`NonZeroValue`); sender A paid its own gas (27,399 gas) |

Both declines left A's budget exactly intact (0.02 PROS before and after).

### Boundary 2 — Approved-then-reverts still spends quota (challenge 02, allPassed)

| Attempt | Tx | Block | Result |
| --- | --- | --- | --- |
| A `run(0)` — sponsor approves, target reverts | `0x1f4d43adb7c5f867b92f945e25fc049959e0b5b700fe331a2e367c21a6afdab7` | 34287078 | Included, status `0x0`, sponsor approved; payer charged 34,233 gas; sender A paid 0; A's remaining budget fell by exactly the reservation (0.02 → 0.0185 PROS) |
| A direct self-paid `0x02` call to `willPay` | `0xd985e56bb11eca46b3a264a06593196af8a9cdf18283a9898662d69cb19f6808` | 34287089 | Included, status `0x1`; sender A paid its own gas (29,950 gas); A's budget untouched |

B's budget was independent of everything A did (0.00946523 PROS before and
after A's steps).

### Control transaction (Account B, not a boundary)

| Tx | Block | Result |
| --- | --- | --- |
| `0x22f9533d091adf38c41d6dfc22a6ee739de40f16660753d7af7d9c54324b0b26` | 34287058 | `run(1)` sponsored, status `0x1`, sponsor approved, sender B paid 0 gas, 34,266 gas charged to the sponsor. Reserve 0.00053477 PROS. |

Full machine-readable evidence: `evidence/challenge-01-isolation.json`,
`evidence/challenge-02-ledger-forensics.json`, `evidence/b-control.json`,
`evidence/boundary-summary.json`, `evidence/preflight-20261210.json`, and
`SUBMISSION_PROOF.md` (secret scan passed, 7 confirmed transactions).

## Reproduce the on-chain evidence

With the official starter kit v0.20.0
(`github.com/code-tsao/pharos-sponsored-tx-challenge-starter-kit`) and issued
A/B/C keys in `.env` (never committed):

```bash
./lab preflight
npm run challenge:01 -- --broadcast   # C spoof + A tamper declined, B control succeeds
npm run challenge:02 -- --broadcast   # A's approved call reverts but still spends quota
./lab proof-pack                      # secret scan + SUBMISSION_PROOF.md
```

## Funding note (Track 1)

Deployed on Atlantic testnet after the 11 Dec 2026 code review fixes:
QuotaPolicy `0xbF09F90517dF29B8e65deC23FB84C0701639C8FF`
(tx `0x91f328a8558ea389587cbf9b680f4c0dd9b9d96e0d50ece86163306eb90f2fdf`),
DemoTarget `0x3BDc611Db58bdA7Bb875cb2daBA9fF988dB65aC4`. The registry
gas-price cap is set to 2 gwei (`setVaultMaxGasPrice`, tx
`0x3593c2c5b26b6fd4653952b472117e17ac2586153e5e12ea2602dc65d55cbd3f`);
locked balance is still 0, below the ~45 PROS water level at that cap, so
funding is requested to lock the sponsor balance via `fundAndLock`. Until
funded, the policy is verified locally (77 Foundry tests) and its boundary
rules are proven on-chain against ChallengeSponsor, as the Step 2 guide
prescribes.

## Honest caveats

- The Step 1 warmup's second probe (`warmup-2`, tx
  `0x5fc7e39c…`) was approved by the FaucetSponsor instead of being declined:
  the lab sized its gas limit on a 10 gwei assumption while live gas was
  1 gwei, so the request was genuinely inside quota. It is listed in
  `SUBMISSION_PROOF.md` as a confirmed transaction, NOT claimed as a
  rejection boundary. The real rejection boundaries are the two above.
- Sub-epoch pacing (e.g. a 60-second cooldown) is not deterministic, so the
  cooldown is epoch-granular (default disabled; per-epoch quota + tx count
  pace instead). Bucketed global limits can exhaust one bucket while others
  still have room — the accepted cost of removing the shared hot slot.
- No private keys are in this package. The local fork harness scripts (which
  embedded Foundry's public default Anvil test keys) were deliberately left
  out of this package.
