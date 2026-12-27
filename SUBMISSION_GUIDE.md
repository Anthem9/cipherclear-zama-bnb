# CipherClear — HackQuest Submission & Coordinator Publishing Guide

## 1. Exact HackQuest Hackathon & Track Details

- **Hackathon:** BNB Privacy Hackathon (`https://www.hackquest.io/hackathons/BNB-Privacy-Hackathon`)
- **Hackathon ID:** `84351643-c453-409b-a5f6-3fcc035cfaa8`
- **Selected Track (Exact Name):** `Zama — Confidential Onchain Finance`
- **Track ID:** `2723`
- **Prize Pool:** `$10,000 USD-equivalent` (`10,000 cUSDT` across up to 5 winners: `3,500 / 2,500 / 2,000 / 1,000 / 1,000 cUSDT`)
- **Submission Deadline:** `2027-01-15T23:59:00Z`
- **Project Name:** `CipherClear`
- **Tagline (<= 100 chars):** `FHE uniform-price sealed-bid clearinghouse on BNB Chain where losing bids never decrypt.`

---

## 2. Required Four HackQuest Submission Links

Every HackQuest BNB Privacy Hackathon submission requires all four links below:

1. **Project codebase (GitHub repo):** `https://github.com/<YOUR_ORG_OR_HANDLE>/cipherclear` *(push local `main` branch)*
2. **App website (GitHub Pages live demo):** `https://<YOUR_ORG_OR_HANDLE>.github.io/cipherclear/` *(enable GitHub Pages from `main` branch `/docs` folder)*
3. **X post introducing the product:** *(see ready-to-post copy below — 234 chars)*
4. **Video pitch (<= 3 min; 85s tight demo storyboard below):** *(YouTube / Loom link)*

> **Zama Track Bonus Requirement:** Deploy `CipherStableVault` and `CipherClearAuction` to live **BNB Smart Chain Testnet (chainId 97)** using free BSC Testnet faucet tBNB (`forge script script/Deploy.s.sol:DeployCipherClear --rpc-url bnb_smart_chain_testnet --broadcast`) and paste the deployed BscScan Testnet contract addresses into the HackQuest description + README!

---

## 3. Ready-to-Post X Post (234 chars, <= 240 char limit)

```text
Meet CipherClear: an FHE uniform-price sealed-bid clearinghouse on @BNBCHAIN powered by @zama_fhe FHEVM v0.14.

Encrypted bids, hidden reserve price, branchless solvency, HCU-bounded clearing—losing bids NEVER decrypt.

#BNBPrivacy
```

*(Character count: 234 characters including spaces and newlines.)*

---

## 4. Optional Follow-Up X Thread (Zama Track Encourages Thread or Article)

- **Post 2/4 (The Problem):** Public token launches & DAO OTC auctions leak every bid to MEV bots. Even commit-reveal forces losers to reveal their private max valuation. CipherClear keeps every losing bid and winning surplus encrypted forever using Zama FHEVM `euint64` ciphertexts.
- **Post 3/4 (HCU Engineering):** Real Zama FHEVM enforces a 5M HCU critical-path depth limit per tx. CipherClear shifts tick-demand bucketing into parallel O(1)-depth bid intake + paginated 2-pass allocation (`allocateBids`), scaling cleanly to 256+ bidders without hitting HCU limits.
- **Post 4/4 (Live Verification):** Tested with 24 Foundry `@fhevm/forge` v0.14.1 tests (unit, ACL denial, 8-bidder HCU batching, fuzz conservation, and live BSC Testnet chainId 97 fork) + zero-CDN interactive workbench. Repo + live demo: `<GITHUB_URL>` `<DEMO_URL>`.

---

## 5. 85-Second Demo Video Storyboard

| Time | Visual on Screen | Narration / Key Point |
| --- | --- | --- |
| **0:00–0:12** | Open `docs/index.html` Hero + Tab 1 (`Institutional RWA Bond` preset) | "Onchain token sales and DAO auctions leak every bidder's valuation. Even commit-reveal forces losing bidders to expose their private bids. Meet **CipherClear** — an FHE uniform-price clearinghouse on BNB Chain powered by Zama Protocol v0.14." |
| **0:12–0:30** | Click **Run Homomorphic Clearing**; highlight the SVG Tick-Ladder Demand Curve & Clearing Price (`140 ccUSDC`), then click **Preset: Insolvent Whale Attack** | "Bidders deposit into `CipherStableVault` and submit encrypted limit prices and quantities. Unfunded whale bids never revert — branchless `FHE.select` masks them to encrypted zero so observers can't probe balances." |
| **0:30–0:50** | Switch to **Tab 2: Confidentiality & ACL Matrix**; click through `Public Observer` → `Issuer` → `Alice` → `Dave (Loser)` → `Compliance Auditor` (toggle opt-in checkbox) | "Look at Zama's ACL enforcement: the public sees ONLY the uniform clearing price and total filled volume. Neither the issuer nor competitors can ever decrypt Dave's losing bid or Alice's 200 max bid — yet any participant can grant opt-in KMS access to a compliance auditor." |
| **0:50–1:08** | Switch to **Tab 3: Live BSC Testnet Zama Probe** and click **Probe Live BSC Testnet** (6/6 contracts live on Chain ID 97); flash Tab 4 HCU scaling diagram | "CipherClear binds directly to Zama's live BSC Testnet stack (`chainId 97`, Protocol ID `10001`). Parallel tick bucketing and paginated 2-pass allocation stay well under Zama's 5M HCU depth cap even across 8+ institutional bidders." |
| **1:08–1:25** | Terminal showing `forge test` (22/22 local + 2/2 live BSC Testnet fork passing) + BscScan Testnet contract link | "All 24 Foundry `@fhevm/forge` tests — including fuzz fund conservation, KMS ACL denial, 8-bidder HCU batching, and live BSC Testnet fork tests — pass 100%. Try CipherClear live today." |

---

## 6. Coordinator Publishing Checklist (Exact Commands)

```bash
# 1. Navigate to project directory
cd /Users/anitya/Documents/Hermes/midas-live-pipeline/hackathons/cash_sprint_10

# 2. Create public GitHub repo (e.g., cipherclear) and push main branch
git remote add origin https://github.com/<YOUR_HANDLE>/cipherclear.git
git push -u origin main

# 3. Enable GitHub Pages: Settings -> Pages -> Deploy from branch `main`, folder `/docs`
#    Live URL: https://<YOUR_HANDLE>.github.io/cipherclear/

# 4. (Optional / Recommended for Zama Track) Deploy to live BSC Testnet with free faucet tBNB:
cp .env.example .env
# Edit .env with a funded BSC Testnet deployer private key (free faucet: https://www.bnbchain.org/en/testnet-faucet)
source .env
forge script script/Deploy.s.sol:DeployCipherClear --rpc-url bnb_smart_chain_testnet --broadcast -vvvv

# 5. Record 85s screen capture following Section 5, post X thread (Section 3-4),
#    and submit all 4 links to HackQuest Track 2723 ("Zama — Confidential Onchain Finance").
```
