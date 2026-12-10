# Rencana Track 1 — Custom willPay Policy Contract

Status: DISETUJUI user (Track 1) + BUILD BERJALAN. Deadline challenge: 17 Des 2026.
UPDATE 9 Des 2026: spec asli sudah didapat (starter kit commit efd46fd) — kontrak + tes + harness
sudah diselaraskan ke interface `ISponsor` asli (willPay bool, selector 0x1e0cf379, `Call[]`).
**71 test Foundry lolos, 0 gagal.** Detail: `SPEC-ALIGNMENT.md`. Sisa: warmup Step 1, lalu
STOP — Step 2 menunggu email sponsorship-ready.
Sumber teknis: Notion resmi Pharos (7 Des 2026) + docs.pharos.xyz.
Riset dasar: `RESEARCH.md` di folder yang sama.

## Yang akan dibangun

### 1. Kontrak: `QuotaPolicy.sol` (willPay Policy Contract)

Kontrak sponsor yang memutuskan apakah sebuah transaksi boleh ditanggung gas-nya.
Sistem Pharos memanggil `willPay(PaymentContext)` sebelum menanggung gas; kontrak
ini menjawab boleh/tidak berdasarkan aturan kuota on-chain.

**Aturan kuota (inti submission — "prove quota protection on-chain"):**
1. **Kuota gas harian per sender** — tiap alamat max X gas per 24 jam.
2. **Cap gas per tx** — 1 tx tidak boleh minta gas di atas Y.
3. **Allowlist target** — hanya kontrak + function tertentu yang boleh disponsori
   (mis. cuma fungsi demo dApp kita).
4. **Budget global sponsor** — total gas yang mau ditanggung sponsor; habis = stop.
5. **Max tx per sender per jendela** — mis. max 10 sponsored tx per alamat per hari.
6. **Jendela aktif** — policy hanya berlaku dalam periode tertentu (opsional).

**Fitur pendukung:**
- State on-chain: pemakaian per sender (gas hari ini, jumlah tx, awal jendela),
  allowlist, caps, saldo sponsor.
- Admin (owner): atur caps/allowlist, isi/tarik dana sponsor, pause.
- **Event tiap keputusan:** `SponsorshipApproved` / `SponsorshipDenied` + kode
  alasan — jadi proteksi kuota bisa dibuktikan dari log on-chain, bukan cuma klaim.
- Aman: reentrancy-safe, test Foundry (unit + fork Atlantic).

### 2. Kontrak target demo: `DemoTarget.sol` (minimal)

Kontrak kecil yang dipanggil tx gasless — mis. counter / fungsi claim sederhana —
supaya tx gasless itu melakukan sesuatu yang kelihatan di explorer.
**Selaraskan dengan reference application resmi (Notion Step 2, user kirim
7 Des ~11:56 WIB): aplikasi referensi menerima bilangan bulat positif dengan
sukses; passing 0 memicu application-level revert.** Jadi DemoTarget dibikin
cerminan itu: fungsi terima `uint256 n` — sukses kalau n > 0, revert kalau
n == 0. Skenario 6 (app-level revert) tinggal passing 0 — persis perilaku
yang Notion deskripsikan, jadi bukti fee rule-nya nyambung dengan referensi.

### 3. Harness: CLI demo + skrip (Node.js + ethers/viem)

Skrip yang menjalankan 6 skenario berurutan dan mencetak laporan berisi tx hash.
Reviewer bisa menjalankan ulang skrip ini dengan akun fresh (itu cara mereka
mereproduksi submission). Track ini soal POLICY CONTRACT, jadi CLI hanya harness,
bukan produk utama.

**6 skenario bukti (boundary evidence):**
1. **Control tx** — Account B, tx biasa, gas dibayar sender (baseline; WAJIB di form).
2. **Gasless tx dalam kuota** — Account B, sponsored, sukses, gas ditanggung sponsor
   (WAJIB di form).
3. **Lewat kuota harian** — setelah kuota habis, sponsored tx berikutnya DITOLAK
   willPay (bukti batas #1).
4. **Lewat cap gas per tx** — tx minta gas di atas cap → DITOLAK (bukti #2).
5. **Target di luar allowlist** — sponsored tx ke kontrak sembarang → DITOLAK
   (bukti #3).
6. **App-level revert** — sponsored tx yang revert di logika aplikasi → tetap makan
   kuota + gas ditagih ke payer (membuktikan aturan fee dari Notion; bukti #4).

Tiap skenario = tx asli di Atlantic Testnet + hash + link explorer, didokumentasikan
di README (hasil yang diharapkan vs hasil aktual).

## Yang akan dihadirkan (deliverables)

1. **Repo GitHub publik** (user buat repo dari HP, Slamet push) + commit hash.
   Isi: `contracts/QuotaPolicy.sol`, `contracts/DemoTarget.sol`, `test/` (Foundry),
   `script/` (deploy, aktivasi, fund, demo CLI), `README.md`, `SUBMISSION.md`.
2. **Kontrak ter-deploy di Atlantic Testnet** (alamat + link explorer).
3. **Bukti on-chain:** hash control tx + gasless tx Account B + 4 tx boundary
   (semua dengan link atlantic.pharosscan.xyz).
4. **Jawaban form siap tempel:** nama/tim, track, repo URL + commit hash, deskripsi
   2–3 kalimat, daftar tx hash (di `SUBMISSION.md`).
5. **README reproduksi:** langkah persis supaya reviewer bisa mengulang dengan
   akun fresh (alamat, perintah, urutan skenario).
6. Opsional (tidak diminta form): rekaman layar singkat demo CLI.

## Urutan kerja

0. **Verifikasi dulu sebelum coding:** tanda tangan persis `willPay` + 8 field
   `PaymentContext` + Quickstart/sponsor contract contoh dari docs/Notion.
   (Notion text crawl cuma dapat 74 baris; detail interface belum kebaca.)
1. User registrasi dari HP (form registrasi) → dapat address pack A/B/C.
2. Slamet build + test lokal (Foundry).
3. Deploy ke Atlantic → aktivasi alamat → isi dana sponsor → jalankan 6 skenario →
   kumpulkan hash.
4. Tulis README + jawaban submission.
5. User submit form dari HP (jawaban sudah disiapkan).

## Yang bikin projek kito beda

Ide dasar sponsorship itu fitur Pharos sendiri — jadi bedanyo bukan ide baru,
tapi ketelitian + kelengkapan bukti + gampang direproduksi:
1. **Bukti batas lengkap, bukan cuma happy path** — 6 skenario termasuk penolakan
   + revert-makan-kuota. Notion sendiri bilang test harus nunjukin perbedaan itu
   dengan jelas; kebanyakan peserta cuma nunjukin tx gasless yang sukses.
2. **Kuota berlapis (5–6 aturan), bukan 1 cap** — kebanyakan bakal bikin 1 aturan
   simpel (allowlist doang / budget doang).
3. **Tiap keputusan tercatat on-chain pakai kode alasan** — juri bisa verifikasi
   dari log tanpa percaya README.
4. **Reproduksi 1 perintah** — CLI yang juri bisa jalanin ulang pakai akun fresh.
   Cara review mereka memang reproduksi pakai akun fresh.
5. **Aturan fee yang halus (revert tetap makan kuota)** — jebakan yang kebanyakan
   bakal kelewat; kita justru nunjukin itu sebagai bukti.

## Soal pakai ulang kerjaan kuantum Kaggle (Google Quantum AI)

**Tidak bisa dipakai langsung.** Kerjaan kuantum itu sirkuit kuantum (3 tugas:
fusi, optimasi, kimia; DQI terverifikasi 306.423.123.329,59) — bukan kode yang
bisa jalan di EVM. willPay itu kontrak Solidity; sirkuit kuantum tidak bisa
di-deploy ke Pharos dan tidak bisa mengimplementasikan logika sponsorship gas.
**Yang kepakai cuma metodenya:** verifikasi ketat pakai verifier resmi, uji batas
(invsqrt/dfthcsos lolos mepet di limit), bukti yang bisa direproduksi — disiplin
yang sama persis dengan yang diminta challenge ini (reviewer reproduksi pakai
akun fresh + verifikasi boundary evidence).

- 1 submission = 1 track (form radio). Tidak ada submit 3x dari 1 akun.
- Timeline Notion: hari 1–2 warmup, 3–7 build/test, 8–9 cutoff + review,
  hari 10 hasil. Target submit aman: 15–16 Des 2026.
- Biaya: $0 (testnet + faucet; PHRS testnet gratis).

## Soal keamanan kuantum hybrid (diputuskan 7 Des)

**TIDAK dipakai di kontrak.** Alasan:
- EVM tidak punya precompile untuk ML-DSA/ML-KEM; verifikasi PQ di Solidity
  murni gas-nya sangat besar (melewati limit) dan justru menghabiskan kuota
  sponsor — kebalikan dari tujuan challenge.
- Ancaman kuantum (bobol ECDSA) adalah ancaman buat seluruh chain, bukan yang
  bisa diperbaiki satu kontrak policy.
- Keamanan willPay yang dinilai juri adalah keamanan EKONOMI: kuota, allowlist,
  budget, transparansi event — bukan tanda tangan kuantum.
- Toolkit PQC hybrid (ML-KEM/ML-DSA) tetap di jalurnya sendiri (toolkit PQC,
  pantau grant Binance); bukan di kontrak EVM ini.
- Sentuhan kuantum yang jujur di submission: catatan di README bagian security
  considerations bahwa desain policy siap kalau Pharos nanti menambah auth PQ
  (KYA di roadmap) — future work, bukan klaim.

## Update dari pembacaan Notion penuh (7 Des, browser task)

- **Pembagian hadiah PASTI:** Juara 1 = 500 PROS, 2 = 400, 3 = 300, 4 = 200,
  5 = 100 (total 1.500). Nilai ≈ $290 / $232 / $174 / $116 / $58 (PROS $0,58).
- **⚠️ Payout belum jelas:** hadiah dinyatakan cuma "1.500 PROS" — TIDAK ADA
  pernyataan resmi mainnet/testnet di Notion/pengumuman/form. Konteks condong
  mainnet (PROS token beredar berharga ~$0,57; gas testnet = PHRS) tapi BUKAN
  konfirmasi. Klarifikasi ke Prosperity (Discord/Telegram) SEBELUM kerja berat.
  (KOREKSI 7 Des ~11:54 WIB: kutipan "paid in PROS on Pharos Testnet" dari
  bacaan pertama TIDAK ditemukan lagi — anggap TIDAK TERVERIFIKASI.)
- **Satu submission per peserta (final):** strategi 3x submit DIBATALKAN.
  "Creating extra wallets earns no credit."
- **Kriteria juri (3):** practical engineering value, boundary verification,
  reproducibility. Rencana ini (6 skenario + CLI 1 perintah) kena tepat ke
  kriteria 2 dan 3.
- **Repo Quickstart 404 (tidak publik, dicek 3x 7 Des):**
  github.com/Prosperity-Protocol/gasless; halaman organisasi
  github.com/Prosperity-Protocol juga 404. Notion TIDAK me-link repo GitHub
  sama sekali — "quickstart"-nya Notion itu sendiri. TIDAK ADA ISponsor.sol
  atau file apa pun di Discord. willPay(PaymentContext) -> (bool, uint256)
  diketahui dari Notion, TAPI nama field PaymentContext (8 field) + signature
  persis BELUM terverifikasi. Blocker coding sampai akses didapat (tanya ke
  tim Prosperity di Discord/Telegram). (KOREKSI: daftar file README /
  BasicSponsor.sol / ISponsor.sol dari bacaan pertama tidak ditemukan lagi —
  jangan dipakai.)
- **Aktivasi:** alamat harus diaktivasi sekali on-chain ("Activate once, run
  gasless afterwards"); cara persisnya tidak dijelaskan di sumber yang dibaca.
  Portal https://gasless.pharos.network/ TIDAK BISA DIAKSES (DNS gagal) dan
  TIDAK disebut di Notion/pengumuman — JANGAN dipakai. Warmup: cek aktivasi,
  kirim 1 sponsored tx valid lewat permissionlessFaucetSponsor, kirim 1 request
  yang sengaja ditolak, bandingkan receipt/saldo. Sponsor challenge: warmup
  0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356,
  core 0x78e4F60a08118F57b63f063bAC296cC38a4adA66.
- **Kuota challenge:** jumlahnya TIDAK DISEBUT di Notion/Discord — Notion cuma
  bilang kuota "fixed for the round, with no dynamic top-ups or resets".
  Angka 350 PHRS (200+50+100) dari bacaan pertama TIDAK TERVERIFIKASI.
  Cap policy kito sendiri tetap diset RENDAH supaya boundary gampang didemokan
  tanpa menghabiskan kuota akun A/B/C (jumlahnya belum diketahui).
- **Timeline (Notion, berbasis hari):** Days 1–2 launch & warmup; Days 3–7
  build & test + rolling FAQ; Days 8–9 submission cutoff + independent review;
  Day 10 results/feedback. Tutup 17 Des. TIDAK ADA AMA 8 Des (dicari di
  Discord: tidak ada), TIDAK ADA tanggal pemenang di Notion. (KOREKSI: klaim
  "AMA 8 Des / warmup berakhir 10 Des / progress check 12 & 15 Des / pemenang
  19 Des" dari bacaan pertama tidak ditemukan lagi — jangan dipakai.)
- **Yang disubmit (§7 Notion):** link repo GitHub + alamat kontrak ter-deploy +
  demo video ATAU link dApp + penjelasan jelas. Form Google tidak punya field
  video — siapkan video demo singkat juga, link taruh di README + sebut di
  deskripsi form.
- **Aturan bukti (§5):** dukung temuan dengan saldo sender, tx hash, log on-chain.
  Jangan klaim sukses dari tx yang revert. Jangan hitung tx sebagai gasless kalau
  gas-nya dibayar akun selain sponsor. Jangan hitung tx revert sebagai sukses.

## Putaran review 2 — DITUNDA (user 7 Des ~12:36 WIB: "Matangke dulu be met seluruh nyo baru liat lagi ado dak yang biso di upgrade")

Jangan tambah sekarang. Selesaikan dulu: kerangka + 5 upgrade putaran 1
(voucher EIP-712, cooldown, circuit breaker, view kuota, skenario micro-pool).
Habis itu review lagi. Kandidat upgrade putaran 2:
1. Kuota bertingkat per grup sender (partner terpercaya vs user baru).
2. Kuota harian per fungsi/selector.
3. ✅ Laporan gas + optimasi gas (sponsor yang bayar gas) — SELESAI 7 Des ~15:00 WIB (`GAS-REPORT.md`; warm approval 157k → 81.710).
4. ✅ Test invariant/fuzz (total approved tidak pernah lewati budget, dst) — SELESAI 7 Des ~15:00 WIB (`test/Invariants.t.sol`; 4 invariant, 256×64).
5. ✅ Threat model singkat (apa yang distop / di luar scope) — SELESAI 7 Des ~15:00 WIB (`THREAT-MODEL.md`).
6. ~~Demo UI mini (halaman web kecil buat reviewer coba tx gasless) — setelah deploy.~~ **DICORET (user 7 Des ~14:04 WIB): Track 1 TIDAK disuruh bikin web — syaratnya cuma repo + README + script verifikasi + hash on-chain (+ video demo singkat sebagai pelengkap). Demo UI bukan syarat, jangan dibuat.**

## Perkuat 7 skenario + tambal cacat (user 7 Des ~13:38 WIB: "Yosudah perkuat galo, habis tuh di tambal yang cacat nyo")

Perkuat GALO (bukan nambah): tiap batas diuji dua arah (bawah lolos, atas
ditolak) + saldo sebelum/sesudah + kode alasan; control B vs A; kuota 0 lalu
sender segar lolos; allowlist dua arah + admin-add; pasangan skenario 3 vs 6
(aturan fee dua arah); micro-pool diperbesar + live 3-4 sender; laporan JSON
per skenario. Tambal cacat: kuota — cap rendah + urutan demo (sukses dulu,
cadangan kuota) + estimasi kuota sebelum live run; waktu — 1 perintah;
harness — uji end-to-end di fork Anvil lokal dulu + self-check; reviewer —
tabel skenario + skema JSON di README; micro-pool live — assert TOTAL, bukan
timing. Status: subagent kedua dikirim 13:38 WIB.

## Putaran 2 — DISETUJUI 3, 4, 5 (user 7 Des ~14:07 WIB: "Hajaar 345 itu")

#1 (kuota bertingkat) + #2 (kuota per fungsi) TIDAK disetujui — nambah gas
kontrak, user khawatir karno gas sekarang saja sudah lumayan (willPay median
~107k, max ~258k di test 14:06 WIB; cap per-tx 150k). #3 (laporan gas +
optimasi), #4 (invariant/fuzz), #5 (threat model) DISETUJUI — ketiganya dak
nambah gas kontrak. Subagent ketiga dikirim 14:07 WIB. Demo UI sudah dicoret
(user 14:04 WIB: Track 1 dak disuruh bikin web).

### ✅ SELESAI 7 Des ~15:00 WIB — #3, #4, #5 (semua test hijau: 54 test, 0 gagal)

**#3 Laporan gas + optimasi — SELESAI.** File: `GAS-REPORT.md` (+
`test/GasProfile.t.sol`, 18 test batas regresi). Optimasi di
`contracts/QuotaPolicy.sol`: hapus `nonReentrant` dari willPay; inline
cek cooldown + decode voucher; `DOMAIN_SEPARATOR` jadi immutable; `Usage`
+ breaker + config dipack (4 slot config dari 9); nonce voucher jadi
bitmap 256-per-slot; `_checkAll` kembalikan struct `Decision` (tanpa
baca ulang storage); **optimizer ON (1000 runs)** di `foundry.toml`
(keputusan: warm approval 91.810 tanpa optimizer → 82.035 di 200 runs →
81.710 di 1000 runs). Hasil: warm approval **157k → 81.710 (−48%)**;
first approval **228.667 → 98.695 (−57%)**; median forge gas-report
**107.161 → 75.075 (−30%)**; max **258.407 → 126.686 (−51%)**.
Live (Anvil, ground truth): approval steady-state **~76.169**/tx,
first approval **127.130**/tx. Deploy size QuotaPolicy 21.921 →
**12.668 byte**. Cap default baru: **daily 1.000.000 / per-tx 300.000 /
budget 10.000.000** (alasan di `GAS-REPORT.md` §6 — cap per-tx lama
150k nyaris sama dengan biaya willPay sendiri). Deploy demo tetap
pin cap RENDAH (200k/150k/1M) supaya proof run 390k tetap irit.
Harness catat `gasUsed` per skenario di JSON report.

**#4 Invariant/fuzz — SELESAI.** File: `test/Invariants.t.sol`
(handler + 4 invariant). Config: **256 runs × depth 64** (16.384
panggilan handler), `fail_on_revert = true`. Terbukti: (a) total
approved ≤ budget global; (b) pemakaian per-sender ≤ kuota harian;
(c) tx approved ≤ cap per-tx; (d) request ditolak dak ubah state
(dicek per panggilan di handler — nonce voucher hangus cuma di
approval); (e) jumlah pemakaian per-sender == `globalGasUsed`;
(f) cooldown dihormati (dicek per approval di handler). Catatan scope:
total warp waktu dibatasi 12 jam (supaya window harian 24 jam dak
pernah reset — itu yang bikin (e) bermakna); breaker dimatikan
(threshold 0) supaya dak pause di tengah run. Coverage diverifikasi:
drive langsung 40 panggilan → 21 approval, ghost total 617.021 ==
`globalGasUsed` on-chain.

**#5 Threat model — SELESAI.** File: `THREAT-MODEL.md`. Isinya: yang
dilawan (drain kuota 1 sender, griefing via revert spam, replay
voucher, sponsor bangkrut/budget habis, bypass allowlist,
front-running) + yang DAK dilawan / di luar scope (quantum/ECDSA
break — masalah seluruh chain; masalah level protokol; owner key
kena bobol — owner dipercaya, tanpa timelock/multisig; dak pakai
oracle jadi dak ado risiko oracle) + risiko sisa (manajemen kunci
signer voucher, semantik `amount` masih placeholder, belum diaudit).

## Ronde minimasi gas — SETELAH 3,4,5 (user 7 Des ~14:09 WIB: "Jadike dulu 345 itu, kalo sudah baru usahake perkecil lagi gas nyo ke 0")

Urutan: selesaikan dulu #3 (laporan gas + optimasi), #4 (invariant/fuzz),
#5 (threat model) — subagent ketiga sudah jalan. Habis itu ronde khusus
minimasi gas: kejar willPay sekecil mungkin ("ke 0" sebagai arah, bukan
angka harfiah — willPay yang nulis state on-chain TIDAK BISA 0 gas persis;
hukum chain: tiap SSTORE/komputasi makan gas; yang 0 gas cuma
previewWillPay read-only kalau dipanggil off-chain). Target ronde ini:
turunkan warm-call willPay semurah mungkin (packing storage, kurangi
SSTORE, cache, fitur berat opsional/mati default) + ukur ulang + catat
floor-nya (biaya minimum yang tidak bisa dihindari: tulis pemakaian +
aturan wajib).

## Minimization round — SELESAI (7 Des 2026, perintah user ~14:09 WIB:
## "Jadike dulu 345 itu, kalo sudah baru usahake perkecil lagi gas nyo ke 0")

Dilakukan SETELAH putaran 2 (#3, #4, #5) selesai. Hasil (terverifikasi):
- Warm approval 81,710 -> 76,606 Foundry (-6,2%); live steady-state
  76,169 -> 70,738 Anvil (-7,1%); live first approval 127,130 -> 104,724
  (-17,6%, sebagian besar karena globalGasUsed tidak lagi init SSTORE).
- Denial kuota -20% (cap/cooldown/kuota/tx-count/budget); denial voucher
  NAIK +12-14% (tradeoff sadar: voucher dicek belakangan — lihat GAS-REPORT §8.4).
- Minimal mode (voucher off + cooldown 0 + breaker off): 48,352 Foundry.
  TIDAK ada flag minimalMode baru — 3 toggle yang ada sudah membentuknya.
- FLOOR terukur (live, fitur penuh): ~70,7k steady-state — base tx 21k +
  calldata ~4,7k + 4 SSTORE 20k + 8 SLOAD 16,8k + ecrecover 3k + event ~2k
  + decode ~3,2k. Nol literal mustahil untuk willPay yang mengubah state.
- 55 test lolos (54 + 1 test minimal-mode baru), harness 7/7 lolos.
- Optimizer runs 1000 -> 10000 (diukur: 200/1000/10000/50000/100000).
- Caps TIDAK berubah (lebih longgar sekarang). Tiered quota + per-function
  quota TETAP tidak dibuat (tidak disetujui user).

## Solusi penolakan voucher lebih murah — SELESAI (7 Des ~15:50 WIB)

Fokus cari + bikin solusinyo dulu, bukan bahas cacatnyo. Pendekatan utama:
pecah cek voucher dua tahap (cek murah dulu: expiry + field match, tanpa
storage/ecrecover; baru kuota; baru nonce + ecrecover). Hasil
(terverifikasi, lihat GAS-REPORT.md §9):
- Expired 51,500 → **42,157** (−18,1%); malformed 46,534 → **38,106**
  (−18,1%); replayed 49,228 → **48,362** (−1,8%); bad-sig 60,049 →
  **59,464** (−1,0%). Warm approval 76,606 → **76,038** (−0,7%).
- Penolakan kuota NAIK +3,2–3,7% (+1,563–1,583) — harga split-nya;
  tetap −19% vs sebelum minimasi (§4). Biseksi + alasan ada di §9.3.
- Review Claude dilipat: pre-check sig murah di stage 1 (v/r/s/n low-s,
  +240 gas, tutup lubang malleability high-s); `checkVoucher` view
  (preflight relayer, jalur kode samo dgn willPay); nonce TETAP stage 2
  (diukur: stage 1 bikin replayed −8,252 tapi kuota +2,248); urutan
  voucher-dulu (ecrecover sebelum kuota) DIUKUR + DITOLAK (kuota +9,030).
- Profil live (Anvil, tx beneran): bad-sig **27,543** gas exec vs
  59,464 Foundry — ~32k adalah inflasi test-env Foundry, bukan biaya
  beneran (dekomposisi opcode cocok ±40 gas; §9.5). Floor ecrecover +
  nonce + digest ≈ 5,5k; minimum realistis denial bad-sig ~27,5k.
- **57 test lolos** (55 + checkVoucher + gas checkVoucher baru),
  0 gagal; harness 7/7 lolos, total kuota tetap 390,000
  (A=200,000; B=190,000). Bounds gas: expired <53k, malformed <48k
  (diperketat dari <65k/<58k).

## Ronde review Claude — penolakan kuota balik ke §8 atau lebih murah — SELESAI (7 Des ~16:00 WIB)

§9.3 ninggalke flag jujur: split dua tahap bikin penolakan kuota NAIK
+3,2–3,7% dari §8 (cap 43.004 → 44.587), meleset dari batas keras tugas
("penolakan kuota di atau di bawah §8") sekitar 3,3%. Review kedua
Claude (7 Des ~15:39 WIB) kasih 4 perubahan; galo diimplementasi +
diukur. **Semua batas keras TERCAPAI** (lihat GAS-REPORT.md §10):
- Urutan baru: paused → window → allowlist → **per-tx cap** → stage 1 →
  usage SLOADs (cooldown, daily, tx-count, global) → stage 2 → breaker → OK.
- Stage 1 jadi SATU blok Yul (flag XOR-OR, branch sekali, klasifikasi
  malas); cek v/r/s/low-s pindah ke stage 2 (sebelum ecrecover).
- Config dipack jadi SATU word `_config` (232 bit, `voucherRequired`
  bit 232); getter ABI TETAP samo.
- Hasil Foundry: warm approval 76.038 → **74.882**; first 93.023 →
  **91.867**; expired 42.157 → **41.784**; malformed 38.106 → **37.815**;
  replayed 48.362 → **45.173**; bad-sig 59.464 → **56.327**; cap 44.587 →
  **40.686** (−5,4% vs §8); cooldown 49.840 → **44.970** (−6,8% vs §8);
  daily 49.989 → **45.022** (−7,0% vs §8); tx-count 50.197 → **45.148**
  (−7,2% vs §8); budget 50.444 → **47.375** (−3,0% vs §8).
- Live (Anvil, tx beneran): approve warm 44.253 → **43.097**; first
  78.318 → **77.182**; bad-sig 27.543 → **24.564**; expired 10.410 →
  **10.037**; malformed 9.579 → **9.288**; replayed 21.144 → **17.955**;
  cap 12.770 → **8.889**; daily 18.185 → **13.238**. Delta live cocok
  dgn delta Foundry (cap −3.881 vs −3.901; daily −4.947 vs −4.967).
- Potongan pertama MELANGGAR 3 batas (expired +1.704, malformed +2.499,
  global +591) — diselidiki akarnya, BUKAN di-revert: `voucherRequired`
  duduk di slot breaker-config terpisah (cold SLOAD kedua, +2.100).
  Perbaikan akar: masuk bit 232 `_config` + early length-check.
- Jalur digest diselidiki (probe sementara, sudah dihapus): TIDAK ado
  biaya yang biso dihindari secara substansial — domain separator
  immutable sejak §8 (dak dihitung ulang); `abi.encode` = biaya digest
  itu sendiri (~300–400 gas live); assembly digest hemat maks ~100–200
  gas, risiko mismatch digest dak sebanding — TIDAK diambil. Gap live
  bad-sig vs replayed 6.609 (dulu 6.399), terdekomposisi penuh.
- Peringatan Claude diverifikasi satu per satu (GAS-REPORT.md §10.6):
  kode malformed sig SAMO dgn gagal ecrecover (VOUCHER_INVALID);
  **low-s = perubahan perilaku §8→§9 TERBUKTI** (ecrecover nerimo
  high-s yang dimaleasi, policy nolak) — DIPERTAHANKAN (signer kito
  cuma keluarin low-s; nonce dibakar pas approval); dirty high bits
  fail-closed tanpa revert; batas expiry/maxGas disalin persis; field
  duplikat voucher dak dihapus; stage 2 cuma sesudah stage 1 lolos.
- Penyimpangan yang diungkapkan: maxima setter menyempit 2^128−1 →
  2^32−1 (~4,29 miliar) buat cap/kuota/cooldown/tx-count; semua nilai
  yang dipakai muat (default ≤10M, demo ≤1M); getter ABI dak berubah.
- **67 test lolos** (57 + 10 baru `test/Round10.t.sol`), 0 gagal;
  `forge test --isolate` angkanyo IDENTIK; harness 7/7 lolos, total
  kuota tetap 390.000 (A=200.000; B=190.000). Bounds gas diperketat
  galo ke measured × 1,25 (warm <94k, first <115k, bad-sig <71k,
  replayed <57k, cap <51k, cooldown/daily/tx-count <57k, budget <60k,
  checkVoucher <24k).
