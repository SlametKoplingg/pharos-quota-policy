# Submission Boundary & Fee Attribution Proof

- **Environment**: Pharos Atlantic Testnet (Chain ID `688689`)
- **Secret Scan**: Passed configured-key and assignment checks
- **Attribution Method**: Per-transaction `0x53` envelope, `receipt.gasUsed * effectiveGasPrice`, sender balance delta, and decoded Payer policy logs (independent of shared Vault balance noise).

## Confirmed On-Chain Transactions

| Step / Boundary | Type | Receipt Status | Sender | Actual Gas Fee | Fee Bearer | Explorer Link |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `warmup-1-valid-sponsored-tx` | `0x53` | SUCCESS (0x1) | `0x1e7c9953...` | `undefined PROS` | Payer (0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356) via SponsorRegistry | [0x45a72a745a...](https://atlantic.pharosscan.xyz/tx/0x45a72a745a5a3c2b06afc7c15cd150ba160192dc29770386403afbaa4343363f) |
| `warmup-2-over-quota-rejection` | `0x53` | SUCCESS (0x1) | `0x1e7c9953...` | `undefined PROS` | Payer (0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356) via SponsorRegistry | [0x5fc7e39c4e...](https://atlantic.pharosscan.xyz/tx/0x5fc7e39c4e39f31c1e0172efb7f3f6bd97cc43e9cdd56027fb64a6f3641b3eeb) |
| `01-identity-and-call-isolation/cSpoofAttempt` | `0x53` | REVERTED (0x0) | `0xDc2A88eF...` | `0.00002912 PROS` | Sender (0xDc2A88eFEfabd4E47f74B50B74ADB2BC93e44161) | [0x72413729c2...](https://atlantic.pharosscan.xyz/tx/0x72413729c24849c75282fe739888757d3b9226a21d8d5fac0dd9900ab1137c7f) |
| `01-identity-and-call-isolation/aTamperAttempt` | `0x53` | REVERTED (0x0) | `0xEed3Cad7...` | `0.000027399 PROS` | Sender (0xEed3Cad7beB9F88191Ed31E11fB42ebfe74Fe2eD) | [0x48ce897779...](https://atlantic.pharosscan.xyz/tx/0x48ce89777944af771abf194af727f7cd98bfa2ddee04c24793671671670b8475) |
| `01-identity-and-call-isolation/bControlAttempt` | `0x53` | SUCCESS (0x1) | `0x7ccB6910...` | `0.000034266 PROS` | Payer (0xfa219F1493D5ee63cEbC266327E40F0A299D431B) via SponsorRegistry | [0x22f9533d09...](https://atlantic.pharosscan.xyz/tx/0x22f9533d091adf38c41d6dfc22a6ee739de40f16660753d7af7d9c54324b0b26) |
| `02-revert-and-ledger-forensics/aRevertStep` | `0x53` | REVERTED (0x0) | `0xEed3Cad7...` | `0.000034233 PROS` | Payer (0xfa219F1493D5ee63cEbC266327E40F0A299D431B) via SponsorRegistry | [0x1f4d43adb7...](https://atlantic.pharosscan.xyz/tx/0x1f4d43adb7c5f867b92f945e25fc049959e0b5b700fe331a2e367c21a6afdab7) |
| `02-revert-and-ledger-forensics/aDirectWillPayStep` | `0x2` | SUCCESS (0x1) | `0xEed3Cad7...` | `0.00002995 PROS` | Sender (0xEed3Cad7beB9F88191Ed31E11fB42ebfe74Fe2eD) | [0xd985e56bb1...](https://atlantic.pharosscan.xyz/tx/0xd985e56bb11eca46b3a264a06593196af8a9cdf18283a9898662d69cb19f6808) |

## Reproduction Commands

```bash
cp .env.example .env   # Reviewer populates held-back A / B / C test keys
npm ci
./lab preflight
npm run challenge:01 -- --broadcast
npm run challenge:02 -- --broadcast
```
