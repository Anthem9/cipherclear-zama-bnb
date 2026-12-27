# CipherClear — FHE Uniform-Price Sealed-Bid Clearinghouse on BNB Chain

> **BNB Privacy Hackathon (HackQuest) — Track: `Zama — Confidential Onchain Finance` ($10,000 cUSDT)**  
> **Live Interactive Workbench:** Zero-CDN single-file app in [`docs/index.html`](./docs/index.html)  
> **Stack:** Solidity 0.8.27 · Zama Protocol FHEVM v0.14 (`@fhevm/solidity` v0.14.9, `@fhevm/forge` v0.14.1) · Foundry · BNB Smart Chain Testnet (Chain ID 97)

---

## 1. The Problem: Why FHE Is Essential (Not Commit-Reveal or Mixers)

Onchain token launches, DAO treasury OTC sales, and RWA bond auctions on BNB Chain suffer from three structural leaks:

1. **Public order books get front-run and sniped:** Whales and MEV bots copy-trade or front-run high-conviction bids.
2. **Commit-reveal still exposes every losing bid:** In standard commit-reveal auctions, participants must reveal their plaintext bids in phase 2 or forfeit collateral — permanently exposing every losing bidder's maximum willingness-to-pay, treasury capacity, and bidding strategy.
3. **Revert-oracle balance probing:** Naive private vaults revert when a user lacks funds, leaking an upper bound on private balances to any mempool observer.

**CipherClear** solves all three using **Zama Protocol Fully Homomorphic Encryption (FHEVM v0.14)**:
- Individual sealed bids `(encLimitPrice, encQuantity)` and the issuer's `encReservePrice` stay **encrypted as `euint64` ciphertexts** throughout intake, clearing-price discovery, and allocation.
- **Losing bids are NEVER decrypted onchain — ever.** Losing bidders automatically receive full encrypted refunds into their confidential `CipherStableVault` balance.
- **Winning bidders' surplus valuations stay hidden forever.** Everyone pays the uniform clearing price; if Alice bids `200` and the auction clears at `140`, nobody — not even the issuer — ever learns Alice was willing to pay `200`.
- **Zero revert-oracle leakage:** Insufficient collateral or out-of-grid parameters execute branchlessly via `FHE.select`, homomorphically masking invalid bids to encrypted `0` without reverting.

---

## 2. Confidentiality Design — What Stays Encrypted & Who Can Decrypt It

| State / Ciphertext Handle | FHE Type | Who Can Decrypt (Zama ACL Policy) | Never Exposed To |
| --- | --- | --- | --- |
| `assetLabel`, `totalSupply`, `priceTicks`, `endTime`, `bidCount` | Public | Everyone (transparent market rules) | — |
| `a.encClearingPrice`, `a.encTotalFilled`, `a.encHasCleared` | `euint64` / `ebool` | **Public** via `FHE.makePubliclyDecryptable` (minimal aggregate price discovery) | — |
| `a.encReservePrice`, `a.encTotalProceeds` | `euint64` | **Issuer + Contract** (`FHE.allow`) + optional compliance auditor | All bidders, public observers, MEV bots |
| `bids[i].encLimitPrice`, `encQuantity`, `encEscrowLocked`, `encAccepted` | `euint64` / `ebool` | **Bidder `i` + Contract ONLY** (`FHE.allow`) + optional compliance auditor | Issuer, other bidders, public observers |
| `bids[i].encFilledQty`, `encCostPaid`, `encRefund` | `euint64` | **Bidder `i` + Contract ONLY** + optional compliance auditor | Issuer, other bidders, public observers |
| `vault._balances[account]` | `euint64` | **Account Owner + Contract ONLY** + optional compliance auditor | Counterparties, public observers |

### Selective Compliance Disclosure
Both bidders (`grantBidderAuditAccess(auctionId, auditor)`) and issuers (`grantIssuerAuditAccess(auctionId, auditor)`) can explicitly call `FHE.allow(handle, auditor)` after clearing to grant read-only Zama KMS decryption access to a tax or compliance auditor — without compromising any other participant's confidentiality.

---

## 3. Mainnet-Ready HCU Architecture (`MAX_HCU_DEPTH_PER_TX = 5,000,000`)

Real Zama Protocol v0.14 enforces strict per-transaction Homomorphic Complexity Unit (HCU) limits (`MAX_HCU_DEPTH_PER_TX = 5,000,000`, `MAX_HCU_PER_TX = 20,000,000`). A naive `O(N × T)` clearing loop inside one transaction hits `HCUTransactionDepthLimitExceeded()` at just 3–4 bidders.

**CipherClear** eliminates this bottleneck with a two-stage HCU-bounded engine in [`src/CipherClearAuction.sol`](./src/CipherClearAuction.sol):

1. **Parallel Incremental Tick-Demand Bucketing (`submitSealedBid`)**:
   - Each sealed bid updates `encTickDemand[0..T-1]` independently across ticks (`O(1)` critical-path HCU depth per bid).
   - Overflow safety is mathematically guaranteed by `maxTick * totalSupply <= type(uint64).max` enforced at auction creation.
2. **Stage 1 — Constant-in-N Clearing Price Discovery (`discoverClearingPrice`)**:
   - Permissionless `O(T)` scan over pre-bucketed `encTickDemand` handles against the issuer's encrypted `encReservePrice` and `totalSupply` — completely independent of bidder count `N`.
   - Handles both full clearing (highest tick `>= encReservePrice` where cumulative demand `>= totalSupply`) and undersubscribed clearing (highest tick maximizing filled volume `>= encReservePrice`).
3. **Stage 2 — Depth-Bounded Paginated 2-Pass Allocation (`allocateBids(auctionId, maxSteps)`)**:
   - **Pass 1:** Strict in-the-money bids (`bid.price > clearingPrice`) receive priority fill.
   - **Pass 2:** Marginal bids (`bid.price == clearingPrice`) fill remaining supply FIFO, computing `costPaid = filledQty * clearingPrice` and `refund = escrowLocked - costPaid` homomorphically.
   - Bounded `maxSteps` (2–4 per tx) scales cleanly to **256+ bidders** without ever breaching Zama's 5M HCU transaction depth cap.

---

## 4. BNB Smart Chain Integration (`ZamaMultiChainConfig`)

Both [`CipherStableVault.sol`](./src/CipherStableVault.sol) and [`CipherClearAuction.sol`](./src/CipherClearAuction.sol) inherit Zama's official `ZamaMultiChainConfig`, automatically routing `block.chainid` to Zama's deployed FHEVM coprocessor stack on:
- **Local Foundry / Anvil** (`chainId = 31337`)
- **BNB Smart Chain Testnet** (`chainId = 97`, Zama Protocol ID `10001`):
  - `ACL`: `0x9Adac873Ae2f737AF011f0778305Cff0B220ac36`
  - `FhevmExecutor`: `0x24f6bBCd97E2FE90E43cb9C32B89A9828d8Ece08`
  - `KMSVerifier`: `0x1F7CAD0c05fDED5F988683AdfDB4F242b310cdcB`
  - `ConfidentialTokenRegistry`: `0x84c5B9669b1BA109D31096c64AFEF1473Ac4Db43`
  - `cUSDCMock`: `0xbD875FBC6048461f703691793049Da082CeF9e78`
  - `USDCMock` (default underlying wrapped by `Deploy.s.sol` on chain 97): `0xF468c93b4F9c5Fc72698d0674B7C5c61ceD124DC`
- **BNB Smart Chain Mainnet** (`chainId = 56`, Zama Protocol ID `1`)

---

## 5. Repository Layout

```text
.
├── src/
│   ├── CipherStableVault.sol          # ERC-7984-style confidential settlement ledger (branchless FHE.select)
│   ├── CipherClearAuction.sol         # HCU-bounded 2-stage FHE uniform-price sealed-bid clearinghouse
│   ├── MockUSDC.sol                   # Lightweight 6-decimal ERC-20 for local & standalone testnet demos
│   └── interfaces/IERC20Minimal.sol   # Minimal ERC-20 interface for wrapping USDCMock / stablecoins
├── script/
│   └── Deploy.s.sol                   # Foundry deployment script (BSC Testnet 97, BSC Mainnet 56, Anvil 31337)
├── test/
│   ├── CipherStableVault.t.sol        # 9 FHEVM unit + ACL + fuzz conservation tests
│   ├── CipherClearAuction.t.sol       # 13 FHEVM clearing, ACL, 8-bidder HCU batching & fuzz tests
│   └── BscTestnetFork.t.sol           # 2 live BNB Smart Chain Testnet (chainId 97) fork tests
├── docs/
│   └── index.html                     # Zero-CDN self-contained interactive workbench + live BSC Testnet RPC probe
├── scripts/
│   └── verify_bsc_and_engine.mjs      # Zero-dependency JS parity, zero-CDN audit & live BSC Testnet RPC verifier
├── TARGET_VERIFICATION.json           # Live HackQuest 7-track verification & EV selection audit
├── VERIFICATION_LOG.txt               # Full recorded Foundry, BSC Fork, and JS/RPC verification logs
├── SUBMISSION_GUIDE.md                # Coordinator HackQuest publishing checklist, X thread, and 85s storyboard
├── foundry.toml                       # Foundry + Zama Soldeer v0.14.9 / @fhevm-forge v0.14.1 configuration
└── LICENSE                            # MIT License
```

---

## 6. Quickstart & Verification ($0 Spend)

### Prerequisites
- [Foundry](https://getfoundry.sh) (`forge`, `anvil`, `cast`)
- Node.js 20+ (optional, for the zero-dependency JS/RPC verifier)

### 1. Install Zama FHEVM v0.14 Dependencies
```bash
forge soldeer install
```

### 2. Run the Full Local FHEVM Test Suite (22 Unit + ACL + 64-Run Fuzz Tests)
```bash
forge test --no-dynamic-test-linking -vv
```

### 3. Run the Live BNB Smart Chain Testnet Fork Tests (Chain ID 97)
```bash
RUN_BSC_FORK=true forge test --no-dynamic-test-linking --match-contract BscTestnetForkTest -vv
```

### 4. Run the JS Clearing Parity, Zero-CDN Audit & Live BSC RPC Verifier
```bash
node scripts/verify_bsc_and_engine.mjs
```

### 5. Open the Interactive Workbench
Open [`docs/index.html`](./docs/index.html) directly in any browser (zero build step, zero CDN dependencies) or serve via GitHub Pages (`docs/`).

### 6. Deploy to BNB Smart Chain Testnet (Free Faucet tBNB)
```bash
cp .env.example .env
# Set DEPLOYER_PRIVATE_KEY (funded with free BSC Testnet faucet tBNB)
source .env
forge script script/Deploy.s.sol:DeployCipherClear \
  --rpc-url bnb_smart_chain_testnet \
  --broadcast -vvvv
```

---

## 7. Known Limitations & Path to Mainnet

- **Public ingress linkability:** Wrapping public ERC-20 `USDC` into `CipherStableVault` emits a public deposit amount. Users should pre-fund their confidential vault across multiple auctions to break correlation.
- **Discrete tick ladder & FIFO tie-break:** Using a public ascending price grid (`2..12` ticks) enables exact `O(T)` homomorphic clearing price discovery without encrypted division. Marginal ties at the clearing tick are broken deterministically in FIFO submission order.
- **Mainnet path:** Because both contracts inherit `ZamaMultiChainConfig`, deploying to BNB Smart Chain Mainnet (`chainId = 56`) requires zero contract edits — only configuring a production ERC-7984 / cUSDT / USDC stablecoin collateral address and a timelocked relayer/keeper for permissionless `allocateBids` batching.

---

## License

MIT — see [`LICENSE`](./LICENSE).
