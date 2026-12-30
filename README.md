# RentX (Arbitrum One)

Decentralized OBS-denominated rental escrow platform for Arbitrum One.

## Live contract wiring
- **OBS token**: `0xD3D049BcD4db4203F6c632c6c87D4cE28AF0DD6c`
- **WOTS/PQC verifier (configured)**: `0x82D56641ed1ddac0B97DFCCe3f7f37dFcc3BB91A`
- **OBS Loan AI credit score (on-chain)**: `0x546bEE1B2F384a1968f9928c47c13e56457F54Af` (`creditScore(address)`)

## Features
- **OBS-only rent + deposit escrow** (month-to-month only, 30-day periods).
- **Landlord listings live on-chain** with IPFS photo CIDs and metadata URI.
- **AI credit screening**: tenants are screened by live on-chain credit score from OBS Loan (`minCreditScore` per listing).
- **No KYC / no background check**.
- **Lockbox code on-chain** (landlord can set/rotate). **Warning: on-chain data is public; use disposable/rotating codes only.**
- **Deposit release (no dispute):** landlord and tenant can both approve; landlord can release; tenant can claim after dispute window timeout.
- **Disputes:** landlord/tenant can open dispute and submit IPFS CID evidence (photos/docs). Decentralized jurors vote for tenant or landlord.
- **Jurors = OBS stakers only:** minimum **100 OBS** stake required (`MIN_JUROR_STAKE`), must join pool/dispute, vote on-chain.
- **2% rent fee** (monthly rent) goes to **juror reward pot** for stakers/jurors. Jurors who vote are paid from the pot on resolution (capped by available pot).
- **Safety:** reentrancy guard, no-quorum dispute default refunds tenant (prevents stuck deposits), tenant timeout claim after dispute window.

## PQC
`_verifyPqcAction` is optional (no-op if user has no registered key). It attempts the generic `verify(bytes32,bytes,bytes32)` interface and falls back to the deployed Pqchots-style selector `0x524575e3` when signature is encoded as `(uint256[] sig, uint256[] pk)`. Verify the exact verifier ABI before mainnet production use.

## Tests
```bash
forge test -vv
```

## Status
Core flows compile and are covered by Foundry tests. Still requires independent security audit and live verifier ABI confirmation before mainnet production deployment.
