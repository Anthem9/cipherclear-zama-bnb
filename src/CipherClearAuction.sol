// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FHE, ebool, euint64, externalEuint64} from "@fhevm/solidity/lib/FHE.sol";
import {ZamaMultiChainConfig} from "@fhevm/solidity/config/ZamaConfig.sol";
import {CipherStableVault} from "./CipherStableVault.sol";

/// @title CipherClearAuction
/// @notice HCU-Depth-Bounded FHE Homomorphic Uniform-Price Sealed-Bid Clearinghouse on Zama Protocol FHEVM v0.14.
/// @dev    Engineered specifically for Zama Protocol's real onchain HCU limits (`MAX_HCU_DEPTH_PER_TX = 5,000,000`):
///         1. Incremental Parallel Tick-Demand Bucketing at bid submission:
///            Each `submitSealedBid` updates `encTickDemand[t]` independently across all ticks (O(1) HCU depth),
///            making clearing-price discovery O(T) and completely independent of bidder count N.
///         2. Branchless Parameter & Solvency Validation:
///            Invalid prices/quantities or insufficient `CipherStableVault` balance homomorphically mask the bid
///            to `(0, 0)` via `FHE.select` without reverting, eliminating revert-oracle balance probing.
///         3. Two-Stage HCU-Safe Homomorphic Clearing & Paginated 2-Pass Allocation:
///            - `discoverClearingPrice(auctionId)` finds the exact uniform clearing price over ciphertexts in O(T).
///            - `allocateBids(auctionId, maxSteps)` executes Pass 1 (strict in-the-money `price > clearingPrice`)
///              and Pass 2 (marginal `price == clearingPrice` FIFO) in depth-bounded batches so even large
///              institutional auctions never exceed Zama's per-tx HCU depth limit.
///         4. Minimal Disclosure ACL Policy:
///            - PUBLICLY DECRYPTABLE (aggregate outcome ONLY): `encClearingPrice`, `encTotalFilled`, `encHasCleared`.
///            - ISSUER-PRIVATE: `encReservePrice`, `encTotalProceeds`.
///            - BIDDER-PRIVATE: `encLimitPrice`, `encQuantity`, `encEscrowLocked`, `encAccepted`,
///              `encFilledQty`, `encCostPaid`, `encRefund`. Losing bids and winning surplus valuations stay private.
///            - SELECTIVE AUDIT: bidder or issuer can grant read-only KMS decryption access to a compliance auditor.
contract CipherClearAuction is ZamaMultiChainConfig {
    uint8 public constant MIN_TICKS = 2;
    uint8 public constant MAX_TICKS = 12;
    uint16 public constant MAX_BIDS_PER_AUCTION = 256;

    enum AuctionStatus {
        Open,
        PriceDiscovered,
        Cleared
    }

    struct AuctionParams {
        string assetLabel;
        uint64 totalSupply;
        uint64[] priceTicks;
        uint64 biddingDuration;
        uint16 maxBids;
    }

    struct AuctionSummary {
        address issuer;
        string assetLabel;
        uint64 totalSupply;
        uint64 startTime;
        uint64 endTime;
        uint16 maxBids;
        AuctionStatus status;
        uint256 bidCount;
        uint8 allocPass;
        uint256 allocCursor;
        uint64[] priceTicks;
    }

    struct Auction {
        address issuer;
        string assetLabel;
        uint64 totalSupply;
        uint64 startTime;
        uint64 endTime;
        uint16 maxBids;
        AuctionStatus status;
        bool issuerClaimed;
        uint8 allocPass;
        uint256 allocCursor;
        uint64[] priceTicks;
        euint64[] encTickDemand;
        euint64 encReservePrice;
        euint64 encClearingPrice;
        euint64 encRemainingSupply;
        euint64 encTotalFilled;
        euint64 encTotalProceeds;
        ebool encHasCleared;
    }

    struct SealedBid {
        address bidder;
        euint64 encLimitPrice;
        euint64 encQuantity;
        euint64 encEscrowLocked;
        ebool encAccepted;
        euint64 encPass1Fill;
        euint64 encFilledQty;
        euint64 encCostPaid;
        euint64 encRefund;
        bool settled;
    }

    struct ClearingState {
        euint64 supply;
        euint64 reserve;
        euint64 fullClearPrice;
        ebool fullCleared;
        euint64 bestPartialPrice;
        euint64 bestPartialDemand;
    }

    CipherStableVault public immutable vault;
    uint256 public nextAuctionId;

    mapping(uint256 => Auction) private _auctions;
    mapping(uint256 => SealedBid[]) private _bids;
    mapping(uint256 => mapping(address => uint256)) private _bidIndexPlusOne;
    mapping(uint256 => mapping(address => euint64)) private _claimedAllocations;

    event AuctionCreated(
        uint256 indexed auctionId,
        address indexed issuer,
        string assetLabel,
        uint64 totalSupply,
        uint64 endTime,
        uint256 tickCount
    );
    event SealedBidSubmitted(uint256 indexed auctionId, address indexed bidder, uint256 bidIndex);
    event ClearingPriceDiscovered(uint256 indexed auctionId, address indexed caller, uint256 totalBids);
    event AllocationBatchProcessed(uint256 indexed auctionId, uint8 passNumber, uint256 processedUpTo);
    event AuctionCleared(uint256 indexed auctionId, address indexed finalizer, uint256 totalBidsProcessed);
    event BidderSettlementClaimed(uint256 indexed auctionId, address indexed bidder);
    event IssuerProceedsClaimed(uint256 indexed auctionId, address indexed issuer);
    event ReceiptAuditAccessGranted(uint256 indexed auctionId, address indexed owner, address indexed auditor);

    error ZeroAddress();
    error InvalidSupply();
    error InvalidDuration();
    error InvalidMaxBids();
    error InvalidTickLadder();
    error InvalidBatchSize();
    error ProductOverflowRisk();
    error AuctionNotFound();
    error BiddingClosed();
    error BiddingStillOpen();
    error InvalidPhase();
    error NotCleared();
    error BidCapReached();
    error DuplicateBid();
    error BidNotFound();
    error AlreadySettled();
    error NotIssuer();

    constructor(address vaultAddress) {
        if (vaultAddress == address(0)) revert ZeroAddress();
        vault = CipherStableVault(vaultAddress);
    }

    /// @notice Launch a new FHE sealed-bid uniform-price auction with an encrypted reserve price.
    function createAuction(
        AuctionParams calldata params,
        externalEuint64 encReservePrice,
        bytes calldata reserveProof
    ) external returns (uint256 auctionId) {
        if (params.totalSupply == 0) revert InvalidSupply();
        if (params.biddingDuration == 0) revert InvalidDuration();
        if (params.maxBids == 0 || params.maxBids > MAX_BIDS_PER_AUCTION) revert InvalidMaxBids();

        auctionId = nextAuctionId++;
        Auction storage a = _auctions[auctionId];
        _initAuctionTicks(a, params.totalSupply, params.priceTicks);

        euint64 reserve = FHE.fromExternal(encReservePrice, reserveProof);
        FHE.allowThis(reserve);
        FHE.allow(reserve, msg.sender);

        a.issuer = msg.sender;
        a.assetLabel = params.assetLabel;
        a.totalSupply = params.totalSupply;
        a.startTime = uint64(block.timestamp);
        a.endTime = uint64(block.timestamp) + params.biddingDuration;
        a.maxBids = params.maxBids;
        a.status = AuctionStatus.Open;
        a.encReservePrice = reserve;

        emit AuctionCreated(
            auctionId,
            msg.sender,
            params.assetLabel,
            params.totalSupply,
            a.endTime,
            params.priceTicks.length
        );
    }

    /// @notice Submit an encrypted sealed bid backed by confidential `CipherStableVault` escrow.
    /// @dev    Updates each tick's encrypted cumulative demand bucket independently (O(1) HCU depth).
    function submitSealedBid(
        uint256 auctionId,
        externalEuint64 encLimitPrice,
        externalEuint64 encQuantity,
        bytes calldata inputProof
    ) external returns (uint256 bidIndex) {
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.Open || block.timestamp >= a.endTime) revert BiddingClosed();
        if (_bidIndexPlusOne[auctionId][msg.sender] != 0) revert DuplicateBid();
        if (_bids[auctionId].length >= a.maxBids) revert BidCapReached();

        uint64 maxTick = a.priceTicks[a.priceTicks.length - 1];
        (euint64 storedPrice, euint64 storedQty, euint64 pulledEscrow, ebool accepted) = _validateAndEscrowBid(
            FHE.fromExternal(encLimitPrice, inputProof),
            FHE.fromExternal(encQuantity, inputProof),
            maxTick,
            a.totalSupply
        );

        // Parallel O(1)-depth encrypted tick demand accumulation
        _accumulateTickDemand(a, storedPrice, storedQty);

        euint64 zero = FHE.asEuint64(0);
        bidIndex = _bids[auctionId].length;
        _bids[auctionId].push(
            SealedBid({
                bidder: msg.sender,
                encLimitPrice: storedPrice,
                encQuantity: storedQty,
                encEscrowLocked: pulledEscrow,
                encAccepted: accepted,
                encPass1Fill: zero,
                encFilledQty: zero,
                encCostPaid: zero,
                encRefund: zero,
                settled: false
            })
        );
        _bidIndexPlusOne[auctionId][msg.sender] = bidIndex + 1;

        _grantBidAcl(storedPrice, storedQty, pulledEscrow, accepted, msg.sender);
        emit SealedBidSubmitted(auctionId, msg.sender, bidIndex);
    }

    /// @notice Stage 1 (Permissionless, O(T) HCU independent of N): discover the uniform clearing price over ciphertexts.
    function discoverClearingPrice(uint256 auctionId) external {
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.Open) revert InvalidPhase();
        if (block.timestamp < a.endTime) revert BiddingStillOpen();

        (euint64 clearingPrice, ebool hasAnyFill) = _computeUniformClearingPrice(a);

        euint64 zero = FHE.asEuint64(0);
        euint64 supply = FHE.asEuint64(a.totalSupply);

        a.encClearingPrice = clearingPrice;
        a.encHasCleared = hasAnyFill;
        a.encRemainingSupply = supply;
        a.encTotalFilled = zero;
        a.encTotalProceeds = zero;
        a.allocPass = 1;
        a.allocCursor = 0;

        FHE.allowThis(clearingPrice);
        FHE.makePubliclyDecryptable(clearingPrice);

        FHE.allowThis(hasAnyFill);
        FHE.makePubliclyDecryptable(hasAnyFill);

        FHE.allowThis(supply);
        FHE.allowThis(zero);

        emit ClearingPriceDiscovered(auctionId, msg.sender, _bids[auctionId].length);

        if (_bids[auctionId].length == 0) {
            _finalizeAuction(auctionId, a);
        } else {
            a.status = AuctionStatus.PriceDiscovered;
        }
    }

    /// @notice Stage 2 (Permissionless, HCU-Depth-Bounded): run paginated 2-pass homomorphic allocation.
    /// @dev    Recommended `maxSteps` is 2..4 per transaction to stay comfortably under Zama's 5M HCU depth cap.
    ///         Automatically transitions to `AuctionStatus.Cleared` once Pass 2 finishes the last bid.
    function allocateBids(uint256 auctionId, uint256 maxSteps) external returns (bool completed) {
        if (maxSteps == 0) revert InvalidBatchSize();
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.PriceDiscovered) revert InvalidPhase();

        SealedBid[] storage bids = _bids[auctionId];
        uint256 numBids = bids.length;
        uint256 stepsDone = 0;

        while (stepsDone < maxSteps && a.status == AuctionStatus.PriceDiscovered) {
            if (a.allocPass == 1) {
                uint256 idx = a.allocCursor;
                _allocatePass1Single(a, bids[idx]);
                idx++;
                stepsDone++;

                if (idx == numBids) {
                    emit AllocationBatchProcessed(auctionId, 1, idx);
                    a.allocPass = 2;
                    a.allocCursor = 0;
                } else {
                    a.allocCursor = idx;
                }
            } else {
                uint256 idx = a.allocCursor;
                _allocatePass2Single(a, bids[idx]);
                idx++;
                stepsDone++;

                if (idx == numBids) {
                    emit AllocationBatchProcessed(auctionId, 2, idx);
                    a.allocCursor = idx;
                    _finalizeAuction(auctionId, a);
                } else {
                    a.allocCursor = idx;
                }
            }
        }

        if (a.status == AuctionStatus.PriceDiscovered) {
            emit AllocationBatchProcessed(auctionId, a.allocPass, a.allocCursor);
        }

        return a.status == AuctionStatus.Cleared;
    }

    /// @notice Bidder claims encrypted refund back to `CipherStableVault` and records encrypted token allocation.
    function claimBidderSettlement(uint256 auctionId) external {
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.Cleared) revert NotCleared();

        uint256 idxPlusOne = _bidIndexPlusOne[auctionId][msg.sender];
        if (idxPlusOne == 0) revert BidNotFound();

        SealedBid storage b = _bids[auctionId][idxPlusOne - 1];
        if (b.settled) revert AlreadySettled();
        b.settled = true;

        FHE.allowTransient(b.encRefund, address(vault));
        vault.pushEncryptedSettlement(msg.sender, b.encRefund);

        _claimedAllocations[auctionId][msg.sender] = b.encFilledQty;
        FHE.allowThis(b.encFilledQty);
        FHE.allow(b.encFilledQty, msg.sender);

        emit BidderSettlementClaimed(auctionId, msg.sender);
    }

    /// @notice Issuer claims total encrypted auction proceeds to their confidential `CipherStableVault` balance.
    function claimIssuerProceeds(uint256 auctionId) external {
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.Cleared) revert NotCleared();
        if (msg.sender != a.issuer) revert NotIssuer();
        if (a.issuerClaimed) revert AlreadySettled();

        a.issuerClaimed = true;
        FHE.allowTransient(a.encTotalProceeds, address(vault));
        vault.pushEncryptedSettlement(a.issuer, a.encTotalProceeds);

        emit IssuerProceedsClaimed(auctionId, a.issuer);
    }

    /// @notice Selective compliance disclosure: bidder grants an auditor read-only KMS decryption on their receipt.
    function grantBidderAuditAccess(uint256 auctionId, address auditor) external {
        if (auditor == address(0)) revert ZeroAddress();
        Auction storage a = _requireAuction(auctionId);
        if (a.status != AuctionStatus.Cleared) revert NotCleared();

        uint256 idxPlusOne = _bidIndexPlusOne[auctionId][msg.sender];
        if (idxPlusOne == 0) revert BidNotFound();
        SealedBid storage b = _bids[auctionId][idxPlusOne - 1];

        FHE.allow(b.encLimitPrice, auditor);
        FHE.allow(b.encQuantity, auditor);
        FHE.allow(b.encFilledQty, auditor);
        FHE.allow(b.encCostPaid, auditor);
        FHE.allow(b.encRefund, auditor);

        emit ReceiptAuditAccessGranted(auctionId, msg.sender, auditor);
    }

    /// @notice Selective compliance disclosure: issuer grants an auditor read-only access to reserve & proceeds.
    function grantIssuerAuditAccess(uint256 auctionId, address auditor) external {
        if (auditor == address(0)) revert ZeroAddress();
        Auction storage a = _requireAuction(auctionId);
        if (msg.sender != a.issuer) revert NotIssuer();
        if (a.status != AuctionStatus.Cleared) revert NotCleared();

        FHE.allow(a.encReservePrice, auditor);
        FHE.allow(a.encTotalProceeds, auditor);

        emit ReceiptAuditAccessGranted(auctionId, msg.sender, auditor);
    }

    // -------------------------------------------------------------------------
    // Internal Homomorphic Primitives
    // -------------------------------------------------------------------------

    function _initAuctionTicks(Auction storage a, uint64 totalSupply, uint64[] calldata priceTicks) internal {
        uint256 len = priceTicks.length;
        if (len < MIN_TICKS || len > MAX_TICKS) revert InvalidTickLadder();

        euint64 zero = FHE.asEuint64(0);
        FHE.allowThis(zero);

        uint64 prevTick = 0;
        for (uint256 i = 0; i < len; i++) {
            uint64 tick = priceTicks[i];
            if (tick == 0 || tick <= prevTick) revert InvalidTickLadder();
            prevTick = tick;
            a.priceTicks.push(tick);
            a.encTickDemand.push(zero);
        }

        if (uint256(prevTick) * uint256(totalSupply) > type(uint64).max) revert ProductOverflowRisk();
    }

    function _validateAndEscrowBid(
        euint64 limitPrice,
        euint64 qty,
        uint64 maxTick,
        uint64 totalSupply
    ) internal returns (euint64 storedPrice, euint64 storedQty, euint64 pulledEscrow, ebool accepted) {
        euint64 zero = FHE.asEuint64(0);

        ebool validPrice = FHE.and(FHE.gt(limitPrice, zero), FHE.le(limitPrice, FHE.asEuint64(maxTick)));
        ebool validQty = FHE.and(FHE.gt(qty, zero), FHE.le(qty, FHE.asEuint64(totalSupply)));
        ebool paramsValid = FHE.and(validPrice, validQty);

        euint64 safePrice = FHE.select(paramsValid, limitPrice, zero);
        euint64 safeQty = FHE.select(paramsValid, qty, zero);

        euint64 maxCost = FHE.mul(safePrice, safeQty);
        FHE.allowTransient(maxCost, address(vault));

        ebool funded;
        (pulledEscrow, funded) = vault.pullEncryptedEscrow(msg.sender, address(this), maxCost);

        accepted = FHE.and(paramsValid, funded);
        storedPrice = FHE.select(accepted, safePrice, zero);
        storedQty = FHE.select(accepted, safeQty, zero);
    }

    function _accumulateTickDemand(Auction storage a, euint64 storedPrice, euint64 storedQty) internal {
        uint256 numTicks = a.priceTicks.length;
        euint64 zero = FHE.asEuint64(0);
        for (uint256 t = 0; t < numTicks; t++) {
            ebool eligible = FHE.ge(storedPrice, FHE.asEuint64(a.priceTicks[t]));
            euint64 updated = FHE.add(a.encTickDemand[t], FHE.select(eligible, storedQty, zero));
            a.encTickDemand[t] = updated;
            FHE.allowThis(updated);
        }
    }

    function _computeUniformClearingPrice(Auction storage a) internal returns (euint64 clearingPrice, ebool hasAnyFill) {
        uint256 numTicks = a.priceTicks.length;
        euint64 zero = FHE.asEuint64(0);

        ClearingState memory st = ClearingState({
            supply: FHE.asEuint64(a.totalSupply),
            reserve: a.encReservePrice,
            fullClearPrice: zero,
            fullCleared: FHE.asEbool(false),
            bestPartialPrice: zero,
            bestPartialDemand: zero
        });

        for (uint256 t = numTicks; t > 0; t--) {
            euint64 eTick = FHE.asEuint64(a.priceTicks[t - 1]);
            _stepClearingState(st, eTick, a.encTickDemand[t - 1]);
        }

        hasAnyFill = FHE.or(st.fullCleared, FHE.gt(st.bestPartialDemand, zero));
        clearingPrice = FHE.select(hasAnyFill, FHE.select(st.fullCleared, st.fullClearPrice, st.bestPartialPrice), zero);
    }

    function _stepClearingState(ClearingState memory st, euint64 eTick, euint64 cumDemand) internal {
        ebool meetsReserve = FHE.ge(eTick, st.reserve);
        ebool coversSupply = FHE.ge(cumDemand, st.supply);

        ebool isNewFullClear = FHE.and(FHE.not(st.fullCleared), FHE.and(meetsReserve, coversSupply));
        st.fullClearPrice = FHE.select(isNewFullClear, eTick, st.fullClearPrice);
        st.fullCleared = FHE.or(st.fullCleared, isNewFullClear);

        ebool improvesPartial = FHE.and(meetsReserve, FHE.gt(cumDemand, st.bestPartialDemand));
        st.bestPartialPrice = FHE.select(improvesPartial, eTick, st.bestPartialPrice);
        st.bestPartialDemand = FHE.select(improvesPartial, cumDemand, st.bestPartialDemand);
    }

    function _allocatePass1Single(Auction storage a, SealedBid storage b) internal {
        euint64 zero = FHE.asEuint64(0);
        ebool strictlyAbove = FHE.and(a.encHasCleared, FHE.gt(b.encLimitPrice, a.encClearingPrice));
        euint64 fill1 = FHE.select(strictlyAbove, FHE.min(b.encQuantity, a.encRemainingSupply), zero);
        euint64 nextRem = FHE.sub(a.encRemainingSupply, fill1);

        b.encPass1Fill = fill1;
        a.encRemainingSupply = nextRem;

        FHE.allowThis(fill1);
        FHE.allowThis(nextRem);
    }

    function _allocatePass2Single(Auction storage a, SealedBid storage b) internal {
        euint64 zero = FHE.asEuint64(0);
        ebool atClearing = FHE.and(a.encHasCleared, FHE.eq(b.encLimitPrice, a.encClearingPrice));
        euint64 fill2 = FHE.select(atClearing, FHE.min(b.encQuantity, a.encRemainingSupply), zero);
        euint64 nextRem = FHE.sub(a.encRemainingSupply, fill2);

        euint64 filledQty = FHE.add(b.encPass1Fill, fill2);
        euint64 costPaid = FHE.mul(filledQty, a.encClearingPrice);
        euint64 refund = FHE.sub(b.encEscrowLocked, costPaid);

        euint64 nextTotalFilled = FHE.add(a.encTotalFilled, filledQty);
        euint64 nextTotalProceeds = FHE.add(a.encTotalProceeds, costPaid);

        a.encRemainingSupply = nextRem;
        a.encTotalFilled = nextTotalFilled;
        a.encTotalProceeds = nextTotalProceeds;

        FHE.allowThis(nextRem);
        FHE.allowThis(nextTotalFilled);
        FHE.allowThis(nextTotalProceeds);

        _storeReceiptAndAcl(b, filledQty, costPaid, refund);
    }

    function _finalizeAuction(uint256 auctionId, Auction storage a) internal {
        a.status = AuctionStatus.Cleared;

        FHE.allowThis(a.encTotalFilled);
        FHE.makePubliclyDecryptable(a.encTotalFilled);

        FHE.allowThis(a.encTotalProceeds);
        FHE.allow(a.encTotalProceeds, a.issuer);

        emit AuctionCleared(auctionId, msg.sender, _bids[auctionId].length);
    }

    function _grantBidAcl(
        euint64 storedPrice,
        euint64 storedQty,
        euint64 pulledEscrow,
        ebool accepted,
        address bidder
    ) internal {
        FHE.allowThis(storedPrice);
        FHE.allow(storedPrice, bidder);

        FHE.allowThis(storedQty);
        FHE.allow(storedQty, bidder);

        FHE.allowThis(pulledEscrow);
        FHE.allow(pulledEscrow, bidder);

        FHE.allowThis(accepted);
        FHE.allow(accepted, bidder);
    }

    function _storeReceiptAndAcl(
        SealedBid storage b,
        euint64 filledQty,
        euint64 costPaid,
        euint64 refund
    ) internal {
        b.encFilledQty = filledQty;
        b.encCostPaid = costPaid;
        b.encRefund = refund;

        address bidder = b.bidder;
        FHE.allowThis(filledQty);
        FHE.allow(filledQty, bidder);

        FHE.allowThis(costPaid);
        FHE.allow(costPaid, bidder);

        FHE.allowThis(refund);
        FHE.allow(refund, bidder);
    }

    // -------------------------------------------------------------------------
    // Read-Only Views
    // -------------------------------------------------------------------------

    function getAuctionSummary(uint256 auctionId) external view returns (AuctionSummary memory summary) {
        Auction storage a = _requireAuction(auctionId);
        summary = AuctionSummary({
            issuer: a.issuer,
            assetLabel: a.assetLabel,
            totalSupply: a.totalSupply,
            startTime: a.startTime,
            endTime: a.endTime,
            maxBids: a.maxBids,
            status: a.status,
            bidCount: _bids[auctionId].length,
            allocPass: a.allocPass,
            allocCursor: a.allocCursor,
            priceTicks: a.priceTicks
        });
    }

    function getAuctionEncryptedOutcome(uint256 auctionId)
        external
        view
        returns (
            euint64 encClearingPrice,
            euint64 encTotalFilled,
            ebool encHasCleared,
            euint64 encTotalProceeds,
            euint64 encReservePrice
        )
    {
        Auction storage a = _requireAuction(auctionId);
        return (a.encClearingPrice, a.encTotalFilled, a.encHasCleared, a.encTotalProceeds, a.encReservePrice);
    }

    function getBidHandles(uint256 auctionId, address bidder)
        external
        view
        returns (
            euint64 encLimitPrice,
            euint64 encQuantity,
            euint64 encEscrowLocked,
            ebool encAccepted,
            euint64 encFilledQty,
            euint64 encCostPaid,
            euint64 encRefund,
            bool settled
        )
    {
        uint256 idxPlusOne = _bidIndexPlusOne[auctionId][bidder];
        if (idxPlusOne == 0) revert BidNotFound();
        SealedBid storage b = _bids[auctionId][idxPlusOne - 1];
        return (
            b.encLimitPrice,
            b.encQuantity,
            b.encEscrowLocked,
            b.encAccepted,
            b.encFilledQty,
            b.encCostPaid,
            b.encRefund,
            b.settled
        );
    }

    function getClaimedAllocation(uint256 auctionId, address bidder) external view returns (euint64) {
        return _claimedAllocations[auctionId][bidder];
    }

    function _requireAuction(uint256 auctionId) internal view returns (Auction storage a) {
        if (auctionId >= nextAuctionId) revert AuctionNotFound();
        a = _auctions[auctionId];
    }
}
