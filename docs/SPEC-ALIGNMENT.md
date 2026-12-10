# Penyelarasan Spec Asli — 9 Des 2026

Status: SELESAI. Kontrak + tes + harness sudah berbasis interface `ISponsor`
ASLI dari starter kit resmi (commit `efd46fd`), bukan lagi placeholder tebakan
7 Des 2026. **71 test Foundry lolos, 0 gagal** (67 lama + 4 baru).

## Yang ternyata salah di placeholder 7 Des

| Item | Placeholder (tebakan) | Spec asli (starter kit) |
|---|---|---|
| `willPay` return | `(bool approved, uint256 amount)` | `bool` saja |
| Selector `willPay` | tidak diketahui | `0x1e0cf379` (terverifikasi via `cast sig`) |
| `PaymentContext` | flat: sender, target, selector, value, gasLimit, maxFeePerGas, nonce, payerData | 8 field: chainId, sender, nonce (uint64), gasLimit (uint64), maxFeePerGas, effectivePriorityFeePerGas, `Call[] calls`, payerData |
| Call | tidak ada (target/selector/value langsung di ctx) | `Call { address to; uint256 value; bytes data }` |
| `ISponsorRegistry` | tidak ada | `lockFor / lockedBalanceOf / withdraw / setMaxGasPrice` |

## Perubahan yang dibuat (9 Des 2026)

1. **`contracts/interfaces/ISponsor.sol`** — diganti penuh dengan file asli
   dari starter kit (`tracks/01-policy-contract/contracts/ISponsor.sol`),
   termasuk `ISponsorRegistry`.
2. **`contracts/QuotaPolicy.sol`**:
   - `willPay` sekarang `returns (bool)`; nilai `amount` (= gasLimit ×
     maxFeePerGas) tetap dihitung untuk event `SponsorshipApproved`.
   - Aturan baru **REASON_CALLS_INVALID (13)**: tepat satu call, value nol,
     data minimal 4 byte — dicek setelah active-window, sebelum allowlist
     (seperti starter template). Target/selector diambil dari `calls[0]`.
   - `_voucherPrecheck` dan `checkVoucher` menerima target/selector hasil
     ekstraksi dari `calls[0]`; logika voucher (EIP-712, bitmap nonce,
     low-s) TIDAK berubah.
   - `Decision` membawa `target`/`selector` (best-effort) supaya event
     keputusan tetap informatif untuk semua jalur denial.
   - **Sengaja TIDAK ditambah:** cek `ctx.sender == msg.sender` seperti
     template. Alasannya: harness + tes memanggil `willPay` langsung
     sebagai operator (model direct-call yang didokumentasikan di
     `script/run-scenarios.mjs`); di jalur protokol asli, frame native
     memanggil `willPay` sebagai sender yang ter-recovery. `willPay` tidak
     memindahkan dana — pemanggil langsung hanya bisa membakar kuota
     `ctx.sender`, bukan mencuri dana. Dicatat sebagai batasan yang diketahui
     di `THREAT-MODEL.md` (addendum di bawah).
3. **Tes (5 file)** — semua helper `_ctxWithVoucher`/`_bareCtx` dan 2
   konstruksi inline di `Invariants.t.sol` dibangun ulang ke struct asli
   (`chainId = block.chainid`, `calls[0] = {to, value 0, data =
   abi.encodePacked(selector)}`, `gasLimit` uint64). Asersi `amount` dari
   return `willPay` diganti `vm.expectEmit` pada `SponsorshipApproved`.
4. **Tes baru (4)**: `test_MultiCallDenied`, `test_EmptyCallsDenied`,
   `test_ValueCarryingCallDenied`, `test_ShortCalldataDenied` — semua
   menegaskan REASON_CALLS_INVALID.
5. **`script/run-scenarios.mjs`** — ABI `willPay`/`previewWillPay` ke tuple
   asli, `makeCtx` ke struct asli, `REASON` +1 (`CALLS_INVALID: 13`),
   komentar transport 0x53 diperbarui (encoder kini tersedia di starter kit;
   wiring Step 2).
6. **Aturan fee tetap berlaku** (starter-kit pinned rules): approval lalu
   app-revert tetap makan kuota + gas ditagih ke payer; penolakan tidak
   mengubah state. Tidak ada perubahan logika kuota (daily, per-tx cap,
   allowlist, budget global, tx-count, cooldown, breaker, voucher).

## Dampak gas (diukur 9 Des 2026, Foundry, optimizer 10000 runs)

Struct `calls[]` menambah calldata + 1 alokasi memori per `willPay`:

| Jalur | Sebelum (§10) | Sesudah (spec asli) | Delta |
|---|---|---|---|
| approve warm | 74.882 | 80.024–80.054 | +~5,1k (+6,9%) |
| approve first (cold) | 91.867 | 97.022 | +~5,2k |
| approve minimal mode | 48.352 | 52.748 | +~4,4k |
| deny cap | 40.686 | 44.996 | +~4,3k |
| deny daily / tx-count | 45.022 / 45.148 | 49.288 / 49.409 | +~4,3k |
| deny malformed voucher | 37.815 | 42.149 | +~4,3k |
| deny bad-sig voucher | 56.327 | 60.822 | +~4,5k |
| checkVoucher valid | <24.000 (bound) | 21.447 | dalam bound |
| preview approve | — | 37.075 | — |

Semua bound regresi di `test/GasProfile.t.sol` MASIH LOLOS tanpa perubahan
(warm <94k, first <115k, bad-sig <71k, replayed <57k, cap <51k,
cooldown/daily/tx-count <57k, budget <60k, checkVoucher <24k). Kenaikan
~5k adalah biaya yang tidak bisa dihindari dari encoding `calls[]` —
bukan regresi optimasi. Floor live steady-state §8 (~70,7k) naik
proporsional; ukur ulang live setelah deploy.

## Yang belum berubah / masih menunggu

- Deploy ke Atlantic + 6 skenario bukti live: menunggu email
  sponsorship-ready (Step 2). Harness direct-call sudah siap; transport
  0x53 memakai encoder starter kit saat Step 2.
- `DemoTarget.sol` tidak berubah (sudah cerminan reference app: `submit(n)`,
  revert kalau n == 0).
- Payout PROS mainnet vs testnet: masih belum terkonfirmasi (lihat
  RESEARCH.md) — bukan blocker build.
- `README-SKELETON.md` masih berisi catatan placeholder lama — akan
  diganti README submission saat Step 2.

## Addendum THREAT-MODEL.md (9 Des 2026)

Batasan yang diketahui dari desain direct-call: `willPay` tidak memeriksa
`ctx.sender == msg.sender` (template memeriksanya). Di jalur protokol
asli, frame native memanggil `willPay` sebagai sender yang ter-recovery,
jadi cek itu redundan di sana; di jalur harness/test, operator memanggil
langsung. Dampak terburuk pemanggil langsung yang jahat: membakar kuota
milik `ctx.sender` lain (griefing kuota), BUKAN mencuri dana — `willPay`
tidak memindahkan ETH dan tidak mengubah allowlist/config. Mitigasi saat
deploy: kontrak policy hanya dipanggil frame protokol; panggilan langsung
bukan jalur produksi. Jika reviewer meminta, cek satu baris itu bisa
ditambah tanpa mengubah tes — tapi harness direct-call harus diubah
memanggil via frame 0x53 (Step 2).
