# RentX (Arbitrum One)

Decentralized rental escrow platform (draft) using:

- **OBS token** (Arbitrum One): `0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c`
- **WOTS+ PQC verifier**: `0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A`
- **OBS Loan AI credit score** (on-chain): `0x546bEE1B2F384a1968f9928c47c13e56457F54Af` (`creditScore(address)`)

## Features
- OBS-denominated rent + deposit escrow
- Tenant AI credit score screening (live on-chain from OBS Loan contract)
- No KYC / no background check
- Landlord sets/rotates lockbox code on-chain (**public on-chain data; use disposable/rotating codes**)
- Deposit release:
  - **No dispute:** landlord and tenant can approve/release without jurors
  - **Dispute:** decentralized juror pool (opt-in) votes; majority decides, tie splits deposit

## Status
Draft contract scaffold. Review/audit and test before production use.
