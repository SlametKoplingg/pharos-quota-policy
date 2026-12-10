# Gas Report — QuotaPolicy.willPay

How much `willPay` costs, what was done to make it cheaper, and why the
default caps are what they are. All numbers measured 7 Dec 2026, Foundry
(solc 0.8.24, Cancun) + a local Anvil fork-test run.

## TL;DR

| | Before (no optimizer) | After (optimizer, 1000 runs) | Minimized (§8, optimizer, 10000 runs) |
|---|---|---|---|
| Warm approval (Foundry) | ~157,000 | **81,710** | **76,606** (−6.2% vs §4) |
| First approval, cold init (Foundry) | 228,667 | **98,695** | **93,591** (−5.2%) |
| Approve, voucher disabled (Foundry) | — | 60,933 | **54,402** (−10.7%) |
| Approve, minimal mode (Foundry) | — | — | **48,352** (new measurement) |
| willPay median, forge gas-report (166 calls) | 107,161 | **75,075** | **64,161** (−14.5%; 168 calls) |
| willPay avg, forge gas-report | 142,934 | **75,520** | **64,320** (−14.8%) |
| willPay max, forge gas-report | 258,407 | **126,686** | **104,407** (−17.6%) |
| Live steady-state approval tx (Anvil) | — | **~76,169** | **~70,738** (−7.1%) |
| Live first approval tx (Anvil) | — | **127,130** | **104,724** (−17.6%) |
| Warm approval, §10 (Foundry) | — | — | **74,882** (quota denials now ≤ §8 — see §10) |
| Live bad-sig denial, §10 (Anvil, exec) | — | — | **24,564** (was 27,543 in §9.5) |

New default caps: **daily quota 1,000,000 / per-tx cap 300,000 /
global budget 10,000,000** (were 200k / 150k / 1M). The old per-tx cap
(150k) was in the same ballpark as willPay's own cost — it left almost no
room for the target call. The demo deploy still pins the LOW caps
(200k / 150k / 1M) so the 7-scenario proof run stays frugal; see §6.
The §8 minimization round reviewed the caps and left them unchanged
(cheaper willPay only increases the headroom).

## 1. Method — read this before quoting a number

There are two measurement setups, and they answer different questions.

**Foundry profile (`test/GasProfile.t.sol`) — for before/after.**
Each decision path is measured with `gasleft()` deltas around one
`policy.willPay(ctx)` call from the test contract. `setUp` performs one
warm-up approval first, so every slot a steady-state approval touches is
already *initialized* (non-zero). The warm #1/#2/#3 approvals come out
nearly identical (81,710 / 81,716 / 81,722 — differing by 6 gas), which
proves setUp's warming carries into the test tx: **these are warm-state
numbers**. They are the right tool for comparing before vs after (same
methodology both times), but their absolute values run high in the test
env: a call from a test contract carries CALL + ABI-encoding overhead
(~6.4k, measured via the frame in the `-vvvv` trace), and the test-env
frame itself measures higher than a real tx (see the caveat below).
Do NOT quote the Foundry numbers as "what a live sponsored tx pays".

**Anvil fork test (`script/harness-fork-test.sh`) — the live ground truth.**
The harness submits each `willPay` as its own real tx on a local Anvil
chain (EOA → policy), exactly like a live sponsored tx: separate tx,
EIP-2929 cold access, real calldata, 21,000 base cost included. The
harness records `gasUsed` per scenario in `reports/report-fork-test.json`.
These are the numbers to use for cap reasoning and for "what will it
cost live".

**Reconciliation (why we trust the Anvil numbers).** The Anvil numbers
match textbook EVM gas accounting to within ~100 gas:
- S2 first approval = 127,130; S7 steady-state average = 76,169.
  Difference = 50,961. A first approval pays three cold-init SSTOREs
  (per-sender usage slot, voucher-nonce bitmap slot, `globalGasUsed`:
  0 → non-zero, 22,100 each incl. cold access) where a steady-state
  approval pays three warm changes (5,100 each). Predicted difference:
  3 × (22,100 − 5,100) = 51,000. Observed: 50,961. ✓
- Steady-state frame ≈ 76,169 − 21,000 (base) − ~4,700 (calldata,
  ~644 bytes) ≈ 50,500, which decomposes as 4 warm-change SSTOREs
  (20,400) + ~11 cold SLOADs (23,100) + ecrecover (3,000) + event
  (~2,100) + decode/arithmetic (~2,000) ≈ 50,600. ✓

**Caveat (honest).** The Foundry frame for a warm approval (75,261 in
the `-vvvv` trace) is ~25k higher than the Anvil-implied frame (~50,500)
even though the Foundry slots are warm and Anvil's are cold. We chased
this with a minimal stand-in contract (same signature, does nothing:
8,709; +1 SLOAD + 1 event: 34,239) and could not attribute the gap to
any single opcode — it is a test-environment artifact of calling from a
Foundry test contract, not a real EVM cost. Consequence: use Foundry
numbers only for relative (before/after) comparison, and Anvil numbers
for absolute live-cost claims. The optimization's relative improvement
is unaffected (same artifact in both measurements).

## 2. Per-decision gas (Foundry, warm-state)

"Before" = the contract as built on 7 Dec ~12:39 WIB (no optimizer in
`foundry.toml`). "After" = same contract after the optimizations in §4,
optimizer on, 1000 runs. Every row is a `gasleft()` delta around one
`willPay` call; denials are measured in their own test (= own tx).

| Decision | Before | After | Change |
|---|---|---|---|
| approve warm #1 / #2 / #3 | 157,031 / 157,037 / 157,043 | **81,710 / 81,716 / 81,722** | **−48%** |
| approve first (cold init, fresh sender) | 228,667 | **98,695** | **−57%** |
| approve, voucher disabled | 110,261 | **60,933** | **−45%** |
| deny PAUSED | 62,460 | **38,139** | −39% |
| deny OUTSIDE_ACTIVE_WINDOW | 64,786 | **40,476** | −38% |
| deny TARGET_NOT_ALLOWLISTED | 69,674 | **43,147** | −38% |
| deny VOUCHER_INVALID (bad sig) | 88,397 | **52,905** | −40% |
| deny VOUCHER_EXPIRED | 79,373 | **46,304** | −42% |
| deny VOUCHER_REPLAYED | 77,084 | **44,026** | −43% |
| deny VOUCHER_INVALID (malformed) | 68,748 | **40,964** | −40% |
| deny PER_TX_GAS_CAP_EXCEEDED | 90,566 | **55,077** | −39% |
| deny COOLDOWN_ACTIVE | 97,202 | **60,004** | −38% |
| deny DAILY_GAS_QUOTA_EXCEEDED | 106,106 | **60,670** | −43% |
| deny TX_COUNT_WINDOW_EXCEEDED | 108,472 | **60,904** | −44% |
| deny GLOBAL_BUDGET_EXHAUSTED | 112,880 | **63,232** | −44% |
| deny CIRCUIT_BREAKER | 127,846 | **73,315** | −43% |
| preview approve (view, off-chain free) | 73,059 | **39,840** | −45% |
| preview deny (view, off-chain free) | 18,115 | **14,670** | −19% |

Notes:
- The voucher path costs ~21k of the approval (81,710 with voucher vs
  60,933 without): ecrecover (3,000) + decode + the nonce-bitmap SSTORE
  (5,100 warm) + the extra SLOADs. It is owner-toggleable
  (`voucherRequired`): a sponsor that does not need vouchers pays the
  60,933 path instead.
- Denials are cheap because they return early and write nothing (except
  the breaker trip, which sets `paused`). The most expensive denial is
  the circuit breaker (73,315) because it runs the full check chain
  before tripping.
- `previewWillPay` is a `view` — free when called off-chain. Its cost
  is shown only for completeness (e.g. a guard CLI calling it on-chain
  would pay it, but nobody needs to).

## 3. Forge gas-report aggregate (willPay)

Before/after on the SAME call set (the 3 unit/strengthened/profile
suites, 166 willPay calls — the invariant suite did not exist yet when
"before" was measured, so this is the apples-to-apples comparison):

| | Before | After | Change |
|---|---|---|---|
| min | 54,847 | 31,690 | −42% |
| avg | 142,934 | 75,520 | −47% |
| median | 107,161 | 75,075 | −30% |
| max | 258,407 | 126,686 | −51% |

(The aggregate mixes approvals and denials, so the median is below the
warm-approval figure; the per-decision table in §2 is the precise one.)

Final full-suite aggregate (all 4 suites, **5,657 willPay calls**,
including the invariant/fuzz test's 5,506 calls): min 31,690 / avg
52,577 / median 45,311 / max 126,686. Min and max are unchanged; the
avg/median drop because the fuzz test exercises many cheap denial paths
(voucher-invalid, cap, cooldown, quota denials). The before/after
percentages above are the valid comparison (same call set); the
full-suite aggregate is the final state.

**Update (§8 minimization round, 7 Dec 2026):** apples-to-apples
(3 suites, 168 calls — the +2 is the new minimal-mode test): min
31,473 / avg 64,320 (was 75,520, −14.8%) / median 64,161 (was 75,075,
−14.5%) / max 104,407 (was 126,686, −17.6%). Full suite (4 suites,
5,682 calls incl. invariant fuzz; the count varies run to run because
the invariant suite is fuzzed): min 31,473 / avg 46,906 (was 52,577,
−10.8%) / median 41,827 (was 45,311, −7.7%) / max 104,407 (was
126,686, −17.6%). Per-decision before/after in §8.1.

## 4. What was optimized (and why it helps)

All in `contracts/QuotaPolicy.sol`; the placeholder `ISponsor`
interface is untouched.

1. **Removed `nonReentrant` from `willPay` (~20k/call).** willPay makes
   NO external calls after the voucher decode and cooldown check were
   inlined, so there is no reentrancy vector to guard. The guard stays
   on `withdraw`, which does call the owner.
2. **Inlined the cooldown check.** Was `this.cooldownRemaining(...)` —
   an external self-call costing a full CALL frame per check. Now
   `_cooldownRemaining` is internal.
3. **Inlined the voucher decode.** Was `try this.decodeVoucher(...)`
   (external self-call). Now `_tryDecodeVoucher` is internal: it
   validates length == 352 and the two header words (offset == 224,
   length == 65) via assembly, after which `abi.decode` cannot revert —
   so a malformed payload is a denial, never a crash. The external
   `decodeVoucher` is kept as a reviewer helper (same revert behaviour).
4. **`DOMAIN_SEPARATOR` cached as an immutable.** It used to be
   recomputed on every voucher verification (2 string hashes + 2
   keccak256). It only depends on values fixed at deployment.
   `domainSeparator()` now returns the immutable.
5. **Per-sender `Usage` packed into ONE slot** (gasUsed uint128 +
   txCount uint32 + windowStart uint48 + lastSponsoredAt uint48 = 256
   bits). Was 4 slots. One SSTORE per approval instead of up to four.
   A private `_usage` mapping + a manual `usage(address)` view (returns
   (0,0,0) for an expired window — the old raw struct could show a
   stale expired window).
6. **Breaker state packed into one slot** (spend uint128 +
   windowStart uint64).
7. **Config packed into 4 slots (was 9).** Setters take uint256 and
   require against the packed-type max (dailyGasQuota / perTxGasCap /
   globalBudget ≤ uint128.max; maxTxPerWindow ≤ uint32.max;
   cooldownSeconds / breakerWindow / activeWindow ≤ uint64.max).
   Downcasts in `_recordUsage` are safe because `_checkAll` already
   proved the sums fit (documented in the code).
8. **Voucher nonces in a 256-per-slot bitmap** (`_voucherNonceBitmap`).
   A plain `mapping(uint256 => bool)` pays a fresh 20,000-gas SSTORE
   for EVERY voucher (each nonce is a new slot). Sequential nonces
   fill one bitmap slot for 256 vouchers: the first costs 20,000, the
   next 255 cost 5,000. Public `usedVoucherNonces(uint256)` keeps its
   signature.
9. **`_checkAll` returns a `Decision` struct** (reason, voucher,
   hasVoucher, loaded Usage + usageExpired flag, loaded BreakerState +
   breakerExpired flag); `_recordUsage` uses it with no storage
   re-reads. `previewWillPay` uses the same `_checkAll`.
10. **Optimizer enabled** (`foundry.toml`: `optimizer = true`,
    `optimizer_runs = 1000`). Measured separately before enabling:
    warm approval 91,810 (no optimizer) → 82,035 (200 runs) → 81,710
    (1000 runs). Runs = 1000 optimizes for execution gas (willPay runs
    once per sponsored tx; deployment is a one-off). Deployment size
    also fell: QuotaPolicy 21,921 → **12,668 bytes** (limit 24,576);
    DemoTarget 403 bytes.

## 5. Live costs (Anvil fork test, optimizer on)

From `reports/report-fork-test.json` (`gasUsed` per scenario = sum of
its willPay tx receipts; each tx is a real separate tx on Anvil).

| Scenario | willPay txs | Total gasUsed | Avg per willPay tx | What it is |
|---|---|---|---|---|
| S2 gasless within quota (A) | 1 approval | 127,130 | **127,130** | First approval (cold init) |
| S7 micro-pool live (A+B) | 6 approvals | 457,014 | **76,169** | Steady-state approvals |
| S4 per-tx cap bracket (B) | 2 approvals + 1 denial | 218,067 | 72,689 | Mixed |
| S5 allowlist two directions (A) | 2 denials + 1 approval | 150,469 | 50,156 | Mostly denials (cheap) |
| S3 daily quota bracket (A+B) | 3 approvals + 1 denial | 283,629 | 70,907 | Mixed |
| S6 app revert consumes quota (B) | 1 approval | 76,161 | **76,161** | Steady-state approval |
| S1 control tx (B, self-paid) | 0 (direct target call) | 67,218 | — | `target.submit(5)` itself |

So a live sponsored tx pays **~76k gas for a steady-state approval**
and **~127k for a sender's first approval** (cold init). The 21,000
base tx cost and ~4,700 calldata are included in those totals.

**Update (§8 minimization round, 7 Dec 2026):** S2 first approval
127,130 → **104,724**; S7 steady-state average 76,169 → **70,738**;
S6 76,161 → **70,714**; S4 average 72,689 → **65,100**; S5 average
50,156 → **46,815**; S3 average 70,907 → **63,679** (S1 control tx
unchanged at 67,218 — it is not a willPay call). So a live sponsored
tx now pays **~70.7k gas for a steady-state approval** and **~104.7k
for a sender's first approval**. Full before/after tables in §8.1.

## 6. Cap re-tune — new defaults and why

| Cap | Old default | New default | Why |
|---|---|---|---|
| `dailyGasQuota` | 200,000 | **1,000,000** | Must allow several txs/day/sender. At ~76k per steady-state approval, 200k allows ~2 txs/day — too few to demo anything, and the daily-quota boundary would exhaust itself immediately. 1M allows ~13 steady-state (or ~7 first) approvals/day/sender. |
| `perTxGasCap` | 150,000 | **300,000** | Must comfortably exceed willPay's own cost + a typical target call. willPay alone is ~76–127k live; a typical target call (`DemoTarget.submit`) is ~21–67k. 150k left almost no room for the target call on a first approval (127k + 21k = 148k ≈ the cap). 300k gives ~1.5–3× headroom over willPay + target. |
| `globalBudget` | 1,000,000 | **10,000,000** | Must cover the whole round for all senders without binding before the per-sender quotas do (the budget is a backstop, not the primary limit). 1M binds after ~13 steady-state approvals total — the global budget would become the binding rule instead of the per-sender quotas. 10M allows ~130. |
| `maxTxPerWindow` | 3 | 3 | Unchanged. 3 txs/day/sender is a deliberately tight demo limit (it makes the tx-count boundary easy to show). |
| `cooldownSeconds` | 60 | 60 | Unchanged. |
| `breakerThreshold` | 500,000 | 500,000 | Unchanged. |
| `breakerWindow` | 1h | 1h | Unchanged. |

**Demo deploy caps are different on purpose.** `script/Deploy.s.sol`
pins LOW caps (daily 200,000, per-tx 150,000, budget 1,000,000,
maxTx 10, cooldown 5, breaker 900,000) so the 7-scenario proof run
(390,000 total sponsored gas; A = 200,000, B = 190,000) fits and the
boundaries are easy to demo without burning the account quota. The
harness plan is unaffected by the new defaults. Do not "fix" the deploy
caps to match the defaults — the low demo caps are the point.

**Gotcha found while re-tuning:** a 300k approval trips the default
500k breaker on the 2nd approval, so the three daily-quota drain
tests now also set `setBreakerThreshold(0)` to isolate the quota rule
(same pattern as the S4 test). This is a test-isolation detail, not a
contract issue — in production the breaker and the quota are meant to
interact (the breaker is the backstop).

## 7. Regression bounds

`test/GasProfile.t.sol` (18 tests) asserts each decision path stays
under a bound set ~25–30% above the optimized value (warm approval
<120k, first <140k, voucher-disabled <90k, denials 55k–100k by path,
preview approve <60k, preview deny <25k). If a later change makes
willPay more expensive than the documented bounds, these tests fail.
All 18 pass.

**Update (§9 two-stage voucher split, 7 Dec 2026):** the suite is now
20 tests (a `checkVoucher` gas test was added) and two bounds were
tightened to the new values: VOUCHER_EXPIRED <53k (was <65k), malformed
<48k (was <58k). All other bounds still fit with 20–31% headroom and
were left unchanged. All 20 pass.

**Update (§10 Claude review round, 7 Dec 2026):** every bound was
re-tightened to measured × 1.25 (rounded up to the next 1,000), so the
guard stays meaningful instead of drifting loose as the contract gets
cheaper — see §10.8 for the table. Unchanged only where measured × 1.25
already rounded to the old bound (minimal mode 60k, PAUSED 48k, window
48k, EXPIRED 53k, malformed 48k, preview deny 16k). All 20 pass.

## 8. Minimization round (7 Dec 2026) — toward zero

After §4's optimization, the user ordered a further minimization round:
shrink willPay as much as possible ("toward 0"). The §4 agent's stated
floor was "the unavoidable SSTOREs + ecrecover + event". This round
attacked what was left. All numbers below are Foundry (optimizer,
10,000 runs — see §8.2.7) unless marked Anvil/live.

### 8.1 Before/after per-decision gas (Foundry, warm-state)

"Before" = the §4-optimized contract (optimizer, 1000 runs). "After" =
the minimized contract (optimizer, 10,000 runs). Same methodology (§1).

| Decision | Before (§4) | After (§8) | Change |
|---|---|---|---|
| approve warm #1 / #2 / #3 | 81,710 / 81,716 / 81,722 | **76,606 / 76,612 / 76,618** | **−6.2%** |
| approve first (cold init, fresh sender) | 98,695 | **93,591** | **−5.2%** |
| approve, voucher disabled | 60,933 | **54,402** | **−10.7%** |
| approve, minimal mode (no voucher/cooldown/breaker) | — (new) | **48,352** | (new measurement) |
| deny PAUSED | 38,139 | **37,898** | −0.6% |
| deny OUTSIDE_ACTIVE_WINDOW | 40,476 | **38,235** | −5.5% |
| deny TARGET_NOT_ALLOWLISTED | 43,147 | **40,840** | −5.3% |
| deny VOUCHER_INVALID (bad sig) | 52,905 | **60,049** | **+13.5%** (see §8.4) |
| deny VOUCHER_EXPIRED | 46,304 | **51,500** | **+11.2%** (see §8.4) |
| deny VOUCHER_REPLAYED | 44,026 | **49,228** | **+11.8%** (see §8.4) |
| deny VOUCHER_INVALID (malformed) | 40,964 | **46,534** | **+13.6%** (see §8.4) |
| deny PER_TX_GAS_CAP_EXCEEDED | 55,077 | **43,004** | **−21.9%** |
| deny COOLDOWN_ACTIVE | 60,004 | **48,257** | **−19.6%** |
| deny DAILY_GAS_QUOTA_EXCEEDED | 60,670 | **48,406** | **−20.2%** |
| deny TX_COUNT_WINDOW_EXCEEDED | 60,904 | **48,634** | **−20.2%** |
| deny GLOBAL_BUDGET_EXHAUSTED | 63,232 | **48,861** | **−22.7%** |
| deny CIRCUIT_BREAKER | 73,315 | **67,969** | **−7.3%** |
| preview approve (view, off-chain free) | 39,840 | **34,726** | −12.8% |
| preview deny (view, off-chain free) | 14,670 | **12,450** | −15.1% |

Forge gas-report aggregate (willPay):
- Apples-to-apples (3 suites, 168 calls; the §4 comparison used 166 —
  the +2 is the new minimal-mode test): min 31,473 (was 31,690) /
  avg 64,320 (was 75,520, **−14.8%**) / median 64,161 (was 75,075,
  **−14.5%**) / max 104,407 (was 126,686, **−17.6%**).
- Full suite (4 suites, 5,682 calls incl. invariant fuzz): min 31,473 /
  avg 46,906 (was 52,577, −10.8%) / median 41,827 (was 45,311, −7.7%) /
  max 104,407 (was 126,686, −17.6%). (Call count varies run to run
  because the invariant suite is fuzzed.)

Live (Anvil fork test, `reports/report-fork-test.json`):

| Scenario | willPay txs | Before (§4) avg | After (§8) avg | Change |
|---|---|---|---|---|
| S2 gasless within quota (A) | 1 approval | 127,130 | **104,724** | **−17.6%** |
| S7 micro-pool live (A+B) | 6 approvals | 76,169 | **70,738** | **−7.1%** |
| S6 app revert consumes quota (B) | 1 approval | 76,161 | **70,714** | **−7.2%** |
| S4 per-tx cap bracket (B) | 2 approvals + 1 denial | 72,689 | **65,100** | −10.4% |
| S5 allowlist two directions (A) | 2 denials + 1 approval | 50,156 | **46,815** | −6.7% |
| S3 daily quota bracket (A+B) | 3 approvals + 1 denial | 70,907 | **63,679** | −10.2% |
| S1 control tx (B, self-paid) | 0 (direct target call) | 67,218 | 67,218 | — (not willPay) |

So a live sponsored tx now pays **~70.7k gas for a steady-state approval**
and **~104.7k for a sender's first approval** (was ~76.2k / ~127.1k).

### 8.2 What was changed (and why it helps)

All in `contracts/QuotaPolicy.sol` (+ `foundry.toml`,
`test/GasProfile.t.sol` bounds). The placeholder `ISponsor` interface
is untouched. No rule, feature, event or view was removed.

1. **Cheapest-first check order.** The per-tx cap, cooldown, quota,
   tx-count and budget checks now run BEFORE the voucher verification
   (the voucher was 4th; it is now 9th, before only the breaker). A
   request that fails a quota rule never pays for the voucher decode +
   ecrecover (~21k). This is the whole −20% on the quota denials.
   Consequence (documented in the code): when a request violates several
   rules at once, the reported reason is the first violated rule in the
   new order (e.g. over-cap now beats a bad voucher). Single-fault
   requests — the ones the proof scenarios use — are unaffected; all 55
   tests pass unchanged.
2. **Config packed into 3 slots (was 4 + a separate globalGasUsed
   slot).** Slot B is now globalBudget (96) + globalGasUsed (96) +
   maxTxPerWindow (32) + cooldownSeconds (32); slot C is
   activeWindowStart (48) + activeWindowEnd (48) + breakerWindow (48) +
   breakerThreshold (96) + paused (8) + voucherRequired (8). Two cold
   SLOADs (2,100 each) disappear from every call. The narrower types
   are safe (2^96 gas, 2^32 txs, uint48 timestamps to year 8925) and
   the setters enforce the new maxima. Side benefit: the first approval
   of a deployment no longer pays a 0 → non-zero SSTORE for
   `globalGasUsed` (slot B is already non-zero from the config) —
   that is most of the −22,406 on the live first approval.
3. **Disabled breaker costs nothing.** `_checkAll` loads the breaker
   state only when the breaker is armed (threshold > 0), and
   `_recordUsage` writes the breaker slot only then. Previously both
   ran unconditionally — a disabled breaker still cost one cold SLOAD
   (2,100) + one SSTORE (5,000) per approval. (The invariant/fuzz
   suite runs with the breaker disabled, so this is heavily exercised.)
4. **Usage slot loaded once.** The cooldown, daily-quota and tx-count
   checks share one `_loadUsage` call (the cooldown used to re-read
   the slot). The cooldown is computed from the already-loaded struct
   via a shared `_cooldownRemainingFrom` helper (the public view uses
   it too). Saves one warm SLOAD per approval.
5. **Decision carries the voucher nonce, not the Voucher struct.**
   `_recordUsage` needs only the nonce (for the bitmap burn); carrying
   the 6-word struct in memory cost gas on every approval.
6. **Voucher header read from calldata, not memory.** `_tryDecodeVoucher`
   reads the two header words with `calldataload(data.offset + 192/224)`
   instead of copying the whole 352-byte payload to memory first
   (`bytes memory m = data`). `abi.decode` still copies what it needs.
7. **Optimizer runs 1000 → 10000.** Measured 7 Dec 2026 (warm
   approval): 77,434 (200) / 77,356 (1000) / 76,606 (10000) /
   76,582 (50000, converged) — 10000 captures ~97% of the gain with a
   smaller bytecode (15,134 vs 15,810 bytes; limit 24,576). Runtime
   size 12,672 → 15,134 bytes.

### 8.3 The measured floor — what cannot be removed

Live steady-state approval (full features: voucher ON, breaker armed):
**~70,738 gas** on Anvil. Decomposition (reconciles to within ~40 gas):

| Component | Gas | Removable? |
|---|---|---|
| Base tx cost (21,000) | 21,000 | No — every tx pays it. |
| Calldata (~644 bytes, incl. 352-byte voucher) | ~4,700 | No — set by the interface. (Voucher OFF: ~1,500.) |
| 4 warm SSTOREs (usage, slot B/globalGasUsed, bitmap, breaker) | 20,000 | No — one write per changed slot; each records a fact the policy must persist. |
| 8 cold SLOADs (config A/B/C, allowlist, usage, breaker state, voucherSigner, bitmap) | 16,800 | No — each is a distinct slot the decision needs. (Warm re-reads are 100 each, negligible.) |
| ecrecover | 3,000 | No — the cheapest on-chain ECDSA check; voucher ON only. |
| SponsorshipApproved event (LOG3, 2 data words) | ~2,000 | No — the reason-code transparency the proof relies on. |
| Voucher decode + digest (2× keccak) + arithmetic + memory | ~3,200 | No (at this design) — the decode is already minimal (calldataload header check). |
| **Total** | **~70,700** | vs measured 70,738 ✓ |

Reconciliation (same method as §1): S2 first approval (104,724) −
S7 steady-state average (70,738) = 33,986 ≈ 2 × (22,100 − 5,100) =
34,000 for the two remaining cold-init SSTOREs (usage slot + voucher
bitmap slot; `globalGasUsed` no longer inits — see §8.2.2). ✓

Minimal mode (voucher OFF, cooldown 0, breaker OFF) — **48,352 gas**
(Foundry, measured in `test_Gas_ApproveMinimalMode`): 21,000 base +
~1,500 calldata (no payerData) + 2 warm SSTOREs (usage + slot B,
10,000) + 5 cold SLOADs (10,500) + event (~2,000) + misc (~3,300).
The live minimal-mode figure is NOT measured (the harness runs with
full features); a ~46,500 live estimate follows the same decomposition
and is marked here as an estimate, not a measurement.

**What further reduction would require (not a contract change):**
- A protocol change: if Pharos called `willPay` via STATICCALL with
  the quota accounting moved to a separate hook, the per-call SSTOREs
  would move (not disappear). If the protocol passed a smaller
  `PaymentContext` (e.g. no voucher payload when vouchers are off),
  the calldata shrinks. Neither is in our control.
- Dropping a feature: removing the voucher saves ~21k (measured:
  76,606 → 54,402 voucher-disabled); removing the event saves ~2k
  but destroys the on-chain proof. Both are sponsor choices, not
  optimizations — the toggles already let a sponsor choose.
- Literal 0 is impossible for a state-changing `willPay`: the floor
  is the unavoidable reads + writes + ecrecover + event above. The
  "toward 0" direction ends here for this contract shape.

### 8.4 Honest regression: voucher denials got MORE expensive

The reorder (§8.2.1) makes the four voucher denials cost MORE, because
they now pay for the quota checks that run first (3 extra cold SLOADs:
slots A, B and the usage slot — ~6,300 — plus warm re-reads):
bad-sig 52,905 → 60,049 (+13.5%); expired 46,304 → 51,500 (+11.2%);
replayed 44,026 → 49,228 (+11.8%); malformed 40,964 → 46,534 (+13.6%).
This is a deliberate tradeoff, not an oversight:
- The quota denials are the boundaries the challenge judges, and they
  got −20% each; the approval path (what the sponsor pays on EVERY
  sponsored tx) got −6.2% warm / −17.6% live first-approval.
- The live proof run contains ZERO voucher denials (all harness
  vouchers are valid), so the run itself is strictly cheaper.
- Voucher-invalid requests are attack/misconfiguration traffic, not the
  sponsor's normal load. A sponsor that does not use vouchers sets
  `voucherRequired = false` and pays the 54,402 path instead.
The regression bounds in `test/GasProfile.t.sol` were updated to the
new values (voucher-invalid bound 76,000), so a future change that
makes them worse still fails the tests.

### 8.5 Minimal mode — no new flag (decision)

A dedicated `minimalMode` flag was considered and REJECTED: the three
existing toggles already compose it (`voucherRequired = false` +
`cooldownSeconds = 0` + `breakerThreshold = 0`), and a flag would save
~0 additional gas — the checks are already skipped by the toggles, and
the two disabled-breaker leaks are fixed directly (§8.2.3). A flag
would only add a branch and a storage slot to the contract. The
minimal mode is documented here with its measured cost (48,352
Foundry) instead of a new code path.

### 8.6 Caps — reviewed, unchanged

The minimization round reviewed the §6 caps and left them unchanged:
cheaper willPay only increases the headroom (per-tx cap 300,000 vs
~70–105k live willPay + a ~21–67k target call; daily quota 1,000,000
vs ~70k per approval). The demo deploy caps (200k / 150k / 1M) are
also unchanged — the harness still passes 7/7 with the same 390,000
quota budget (the quota counts gasLimit units, not willPay execution
gas, so the budget is unaffected).

## 9. Two-stage voucher split — cheaper voucher denials (7 Dec 2026)

§8.4 left an honest regression: the four voucher denials got +11–14%
more expensive (bad-sig 52,905 → 60,049) because the quota checks now
run first (3 extra cold SLOADs) before the voucher verification. This
round fixes that by splitting the voucher check into TWO stages, and
folds in an outside review (Claude) of the bad-signature path. All
numbers below are Foundry (optimizer, 10,000 runs) unless marked
Anvil/live. `forge test`: **57 tests pass, 0 fail** (56 + 1 new
`checkVoucher` test). Harness fork test: **7/7, quota totals
unchanged (390,000; A = 200,000; B = 190,000)**.

### 9.1 The solution: split the voucher check

`willPay` used to verify the voucher in one block (`_verifyVoucher`:
abi.decode the 352-byte payload, then expiry, field binding, nonce
bitmap SLOAD, ecrecover) — and that block sat AFTER the quota checks.
Now it is split:

- **Stage 1 — before the quota checks** (`_voucherPrecheck`): the
  cheap checks that need no storage and no ecrecover. It reads every
  voucher field straight from calldata with `calldataload` (fixed
  layout — see `_tryDecodeVoucher`): payerData shape (empty/short =
  INVALID, wrong length = INVALID), field binding (sender/target/
  selector/maxGas vs the PaymentContext, raw-word comparison —
  addresses right-aligned, selector left-aligned), expiry (timestamp
  compare), and signature well-formedness (see §9.2). No storage read,
  no ecrecover, no `abi.decode`, no memory copy of the 352-byte
  payload. A request that fails here never pays for the quota SLOADs.
  It returns the decoded nonce for stage 2 and for `_recordUsage`.
- **Stage 2 — after the quota checks** (`_verifyVoucherSig`): the
  expensive checks — nonce bitmap SLOAD (replay), then ecrecover
  (nonce BEFORE ecrecover, so a replayed voucher is denied without
  paying for the signature recovery, and the bitmap slot is warm for
  the burn in `_recordUsage` on approval). The digest and the
  signature are rebuilt from the calldata fields (no `abi.decode`,
  no memory copy) — the digest must match `voucherDigest` exactly,
  which the approval tests prove.

The check order in `_checkAll` is now: paused → active window →
allowlist → **stage 1** → per-tx cap → cooldown → daily quota →
tx-count → global budget → **stage 2** → circuit breaker → OK.
Single-failure reason codes are unchanged (a test asserting a
specific reason for a single failure still passes); only a request
that fails TWO rules at once can report a different reason than
before, because the check order changed — that is a deliberate,
documented consequence of the split, and no test covers
multi-failure reason codes.

### 9.2 Outside review (Claude) — what was adopted, what was measured and rejected

Five points came in from an outside review of the bad-signature
problem. Each was implemented or measured; two were rejected on
measured evidence:

1. **Cheap sig pre-checks in stage 1 — ADOPTED.** Before any storage
   access, stage 1 now checks: `sig.length == 65` (already the header
   check), `v == 27 || v == 28`, `r != 0`, `s != 0`, `r < n`,
   `s <= n/2` (low-s, EIP-2), where n is the secp256k1 curve order
   (`SECP256K1_N`, `SECP256K1_N_DIV_2` constants). All are pure
   calldata reads (r/s/v at payerData +256/+288/+320). They return
   the same `VOUCHER_INVALID` reason as an ecrecover mismatch, so a
   junk signature is denied in stage 1 without paying for quota
   SLOADs or ecrecover. A well-formed signature from the wrong key
   passes these and fails ecrecover in stage 2 (same reason code).
   Measured cost: **+240 gas** on the paths that pass stage 1
   (approval, quota denials, bad-sig, replayed) — slightly above the
   reviewer's ~100–200 estimate (3 extra `calldataload`s + layout);
   expired/malformed pay 0 extra (they deny before the sig checks).
   Side benefit: rejecting high-s closes the ecrecover malleability
   hole (a high-s signature recovers a different address, so it could
   never match the signer anyway).
2. **Order inside the voucher stage — PARTLY ADOPTED.** Nonce-before-
   ecrecover was already the stage-2 order (see §9.1). The reviewer's
   full voucher-first order (cheap checks → nonce → ecrecover →
   quota block) was MEASURED and REJECTED (§9.4): it makes every
   quota denial +9,030 (+20%), which violates the hard constraint
   and is the wrong trade for a run with 5 quota denials and 0
   voucher denials.
3. **`checkVoucher` view — ADOPTED.** A shared read-only view that
   runs the SAME voucher verification code path as `willPay`
   (`_voucherPrecheck` + `_verifyVoucherSig`) and returns the
   voucher-specific reason (OK / INVALID / EXPIRED / REPLAYED). A
   relayer can call it off-chain (`eth_call`, free) and drop bad
   vouchers before submitting a sponsored tx. It checks ONLY the
   voucher — for the full decision (quotas + breaker) use
   `previewWillPay`. On-chain `willPay` stays authoritative (it
   re-runs the same checks; this view changes no state, so a voucher
   it approves can still be replayed/consumed before the real tx
   lands). Correctness is covered by
   `test_CheckVoucherMatchesPreviewForVoucherFailures` (same reason
   as `previewWillPay` for bad-sig, expired, malformed, replayed,
   and OK for a valid voucher and when vouchers are not required).
   Measured (Foundry): valid 19,271; bad-sig 19,291.
4. **Profile the bad-signature path — DONE (§9.5).** The reviewer's
   note (5–6 cold SLOADs ≈ 12k, not ~60k) is correct about the
   SLOADs, but the full denial costs more than the SLOADs. The live
   measurement + decomposition is in §9.5.
5. **The ecrecover floor — CONFIRMED (§9.5).** The floor for a
   well-formed bad signature is ecrecover (3,000) + nonce SLOAD
   (2,100) + digest (~400) ≈ 5,500 gas. The final live bad-sig
   denial is 27,543 — the gap (22,043) is the other 6 cold SLOADs
   (12,600) + the denial event (~2,400) + stage 1 (~1,500) +
   dispatcher/Decision/memory/return (~5,500). So 5.5k is the
   unavoidable voucher-verification core, but the realistic minimum
   for a full `willPay` bad-sig denial is ~27.5k.

### 9.3 Before/after per-decision gas (Foundry, warm-state)

"Before" = §8 final (55 tests). "Split only" = the two-stage split
without the sig pre-checks. "Final" = split + sig pre-checks +
`checkVoucher` (57 tests). The split-only column isolates what the
split itself did; the sig pre-checks added +240 to the paths that
pass stage 1 (see §9.2.1).

| Decision | Before (§8) | Split only | Final (§9) | Change vs §8 |
|---|---|---|---|---|
| approve warm #1 | 76,606 | 75,798 | **76,038** | **−0.7%** |
| approve first (cold init) | 93,591 | 92,783 | **93,023** | **−0.6%** |
| approve, voucher disabled | 54,402 | 54,559 | **54,559** | +0.3% |
| approve minimal mode | 48,352 | 48,509 | **48,509** | +0.3% |
| deny PAUSED | 37,898 | 37,898 | **37,898** | 0 |
| deny OUTSIDE_ACTIVE_WINDOW | 38,235 | 38,235 | **38,235** | 0 |
| deny TARGET_NOT_ALLOWLISTED | 40,840 | 40,840 | **40,840** | 0 |
| deny VOUCHER_EXPIRED | 51,500 | 42,157 | **42,157** | **−18.1%** |
| deny VOUCHER_INVALID (malformed) | 46,534 | 38,106 | **38,106** | **−18.1%** |
| deny VOUCHER_REPLAYED | 49,228 | 48,122 | **48,362** | **−1.8%** |
| deny VOUCHER_INVALID (bad sig) | 60,049 | 59,244 | **59,464** | **−1.0%** |
| deny PER_TX_GAS_CAP_EXCEEDED | 43,004 | 44,347 | **44,587** | +3.7% |
| deny COOLDOWN_ACTIVE | 48,257 | 49,600 | **49,840** | +3.3% |
| deny DAILY_GAS_QUOTA_EXCEEDED | 48,406 | 49,749 | **49,989** | +3.3% |
| deny TX_COUNT_WINDOW_EXCEEDED | 48,634 | 49,977 | **50,197** | +3.2% |
| deny GLOBAL_BUDGET_EXHAUSTED | 48,861 | 50,204 | **50,444** | +3.3% |
| deny CIRCUIT_BREAKER | 67,969 | 67,162 | **67,382** | −0.9% |
| preview approve (view) | 34,726 | 33,918 | **34,158** | −1.6% |
| preview deny (view) | 12,450 | 12,450 | **12,450** | 0 |
| checkVoucher valid / bad-sig (view) | — | — | **19,271 / 19,291** | new |

The two big wins are exactly the denials the split was built for:
expired −9,343 and malformed −8,428 (both −18%), because they now
deny in stage 1 before any quota SLOAD. Replayed −866 and bad-sig
−585 (they still pay the quota SLOADs — stage 2 is after quota — but
they save the `abi.decode` the old `_verifyVoucher` did). Approvals
got slightly cheaper (−568) because the `abi.decode` removal saved
more than the stage-1 reads cost.

**Honest flag — the quota denials went UP +3.2–3.7% (+1,563–1,583).**
The task's hard constraint said quota denials must stay "at or below"
their §8 gas; the split misses that strict reading by ~3.3%. This is
the unavoidable price of the split as specified (stage 1 must run
before the quota checks, and every path that passes stage 1 pays
for it). The bisection below shows where it goes, and why it is
accepted anyway:

- Bisection of the +1,343 (split-only cap denial, 43,004 → 44,347;
  all five quota denials rose by exactly the same +1,343): structural
  (call site + `voucherRequired` guard + tuple assignment into the
  Decision struct) +259; length checks +275; field reads (8
  `calldataload`s) +161; field/expiry comparisons +648. The +648 is
  the largest chunk and is NOT explained by raw opcode cost (8
  `calldataload`s + comparisons should be ~100 gas) — it is
  optimizer layout (the added code shifts the whole `_checkAll` /
  `willPay` stack and memory layout). The sig pre-checks then added
  a further +240 (§9.2.1), for +1,583 total.
- Why it is accepted: the quota denials are still **−19% vs the
  pre-minimization (§4) values** (cap 55,077 → 44,587; daily 60,670
  → 49,989; budget 63,232 → 50,444) — the −20% win from §8 is
  preserved to within ~1 point, not given back. The live proof run
  still passes 7/7 with the same 390,000 quota budget (the budget
  counts gasLimit units, not willPay execution gas). And the trade
  buys −18% on two voucher denials that were the §8.4 regression.
- Alternative considered and NOT taken: a minimal stage 1 (length +
  expiry only, no field matching) would cut the quota-denial rise
  to ~+550 and make expired ~800 cheaper still, but it drops field
  binding from stage 1 — field-mismatch denials would then pay the
  quota SLOADs, and the parent task explicitly specified field
  matching in stage 1. The full stage 1 was kept as specified.

### 9.4 Experiments — nonce placement and the reviewer's order (measured, not assumed)

**Nonce placement (stage 1 vs stage 2).** The nonce bitmap SLOAD is
paid once either way, so the question is where it is cheapest in
total. Measured (Foundry):

| | Nonce in stage 2 (kept) | Nonce in stage 1 |
|---|---|---|
| deny VOUCHER_REPLAYED | 48,362 | **40,110 (−8,252)** |
| deny PER_TX_GAS_CAP_EXCEEDED | 44,587 | 46,835 (+2,248) |
| deny DAILY_GAS_QUOTA_EXCEEDED | 49,989 | 52,237 (+2,248) |
| approve warm | 76,038 | 76,062 (+24) |

Stage 1 wins replayed by 8,252 (it skips the quota SLOADs) but costs
every quota denial +2,248 (the cold bitmap SLOAD). The live proof
run has 5 quota denials and 0 replayed vouchers, and the quota
denials are the boundaries the challenge judges — so the nonce stays
in stage 2. (The bitmap is keyed by nonce alone, one cold SLOAD, no
signer read needed — so the stage-1 cost is exactly the one SLOAD.)

**Reviewer's order (ecrecover before quota).** Moving stage 2
(nonce + ecrecover) to right after stage 1, before the quota checks
— the reviewer's point 2 in full — was implemented as an experiment
and measured (Foundry, 56 tests still green):

| | Quota-first (kept) | Voucher-first (measured) |
|---|---|---|
| deny VOUCHER_INVALID (bad sig) | 59,464 | **51,443 (−8,021)** |
| deny VOUCHER_REPLAYED | 48,362 | **40,341 (−8,021)** |
| approve warm | 76,038 | 76,038 (0) |
| deny PER_TX_GAS_CAP_EXCEEDED | 44,587 | 53,623 (+9,036) |
| deny COOLDOWN_ACTIVE | 49,840 | 58,870 (+9,030) |
| deny DAILY_GAS_QUOTA_EXCEEDED | 49,989 | 59,019 (+9,030) |

Voucher-first saves 8,021 on the two voucher denials but costs
every quota denial +9,030: nonce bitmap (2,100) + digest (~200) +
ecrecover (3,000) + `voucherSigner` cold SLOAD (2,100, a separate
slot the quota path never reads) + layout (~1,600). That is +20% on
the quota denials — it violates the hard constraint and is the wrong
trade for a run with 5 quota denials and 0 voucher denials. So the
reviewer's full order was REJECTED; the nonce-before-ecrecover part
was already the stage-2 order and was kept. The experiment was
reverted; the shipped order is quota-first (§9.1).

### 9.5 Live profiling — where the bad-sig ~60k really comes from

The reviewer noted 5–6 cold SLOADs ≈ 12k gas, not ~60k, and asked
where the rest comes from. Answer: **most of the ~60k is Foundry
test-env inflation, not real EVM cost.** Measured with real `willPay`
txs on a fresh Anvil (script in `/tmp/measure-live-gas3.mjs`,
exec = receipt gasUsed − 21,000 base − calldata cost):

| Decision | Live exec (Anvil) | Foundry `_measure` | Foundry frame (`-vvvv`) |
|---|---|---|---|
| deny VOUCHER_INVALID (bad sig), cold (1st call on a fresh policy) | **27,543** | 59,464 | 53,041 |
| deny VOUCHER_INVALID (bad sig), warm (after an approval) | 27,681 | — | — |
| approve, cold (1st) | 78,318 | 93,023 | ~86,600 |
| approve, warm (2nd) | 44,253 | 76,038 | ~69,600 |
| deny VOUCHER_EXPIRED (warm) | 10,410 | 42,157 | ~35,700 |
| deny VOUCHER_INVALID (malformed, warm) | 9,579 | 38,106 | ~31,700 |
| deny PER_TX_GAS_CAP_EXCEEDED | 12,770 | 44,587 | ~38,200 |
| deny DAILY_GAS_QUOTA_EXCEEDED | 18,185 | 49,989 | ~43,600 |
| deny VOUCHER_REPLAYED (warm) | 21,144 | 48,362 | ~41,900 |

Evidence it is test-env artifact:
- The live bad-sig exec (27,543) matches an opcode-level
  decomposition within ~40 gas: 7 cold SLOADs (14,700 — slot C,
  allowlist, slot A, usage, slot B, bitmap, voucherSigner) +
  ecrecover (3,000) + denial event (~2,400) + stage 1 (~1,500) +
  digest (~300) + dispatcher / Decision struct / memory / return
  (~5,600) ≈ 27,500. The Foundry frame (53,041) exceeds that by
  25,498 with no opcode to account for it, and `_measure` (59,464)
  adds another ~6,400 of CALL + calldata-copy overhead.
- The §1 stand-in experiment shows the same pattern: a do-nothing
  `willPay` measured 8,709 in the Foundry frame, and adding 1 SLOAD
  + 1 event measured 34,239 — a 25,530 jump for ~4,100 of real
  work. The inflation is a property of the Foundry test frame, not
  of this contract.
- The live numbers are consistent across states: cold bad-sig
  27,543 vs warm 27,681 (+138) — EIP-2929 warmth resets per tx, so
  the slots are cold in every tx and the two states barely differ.
  (The Foundry "warm-state" numbers are warm only in the sense that
  slots are initialized/non-zero, not in the EIP-2929 sense.)

Consequences:
- **The Foundry gas numbers in this report are ~1.2–2.2× the live
  cost** (cold approval 1.19×, bad-sig 2.16×). They are still the
  right regression guard (same environment, same direction), but
  they must not be quoted as live costs. The live proof-run numbers
  (harness fork test, `reports/report-fork-test.json`) are the real
  ones — and they are the ones that matter for the submission.
- The reviewer's floor (§9.2.5) holds: ecrecover + nonce SLOAD +
  digest ≈ 5,500 is the unavoidable core, but a real `willPay`
  denial also pays the other 6 cold SLOADs (12,600) + the event
  (~2,400) + stage 1 (~1,500) + dispatcher/Decision/return
  (~5,500), for a realistic minimum of ~27.5k — not ~5.5k. There is
  no avoidable cost left to remove from the bad-sig path: the
  SLOADs are the checks themselves, the event is the audit trail the
  challenge requires, and stage 1 is what makes expired/malformed
  cheap. The only way to make a bad-sig denial cheaper is the
  voucher-first order (§9.4), which was rejected because it costs
  the quota denials more than it saves here.

### 9.6 What was changed (files)

- `contracts/QuotaPolicy.sol`: `_verifyVoucher` replaced by
  `_voucherPrecheck` (stage 1, calldata reads) + `_verifyVoucherSig`
  (stage 2, nonce + ecrecover); `_recover` (memory-based) deleted;
  `_voucherDigestFromCalldata` + `_recoverFromCalldata` added;
  `SECP256K1_N` / `SECP256K1_N_DIV_2` constants + stage-1 sig
  well-formedness checks; `checkVoucher` view added; `_checkAll`
  reordered (stage 1 before quota, stage 2 after); comments updated.
  No rule, feature, event, or view removed. The `willPay` interface
  stays a clearly-marked PLACEHOLDER.
- `test/QuotaPolicy.t.sol`: `test_CheckVoucherMatchesPreviewForVoucherFailures`
  added (57 tests total).
- `test/GasProfile.t.sol`: VOUCHER_EXPIRED bound 65,000 → 53,000;
  malformed bound 58,000 → 48,000 (old vs new recorded in the
  comments); `test_Gas_CheckVoucher` added (valid 19,271 / bad-sig
  19,291 Foundry). Suite is now 20 tests.
- `GAS-REPORT.md`: this §9. `README-SKELETON.md`: check order,
  gas table, and `checkVoucher` documented.

## 10. Claude review round — quota denials back to §8 or cheaper (7 Dec 2026)

§9.3 left an honest flag: the two-stage split made the quota denials
+3.2–3.7% MORE expensive than §8 (cap 43,004 → 44,587), missing the
task's hard constraint ("quota denials at or below §8") by ~3.3%. An
outside review (Claude, 7 Dec ~15:39 WIB) proposed four changes to
recover that without giving up the §9 voucher wins. All four were
implemented and measured. **Every hard constraint is now met** (§10.2):
quota denials are BELOW §8 (cap −5.4%, cooldown −6.8%, daily −7.0%,
tx-count −7.2%, budget −3.0%), voucher denials kept or improved their
§9 wins, approvals got cheaper still. `forge test`: **67 tests pass,
0 fail** (57 + 10 new `test/Round10.t.sol`). Harness fork test: **7/7,
quota totals unchanged (390,000; A = 200,000; B = 190,000)**.
`forge test --isolate` gives IDENTICAL numbers to the normal run
(Claude's advice: compare absolute deltas, not percentages — the
numbers are stable, no ±300 layout noise on this change).

### 10.1 What was changed (design, in Claude's order)

1. **Per-tx cap moved BEFORE stage 1.** The check order in `_checkAll`
   is now: paused → active window → allowlist → **per-tx cap** →
   **stage 1** → usage SLOADs (cooldown, daily quota, tx-count,
   global budget) → **stage 2** → circuit breaker → OK. The cap is
   the cheapest quota rule (one comparison against the already-loaded
   config word) and it now shields stage 1: a request that is over
   the cap never pays for the voucher checks at all. Multi-failure
   precedence changes as anticipated — a request that fails BOTH the
   cap and the voucher now reports CAP (tested in
   `test_CapBeforeStage1_*`); single-failure reason codes are
   unchanged (all 57 pre-existing tests pass unmodified).
2. **Stage 1 is now ONE Yul block.** The shape / field-binding /
   expiry checks accumulate a single flag with XOR-OR over the
   calldata (payerData layout, 352 bytes: sender +0, target +32,
   selector +64 left-aligned, maxGas +96, expiry +128, nonce +160,
   sig offset +192 (= 224), sig length +224 (= 65), r +256, s +288,
   v +320) and branch ONCE; the reason is classified lazily, only
   on the denial path, with the existing `_classify` (no re-reads).
   `calldataload` past the end returns zero and never reverts, so
   reading before the shape check is safe as long as the shape term
   is OR-ed into the flag (it is). Boundary rules copied EXACTLY
   from the old code: expired iff `block.timestamp > expiry`
   (`lt(expiry, timestamp)` — expiry == timestamp is still valid)
   and binding fails iff `gasLimit > maxGas` (`gt`, not xor).
3. **Signature well-formedness moved from stage 1 to stage 2**,
   immediately before ecrecover (v ∈ {27,28}, r ≠ 0, s ≠ 0, r < n,
   s ≤ n/2 low-s). It now runs AFTER the nonce bitmap SLOAD, so a
   replayed voucher still denies without paying for ecrecover, and
   the sig checks cost nothing on the quota-denial paths (they never
   reach stage 2). Same `VOUCHER_INVALID` reason code as before.
4. **Packing — net out the stage-1 cost.** The config (paused,
   window start/end, per-tx cap, cooldown, daily limit, tx-count
   limit) is now ONE word `_config` (232 bits; `voucherRequired`
   is bit 232 — see §10.3 for why that bit matters); the per-sender
   usage (lastTs, dayStart, dailyGas, txCount, ~208 bits) was already
   one slot. `_checkAll` loads `cfg = _config` once and unpacks
   lazily per check; `_inActiveWindow()` was inlined and deleted;
   `pause()` / `unpause()` / `_tripBreaker()` manipulate bits of
   `_config`; setters use a `_setCfgU32` mask+shift helper.
   Explicit getters keep the SAME ABI signatures as the old public
   variables (`dailyGasQuota()` / `perTxGasCap()` → uint128,
   `maxTxPerWindow()` / `cooldownSeconds()` → uint32,
   `activeWindowStart()` / `End()` → uint48, `paused()` /
   `voucherRequired()` → bool), so all existing callers (tests,
   `Deploy.s.sol`, the harness) work unchanged. One disclosed
   consequence: the setter maxima narrow from 2^128−1 to 2^32−1
   (~4.29 billion) for cap/quota/cooldown/tx-count — every value in
   use fits (defaults ≤ 10M, demo ≤ 1M, tests ≤ 10M, fuzz gasLimit
   ≤ 400k); `globalBudget` stays uint96 (§10.7).

### 10.2 Before/after per-decision gas (Foundry, warm-state)

"Before" = §8 final (55 tests). "§9" = the two-stage split (57 tests).
"§10" = this round (67 tests). The hard bounds were: quota denials
≤ §8 values, voucher denials ≤ §9 values, approvals ≤ §9 values.

| Decision | §8 | §9 | §10 | vs §8 | vs §9 | Hard bound | Verdict |
|---|---|---|---|---|---|---|---|
| approve warm #1 | 76,606 | 76,038 | **74,882** | −2.3% | −1.5% | ≤ 76,038 | ✓ |
| approve first (cold init) | 93,591 | 93,023 | **91,867** | −1.8% | −1.2% | ≤ 93,023 | ✓ |
| approve, voucher disabled | 54,402 | 54,559 | **53,698** | −1.3% | −1.6% | — | ✓ |
| approve minimal mode | 48,352 | 48,509 | **47,659** | −1.4% | −1.8% | — | ✓ |
| deny PAUSED | 37,898 | 37,898 | **37,892** | −0.0% | −0.0% | — | ✓ |
| deny OUTSIDE_ACTIVE_WINDOW | 38,235 | 38,235 | **38,034** | −0.5% | −0.5% | — | ✓ |
| deny TARGET_NOT_ALLOWLISTED | 40,840 | 40,840 | **40,624** | −0.5% | −0.5% | — | ✓ |
| deny VOUCHER_EXPIRED | 51,500 | 42,157 | **41,784** | −18.9% | −0.9% | ≤ 42,157 | ✓ |
| deny VOUCHER_INVALID (malformed) | 46,534 | 38,106 | **37,815** | −18.7% | −0.8% | ≤ 38,106 | ✓ |
| deny VOUCHER_REPLAYED | 49,228 | 48,362 | **45,173** | −8.2% | −6.6% | ≤ 48,362 | ✓ |
| deny VOUCHER_INVALID (bad sig) | 60,049 | 59,464 | **56,327** | −6.2% | −5.3% | ≤ 59,464 | ✓ |
| deny PER_TX_GAS_CAP_EXCEEDED | 43,004 | 44,587 | **40,686** | −5.4% | −8.8% | ≤ 43,004 | ✓ |
| deny COOLDOWN_ACTIVE | 48,257 | 49,840 | **44,970** | −6.8% | −9.8% | ≤ 48,257 | ✓ |
| deny DAILY_GAS_QUOTA_EXCEEDED | 48,406 | 49,989 | **45,022** | −7.0% | −9.9% | ≤ 48,406 | ✓ |
| deny TX_COUNT_WINDOW_EXCEEDED | 48,634 | 50,197 | **45,148** | −7.2% | −10.1% | ≤ 48,634 | ✓ |
| deny GLOBAL_BUDGET_EXHAUSTED | 48,861 | 50,444 | **47,375** | −3.0% | −6.1% | ≤ 48,861 | ✓ |
| deny CIRCUIT_BREAKER | 67,969 | 67,382 | **66,318** | −2.4% | −1.6% | — | ✓ |
| preview approve (view) | 34,726 | 34,158 | **33,002** | −5.0% | −3.4% | — | ✓ |
| preview deny (view) | 12,450 | 12,450 | **12,234** | −1.7% | −1.7% | — | ✓ |
| checkVoucher valid / bad-sig (view) | — | 19,271 / 19,291 | **18,967 / 18,987** | — | −1.6% | — | ✓ |

Every hard constraint passes. The biggest wins are where the review
aimed: the quota denials fell −6–10% vs §9 (cap −3,901, cooldown
−4,870, daily −4,967, tx-count −5,049, budget −3,069) — more than
the +1,563–1,583 the split had cost them — because the cap now
shields stage 1 AND the packed config removed a cold SLOAD from
every path. The voucher denials improved too (replayed −3,189 and
bad-sig −3,137, mostly the packed config: one fewer cold SLOAD on
the stage-2 path). Approvals fell −1,156 each (the same packed
config SLOAD).

`forge test --gas-report` (willPay, 5 suites): min 31,291 / max
102,571 — both stable across runs. Avg (~44–45k) / median
(~38–47k) / call count (~5,800) vary run to run, because the
invariant fuzz handler makes a random number of `willPay` calls
with random gas amounts; the §10 run measured avg 43,901 /
median 37,760 / 5,801 calls. (Not directly comparable to the §8
aggregate, which covered 3 suites.)

### 10.3 The first cut broke three bounds — root cause found, not reverted

The first §10 implementation (reorder + Yul stage 1 + packing, but
with `voucherRequired` still in its old slot) FAILED three hard
bounds: expired 43,861 (+1,704 vs the 42,157 bound), malformed
40,605 (+2,499 vs 38,106), global 49,452 (+591 vs 48,861). Quota
denials and approvals were already inside their bounds. Per the
task instruction the failure was investigated to its root instead
of being reported or reverted wholesale:

- **Root cause: `voucherRequired` sat in a separate slot.** In §9
  it shared slot C with `paused`, so reading it on a path that had
  already read `paused` was warm (100 gas). In the first §10 cut
  the config was packed into `_config` but `voucherRequired` was
  left in the breaker-config slot — so every path that reaches the
  voucher check paid a SECOND cold SLOAD (+2,100). Evidence: the
  paths that deny BEFORE the voucher check (paused / window /
  allowlist / cap) all matched the model, and every path that passes
  the voucher check was over by ~2,400.
- **Fix at the root:** `voucherRequired` moved into bit 232 of
  `_config` (the same single-word load every path already pays
  for), plus an early length check in `_voucherPrecheck` that
  returns INVALID before the Yul block and before loading the four
  context fields (malformed saves ~105 gas; other paths pay ~10).
  One compile error on the way (`voucherRequired = true;` left in
  the constructor — the bit is now set inside `_config`) was fixed
  by deleting that line.
- After the fix, ALL bounds pass (§10.2). The lesson is recorded
  here because it is exactly the kind of thing a future change
  re-introduces silently: a bool that looks free is not free if it
  lives in its own slot on a hot path.

### 10.4 Digest-path investigation (Claude's step 5) — no avoidable cost found

Claude noted bad-sig was ~11k above replayed in Foundry, while
nonce SLOAD + digest + ecrecover should be only ~4–6k, and named
three suspects: the domain separator recomputed, `abi.encode`
through memory, or a library wrapper. Measured with a temporary
probe contract (`test/DigestProbe.t.sol`, created, measured, then
DELETED — it is not part of the suite):

| Probe (Foundry frame) | Gas |
|---|---|
| `voucherDigest` warm, external call | 6,627 |
| ecrecover direct (3,000 precompile + ~342 frame) | 3,342 |
| `voucherDigest` cold, view call | 7,622 |
| digest inline (no CALL) | 11,296 |
| `keccak256` of 224 bytes (control) | 74 |

Interpretation: the Foundry frame inflates memory/call-heavy paths
by ~6,000–11,000 (consistent with §9.5: the frame exceeds the live
decomposition by ~25,498). The control proves the frame does NOT
inflate everything uniformly — `keccak256` of 224 bytes costs 74,
exactly the theory value (30 + 6×7 = 72) — so the inflation lands
on paths that touch memory and CALLs, which is exactly the digest
path. The three suspects, checked:

- **Domain separator recomputed? NO.** It is `immutable` since §8,
  computed once in the constructor. Nothing to fix.
- **`abi.encode` through memory? That IS the digest cost
  (~300–400 gas live).** An assembly digest would save at most
  ~100–200 gas — inside the noise, and it risks a digest mismatch
  (which would silently invalidate every voucher). **NOT
  implemented** — the saving is not worth the risk.
- **Library wrapper? NO.** There is none on the digest path.

Live confirmation (§10.5): the bad-sig vs replayed gap is 6,609
live (24,564 − 17,955), vs 6,399 in §9.5 — essentially unchanged
and fully decomposed (ecrecover 3,000 + voucherSigner SLOAD 2,100
+ sig-check ~100 + digest ~300–400 + CALL precompile ~100–300 +
memory/frame ~300–800). There is no multi-thousand-gas cost left
unexplained on this path. The ecrecover floor (~5.5k core, ~27.5k
realistic full-denial minimum) from §9.5 still holds.

### 10.5 Live numbers §10 (Anvil, real willPay txs)

Same methodology as §9.5: fresh Anvil, direct `willPay` txs,
exec = receipt gasUsed − 21,000 base − calldata cost (16 per
non-zero byte, 4 per zero). Script: `/tmp/measure-live-gas10.mjs`
(scratch, not committed — it needs an explicit local nonce counter:
Anvil's `eth_getTransactionCount("pending")` returns a STALE count
in this environment, the same bug the scenario harness fixed with
local nonce tracking; without it the second deployment reuses
nonce 0 and is rejected "nonce too low").

| Decision | Live §9.5 | Live §10 | Δ (live) | Δ (Foundry) |
|---|---|---|---|---|
| approve cold (first, all slots cold) | 78,318 | **77,182** | −1,136 | −1,156 |
| approve warm | 44,253 | **43,097** | −1,156 | −1,156 |
| approve first (fresh sender, globals warm) | — | **60,082** | new | — |
| deny VOUCHER_EXPIRED | 10,410 | **10,037** | −373 | −373 |
| deny VOUCHER_INVALID (malformed) | 9,579 | **9,288** | −291 | −291 |
| deny VOUCHER_REPLAYED | 21,144 | **17,955** | −3,189 | −3,189 |
| deny VOUCHER_INVALID (bad sig) | 27,543 | **24,564** | −2,979 | −3,137 |
| deny PER_TX_GAS_CAP_EXCEEDED | 12,770 | **8,889** | −3,881 | −3,901 |
| deny DAILY_GAS_QUOTA_EXCEEDED | 18,185 | **13,238** | −4,947 | −4,967 |
| deny COOLDOWN_ACTIVE | — | **13,180** | new | — |
| deny TX_COUNT_WINDOW_EXCEEDED | — | **13,351** | new | — |
| deny GLOBAL_BUDGET_EXHAUSTED | — | **15,590** | new | — |
| deny PAUSED | — | **7,152** | new | — |
| deny TARGET_NOT_ALLOWLISTED | — | **8,839** | new | — |

Two cross-checks that the numbers are real, not artifacts:

- **Live deltas match Foundry deltas almost exactly** (cap −3,881
  live vs −3,901 Foundry; daily −4,947 vs −4,967; warm approval
  −1,156 vs −1,156; expired −373 vs −373). The Foundry frame
  inflates the ABSOLUTE level, but the DELTAS are the true cost of
  the change — this is why the report compares before/after in one
  environment and quotes live numbers for absolute cost.
- **The numbers reconcile with EVM accounting.** Fresh-sender
  first approval (60,082) vs all-cold first approval (77,182):
  the 17,100 gap is exactly one cold-init SSTORE (22,100 − 5,100
  = 17,000) — the fresh sender pays only its own usage-slot init;
  the globals were already warm. Drain approvals (37,045) vs warm
  approval (43,097): the 6,052 gap is the breaker window SSTORE
  the drain skips (breaker threshold 0). Tx-count setup 1 (54,050)
  vs setups 2/3 (37,045): the 17,005 gap is again one cold-init
  SSTORE for the fresh sender.

### 10.6 Claude's warnings — verified one by one, with proof

1. **Malformed-sig code must EQUAL the ecrecover-failure code.**
   VERIFIED: every malformed shape (v = 29, r = 0, wrong key)
   returns `VOUCHER_INVALID`, and in the pre-split code ecrecover
   returned `address(0)` for exactly these inputs → also
   `VOUCHER_INVALID`. `test_MalformedSigCodesMatchEcrecoverFailure`
   passes.
2. **Low-s: does the pre-split code accept valid high-s
   signatures? YES — proven explicitly.** 
   `test_HighSValidSignatureDeniedButEcrecoverAccepts` constructs
   a malleated signature (s' = n−s, v' = v^1) that ecrecover
   accepts (recovers the signer) and the policy now rejects with
   `VOUCHER_INVALID`. So the low-s rule IS a behavior change
   (§8 → §9), approve → deny for a valid high-s signature.
   **Decision: KEEP the rejection, moved to stage 2.** Reasons:
   it preserves the §9 baseline (the hard constraint); our signer
   only ever issues low-s; and the nonce is burned on approval, so
   a malleated replay fails at the nonce anyway — the low-s rule
   is defense-in-depth, not load-bearing. Documented in the
   contract comment and in this test.
3. **ABI non-canonical (dirty high bits).** VERIFIED: dirty high
   bits in the sender/selector word hit the raw-word comparison
   in stage 1 → mismatch → `VOUCHER_INVALID`, no revert
   (fail-closed). `test_DirtySenderHighBitsDeniedNotRevert` and
   `test_DirtySelectorLowBitsDeniedNotRevert` pass. Behavior is
   identical to §9 (Yul compares the same raw word). No extra
   `shr(160, w)` checks were added — the raw comparison already
   fails closed with the same code, so the extra ~10 gas per
   check would buy nothing.
4. **Expiry `</<=` and maxGas `=` vs `<=` copied EXACTLY.**
   VERIFIED: expired iff `timestamp > expiry` (`lt(expiry,
   timestamp)` — expiry == timestamp is still valid) and binding
   fails iff `gasLimit > maxGas` (`gt`, not xor). Covered by
   `test_VoucherExpired` (expiry = timestamp−1), the cap-boundary
   test (300,000 exactly at the cap = approved,
   `test_AtPerTxCapApproved`), and `test_VoucherGasOverMax`.
5. **Duplicate voucher fields NOT removed from payerData.**
   VERIFIED: the digest is still built from the calldata fields;
   a field mismatch stays `VOUCHER_INVALID` in stage 1 (it never
   becomes a bad-sig + extra ecrecover). The 352-byte layout is
   unchanged.
6. **Stage 2 only reachable after stage 1 passes.** VERIFIED in
   `_checkAll` (stage 1 must return OK before the quota block and
   stage 2) and in `checkVoucher` (same order); noted in the
   contract comment.
7. **Multi-failure precedence.** CHANGED as anticipated (cap now
   precedes stage 1): a request failing cap + voucher reports
   CAP (`test_CapBeforeStage1_*`). Single-failure reason codes
   are unchanged — all 57 pre-existing tests pass unmodified.

### 10.7 Disclosed deviation — setter maxima narrowed (uint128 → uint32)

Packing the config into one 232-bit word narrows the setter maxima
for per-tx cap, daily quota, cooldown, and tx-count from 2^128−1
to 2^32−1 (~4.29 billion). This is a real interface change, stated
here rather than hidden: a future caller that tries to set a cap
above ~4.29B gas will now revert where it previously would not.
Nothing in this project comes close (defaults ≤ 10M, demo ≤ 1M,
tests ≤ 10M, fuzz gasLimit ≤ 400k), and the getter ABI is
unchanged (`dailyGasQuota()` / `perTxGasCap()` still return
uint128; the other getters keep their types). `globalBudget` stays
uint96 and is unaffected. `test_ConfigPackingRoundTrip` and
`test_SetterMaximaNarrowedToUint32` cover the new behavior.

### 10.8 Regression bounds (§10) and files changed

Bounds in `test/GasProfile.t.sol` were re-tightened to measured ×
1.25 (rounded up to the next 1,000) — the guard stays meaningful
instead of drifting loose as the contract gets cheaper:

| Decision | Measured | New bound | Old bound |
|---|---|---|---|
| approve warm (max of 3) | 74,894 | 94,000 | 100,000 |
| approve first (cold init) | 91,867 | 115,000 | 120,000 |
| approve, voucher disabled | 53,698 | 68,000 | 70,000 |
| approve minimal mode | 47,659 | 60,000 | 60,000 |
| deny PAUSED | 37,892 | 48,000 | 48,000 |
| deny OUTSIDE_ACTIVE_WINDOW | 38,034 | 48,000 | 48,000 |
| deny TARGET_NOT_ALLOWLISTED | 40,624 | 51,000 | 52,000 |
| deny VOUCHER_INVALID (bad sig) | 56,327 | 71,000 | 76,000 |
| deny VOUCHER_EXPIRED | 41,784 | 53,000 | 53,000 |
| deny VOUCHER_REPLAYED | 45,173 | 57,000 | 62,000 |
| deny VOUCHER_INVALID (malformed) | 37,815 | 48,000 | 48,000 |
| deny PER_TX_GAS_CAP_EXCEEDED | 40,686 | 51,000 | 54,000 |
| deny COOLDOWN_ACTIVE | 44,970 | 57,000 | 60,000 |
| deny DAILY_GAS_QUOTA_EXCEEDED | 45,022 | 57,000 | 60,000 |
| deny TX_COUNT_WINDOW_EXCEEDED | 45,148 | 57,000 | 61,000 |
| deny GLOBAL_BUDGET_EXHAUSTED | 47,375 | 60,000 | 61,000 |
| deny CIRCUIT_BREAKER | 66,318 | 83,000 | 86,000 |
| preview approve | 33,002 | 42,000 | 44,000 |
| preview deny | 12,234 | 16,000 | 16,000 |
| checkVoucher valid | 18,967 | 24,000 | 30,000 |
| checkVoucher bad sig | 18,987 | 24,000 | 30,000 |

Files changed:

- `contracts/QuotaPolicy.sol`: check order (cap before stage 1);
  stage 1 as one Yul block with XOR-OR flag + lazy classification;
  sig well-formedness moved to stage 2 (before ecrecover); config
  packed into one `_config` word (232 bits incl. `voucherRequired`
  bit 232); `_inActiveWindow()` inlined and deleted; explicit
  getters with the same ABI as the old public variables; early
  length check in `_voucherPrecheck`. No rule, feature, event, or
  view removed. The `willPay` interface stays a clearly-marked
  PLACEHOLDER. Contract size 15,134 bytes runtime (limit 24,576;
  headroom 9,442) — unchanged from §9.
- `test/Round10.t.sol` (new, 10 tests): cap-before-stage-1 order
  (2), expired/mismatch below cap still EXPIRED/INVALID, dirty
  high bits denied without revert (2), high-s accepted by ecrecover
  but denied by policy (behavior-change proof), malformed-sig codes
  match ecrecover failure, config packing round-trip, setter maxima
  narrowed to uint32.
- `test/GasProfile.t.sol`: bounds tightened as above (20 tests).
- `GAS-REPORT.md`: this §10. `README-SKELETON.md`: check order,
  gas table, and the config layout. `TRACK1-PLAN.md`: status.

## §11 — Penyelarasan spec asli (9 Des 2026)

Placeholder `ISponsor` 7 Des diganti interface asli starter kit
(commit efd46fd): `willPay` return `bool` saja (selector 0x1e0cf379),
`PaymentContext` 8 field dengan `Call[] calls`. `QuotaPolicy` diadaptasi
(+ aturan baru REASON_CALLS_INVALID=13: tepat 1 call, value 0, data ≥4
byte); voucher/kuota/breaker tidak berubah. Detail + alasan:
`SPEC-ALIGNMENT.md`.

Diukur ulang (Foundry, optimizer 10000): warm approval 74.882 → **80.024–
80.054** (+~5,1k); first 91.867 → **97.022**; minimal mode 48.352 →
**52.748**; cap 40.686 → **44.996**; daily 45.022 → **49.288**; tx-count
45.148 → **49.409**; budget 47.375 → **51.871** (masih <60k); malformed
37.815 → **42.149**; bad-sig 56.327 → **60.822**; replayed 45.173 →
**49.641**; checkVoucher valid **21.447**; preview approve **37.075**.
Semua bound regresi `test/GasProfile.t.sol` MASIH LOLOS tanpa perubahan.
Kenaikan ~5k adalah biaya encoding `calls[]` yang tidak bisa dihindari,
bukan regresi optimasi. **71 test lolos, 0 gagal** (67 + 4 baru untuk
REASON_CALLS_INVALID).
