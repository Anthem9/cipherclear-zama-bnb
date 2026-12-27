// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ebool, euint64, externalEuint64} from "encrypted-types/EncryptedTypes.sol";
import {TestFhevm, EncryptedInput} from "@fhevm/forge/TestFhevm.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {CipherStableVault} from "../src/CipherStableVault.sol";
import {CipherClearAuction} from "../src/CipherClearAuction.sol";

contract CipherClearAuctionTest is TestFhevm {
    MockUSDC internal usdc;
    CipherStableVault internal vault;
    CipherClearAuction internal auction;

    uint256 internal constant ISSUER_PK = 0x1550E7;
    uint256 internal constant ALICE_PK = 0xA11CE;
    uint256 internal constant BOB_PK = 0xB0B;
    uint256 internal constant CAROL_PK = 0xCA701;
    uint256 internal constant DAVE_PK = 0xDA7E;
    uint256 internal constant EVE_PK = 0xE7E;
    uint256 internal constant AUDITOR_PK = 0xAD1707;

    address internal issuer;
    address internal alice;
    address internal bob;
    address internal carol;
    address internal dave;
    address internal eve;
    address internal auditor;

    uint64[] internal defaultTicks;

    function setUp() public override {
        super.setUp();
        issuer = vm.addr(ISSUER_PK);
        alice = vm.addr(ALICE_PK);
        bob = vm.addr(BOB_PK);
        carol = vm.addr(CAROL_PK);
        dave = vm.addr(DAVE_PK);
        eve = vm.addr(EVE_PK);
        auditor = vm.addr(AUDITOR_PK);

        usdc = new MockUSDC();
        vault = new CipherStableVault(address(usdc), "CipherClear Confidential USDC", "ccUSDC");
        auction = new CipherClearAuction(address(vault));

        defaultTicks = new uint64[](6);
        defaultTicks[0] = 100;
        defaultTicks[1] = 120;
        defaultTicks[2] = 140;
        defaultTicks[3] = 160;
        defaultTicks[4] = 180;
        defaultTicks[5] = 200;

        _fundAndApprove(alice, 200_000);
        _fundAndApprove(bob, 200_000);
        _fundAndApprove(carol, 200_000);
        _fundAndApprove(dave, 200_000);
        _fundAndApprove(eve, 5_000);
    }

    function _fundAndApprove(address user, uint64 amount) internal {
        usdc.mint(user, amount);
        vm.startPrank(user);
        usdc.approve(address(vault), type(uint256).max);
        vault.wrap(amount);
        vault.setOperator(address(auction), uint48(block.timestamp + 30 days));
        vm.stopPrank();
    }

    function _createDefaultAuction(uint64 supply, uint64 reservePrice) internal returns (uint256 auctionId) {
        (externalEuint64 encReserve, bytes memory proof) = encryptUint64(reservePrice, address(auction), issuer);
        CipherClearAuction.AuctionParams memory params = CipherClearAuction.AuctionParams({
            assetLabel: "BNB-RWA-TREASURY-2027",
            totalSupply: supply,
            priceTicks: defaultTicks,
            biddingDuration: 1 hours,
            maxBids: 32
        });
        vm.prank(issuer);
        auctionId = auction.createAuction(params, encReserve, proof);
    }

    function _submitBid(uint256 auctionId, address bidder, uint64 price, uint64 qty) internal {
        EncryptedInput memory enc = encryptValues(tvUint64(price), tvUint64(qty), address(auction), bidder);
        vm.prank(bidder);
        auction.submitSealedBid(auctionId, enc.externalEuint64At(0), enc.externalEuint64At(1), enc.inputProof());
    }

    /// @dev Helper executing Stage 1 (`discoverClearingPrice`) + HCU-depth-bounded Stage 2 batches (`allocateBids`).
    function _clearAndAllocate(uint256 auctionId, uint256 batchSteps) internal {
        auction.discoverClearingPrice(auctionId);
        CipherClearAuction.AuctionSummary memory summary = auction.getAuctionSummary(auctionId);
        if (summary.status == CipherClearAuction.AuctionStatus.Cleared) return;

        bool done = false;
        while (!done) {
            done = auction.allocateBids(auctionId, batchSteps);
        }
    }

    function test_fullClearing_uniformPriceStrictPriorityAndConservation() public {
        uint256 auctionId = _createDefaultAuction(1_000, 120);

        // Alice: price 200, qty 400 (escrow 80,000) -> strict in-the-money
        _submitBid(auctionId, alice, 200, 400);
        // Bob: price 160, qty 500 (escrow 80,000) -> strict in-the-money
        _submitBid(auctionId, bob, 160, 500);
        // Carol: price 140, qty 300 (escrow 42,000) -> marginal at clearing tick 140 (fills remaining 100)
        _submitBid(auctionId, carol, 140, 300);
        // Dave: price 120, qty 600 (escrow 72,000) -> losing bid (fills 0, full refund 72,000)
        _submitBid(auctionId, dave, 120, 600);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 3);

        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        assertTrue(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 140);
        assertEq(decryptPublic(encFilled), 1_000);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 140_000);

        _assertReceipt(auctionId, alice, ALICE_PK, true, 400, 56_000, 24_000);
        _assertReceipt(auctionId, bob, BOB_PK, true, 500, 70_000, 10_000);
        _assertReceipt(auctionId, carol, CAROL_PK, true, 100, 14_000, 28_000);
        _assertReceipt(auctionId, dave, DAVE_PK, true, 0, 0, 72_000);

        vm.prank(alice);
        auction.claimBidderSettlement(auctionId);
        vm.prank(bob);
        auction.claimBidderSettlement(auctionId);
        vm.prank(carol);
        auction.claimBidderSettlement(auctionId);
        vm.prank(dave);
        auction.claimBidderSettlement(auctionId);
        vm.prank(issuer);
        auction.claimIssuerProceeds(auctionId);

        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 200_000 - 56_000);
        assertEq(decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK), 200_000 - 70_000);
        assertEq(decrypt(vault.encryptedBalanceOf(carol), address(vault), CAROL_PK), 200_000 - 14_000);
        assertEq(decrypt(vault.encryptedBalanceOf(dave), address(vault), DAVE_PK), 200_000);
        assertEq(decrypt(vault.encryptedBalanceOf(issuer), address(vault), ISSUER_PK), 140_000);

        assertEq(decrypt(auction.getClaimedAllocation(auctionId, alice), address(auction), ALICE_PK), 400);
        assertEq(decrypt(auction.getClaimedAllocation(auctionId, dave), address(auction), DAVE_PK), 0);
    }

    function test_hcuDepthBoundedBatching_scalesCleanlyAcrossEightBidders() public {
        uint256 auctionId = _createDefaultAuction(1_200, 120);

        // 8 distinct institutional bidders across the entire tick ladder
        uint64[8] memory prices = [uint64(200), 180, 180, 160, 160, 140, 120, 100];
        uint64[8] memory qtys = [uint64(200), 250, 250, 300, 300, 400, 500, 500];
        // CumDemand: @200=200, @180=700, @160=1300 >= 1200 -> clears at 160!
        // Strict above 160: b0(200)+b1(250)+b2(250) = 700; remaining 500 -> b3(300) + b4(200); b5..b7 = 0!
        for (uint256 i = 0; i < 8; i++) {
            address bidder = vm.addr(0x1000 + i);
            _fundAndApprove(bidder, 200_000);
            _submitBid(auctionId, bidder, prices[i], qtys[i]);
        }

        vm.warp(block.timestamp + 1 hours + 1);
        // Stage 1: O(T) clearing price discovery regardless of 8 bidders
        auction.discoverClearingPrice(auctionId);
        // Stage 2: Depth-bounded 2-step batches (never exceeds Zama 5M HCU depth limit!)
        uint256 batches = 0;
        bool done = false;
        while (!done) {
            done = auction.allocateBids(auctionId, 2);
            batches++;
        }
        assertEq(batches, 8); // 16 total steps (8 Pass 1 + 8 Pass 2) / 2 per batch

        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        assertTrue(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 160);
        assertEq(decryptPublic(encFilled), 1_200);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 192_000);

        // Check marginal partial fill on bidder 4 and zero fill on losing bidder 5
        _assertReceipt(auctionId, vm.addr(0x1004), 0x1004, true, 200, 32_000, 16_000);
        _assertReceipt(auctionId, vm.addr(0x1005), 0x1005, true, 0, 0, 56_000);
    }

    function test_privacyACL_losingBidAndWinningSurplusNeverExposed() public {
        uint256 auctionId = _createDefaultAuction(500, 140);
        _submitBid(auctionId, alice, 200, 500);
        _submitBid(auctionId, dave, 120, 400);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 aPrice, , , , euint64 aFill, , ,) = auction.getBidHandles(auctionId, alice);
        (euint64 dPrice, euint64 dQty, , , , , euint64 dRef,) = auction.getBidHandles(auctionId, dave);
        (, , , euint64 encProceeds, euint64 encReserve) = auction.getAuctionEncryptedOutcome(auctionId);

        vm.expectRevert();
        this.tryPublicDecrypt(aPrice);
        vm.expectRevert();
        this.tryPublicDecrypt(dPrice);
        vm.expectRevert();
        this.tryPublicDecrypt(dQty);
        vm.expectRevert();
        this.tryPublicDecrypt(encReserve);
        vm.expectRevert();
        this.tryPublicDecrypt(encProceeds);

        vm.expectRevert();
        this.tryUserDecrypt(dPrice, ISSUER_PK);
        vm.expectRevert();
        this.tryUserDecrypt(aPrice, ISSUER_PK);

        vm.expectRevert();
        this.tryUserDecrypt(aFill, DAVE_PK);
        vm.expectRevert();
        this.tryUserDecrypt(dRef, ALICE_PK);
        vm.expectRevert();
        this.tryUserDecrypt(encReserve, ALICE_PK);
        vm.expectRevert();
        this.tryUserDecrypt(encProceeds, ALICE_PK);
    }

    function test_hiddenReservePrice_blocksBelowReserveBids() public {
        uint256 auctionId = _createDefaultAuction(1_000, 180);
        _submitBid(auctionId, alice, 140, 600);
        _submitBid(auctionId, bob, 160, 600);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        assertFalse(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 0);
        assertEq(decryptPublic(encFilled), 0);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 0);

        vm.prank(alice);
        auction.claimBidderSettlement(auctionId);
        vm.prank(bob);
        auction.claimBidderSettlement(auctionId);

        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 200_000);
        assertEq(decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK), 200_000);
    }

    function test_undersubscribedAuction_clearsAtMaxVolumeAboveReserve() public {
        uint256 auctionId = _createDefaultAuction(1_000, 120);

        _submitBid(auctionId, alice, 160, 300);
        _submitBid(auctionId, bob, 120, 400);
        _submitBid(auctionId, carol, 100, 500);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 3);

        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        assertTrue(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 120);
        assertEq(decryptPublic(encFilled), 700);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 84_000);

        _assertReceipt(auctionId, alice, ALICE_PK, true, 300, 36_000, 12_000);
        _assertReceipt(auctionId, bob, BOB_PK, true, 400, 48_000, 0);
        _assertReceipt(auctionId, carol, CAROL_PK, true, 0, 0, 50_000);
    }

    function test_undersubscribedSingleHighBid_maximizesIssuerRevenue() public {
        uint256 auctionId = _createDefaultAuction(1_000, 120);
        _submitBid(auctionId, alice, 160, 300);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        assertTrue(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 160);
        assertEq(decryptPublic(encFilled), 300);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 48_000);
    }

    function test_emptyAuction_clearsCleanlyWithZeroFills() public {
        uint256 auctionId = _createDefaultAuction(500, 120);
        vm.warp(block.timestamp + 1 hours + 1);
        auction.discoverClearingPrice(auctionId);

        CipherClearAuction.AuctionSummary memory summary = auction.getAuctionSummary(auctionId);
        assertEq(uint8(summary.status), uint8(CipherClearAuction.AuctionStatus.Cleared));

        (euint64 encClear, euint64 encFilled, ebool encHasCleared,,) = auction.getAuctionEncryptedOutcome(auctionId);
        assertFalse(decryptPublic(encHasCleared));
        assertEq(decryptPublic(encClear), 0);
        assertEq(decryptPublic(encFilled), 0);
    }

    function test_branchlessInsolvency_unfundedBidMaskedToZeroWithoutRevert() public {
        uint256 auctionId = _createDefaultAuction(1_000, 100);

        _submitBid(auctionId, eve, 200, 400);
        _submitBid(auctionId, alice, 120, 1_000);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 encClear, euint64 encFilled, , ,) = auction.getAuctionEncryptedOutcome(auctionId);
        assertEq(decryptPublic(encClear), 120);
        assertEq(decryptPublic(encFilled), 1_000);

        (, , euint64 eveEscrow, ebool eveAcc, euint64 eveFill, , ,) = auction.getBidHandles(auctionId, eve);
        assertFalse(decrypt(eveAcc, address(auction), EVE_PK));
        assertEq(decrypt(eveEscrow, address(auction), EVE_PK), 0);
        assertEq(decrypt(eveFill, address(auction), EVE_PK), 0);
        assertEq(decrypt(vault.encryptedBalanceOf(eve), address(vault), EVE_PK), 5_000);
    }

    function test_branchlessInvalidParams_priceAboveMaxTickMaskedToZero() public {
        uint256 auctionId = _createDefaultAuction(500, 100);

        _submitBid(auctionId, alice, 999, 100);
        _submitBid(auctionId, bob, 140, 500);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 encClear, euint64 encFilled, , ,) = auction.getAuctionEncryptedOutcome(auctionId);
        assertEq(decryptPublic(encClear), 140);
        assertEq(decryptPublic(encFilled), 500);

        (, , euint64 aEscrow, ebool aAcc, euint64 aFill, , ,) = auction.getBidHandles(auctionId, alice);
        assertFalse(decrypt(aAcc, address(auction), ALICE_PK));
        assertEq(decrypt(aEscrow, address(auction), ALICE_PK), 0);
        assertEq(decrypt(aFill, address(auction), ALICE_PK), 0);
        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 200_000);
    }

    function test_betweenTickBids_safeAllocationWithoutOverAllocation() public {
        uint256 auctionId = _createDefaultAuction(500, 100);

        _submitBid(auctionId, alice, 135, 350);
        _submitBid(auctionId, bob, 130, 250);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        (euint64 encClear, euint64 encFilled, , euint64 encProceeds,) = auction.getAuctionEncryptedOutcome(auctionId);
        assertEq(decryptPublic(encClear), 120);
        assertEq(decryptPublic(encFilled), 500);
        assertEq(decrypt(encProceeds, address(auction), ISSUER_PK), 60_000);

        _assertReceipt(auctionId, alice, ALICE_PK, true, 350, 42_000, 5_250);
        _assertReceipt(auctionId, bob, BOB_PK, true, 150, 18_000, 14_500);
    }

    function test_selectiveComplianceAudit_bidderAndIssuerCanGrantAuditorAccess() public {
        uint256 auctionId = _createDefaultAuction(500, 120);
        _submitBid(auctionId, alice, 180, 300);
        _submitBid(auctionId, bob, 140, 300);

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        vm.prank(alice);
        auction.grantBidderAuditAccess(auctionId, auditor);
        vm.prank(issuer);
        auction.grantIssuerAuditAccess(auctionId, auditor);

        (euint64 aPrice, euint64 aQty, , , euint64 aFill, euint64 aCost, euint64 aRef,) =
            auction.getBidHandles(auctionId, alice);
        assertEq(decrypt(aPrice, address(auction), AUDITOR_PK), 180);
        assertEq(decrypt(aQty, address(auction), AUDITOR_PK), 300);
        assertEq(decrypt(aFill, address(auction), AUDITOR_PK), 300);
        assertEq(decrypt(aCost, address(auction), AUDITOR_PK), 42_000);
        assertEq(decrypt(aRef, address(auction), AUDITOR_PK), 12_000);

        (, , , euint64 encProceeds, euint64 encReserve) = auction.getAuctionEncryptedOutcome(auctionId);
        assertEq(decrypt(encReserve, address(auction), AUDITOR_PK), 120);
        assertEq(decrypt(encProceeds, address(auction), AUDITOR_PK), 70_000);

        (euint64 bPrice, , , , , , ,) = auction.getBidHandles(auctionId, bob);
        vm.expectRevert();
        this.tryUserDecrypt(bPrice, AUDITOR_PK);
    }

    function test_lifecycleGuards_revertsOnInvalidActions() public {
        uint64[] memory badTicks = new uint64[](2);
        badTicks[0] = 150;
        badTicks[1] = 100;
        (externalEuint64 encRes, bytes memory resProof) = encryptUint64(100, address(auction), issuer);
        CipherClearAuction.AuctionParams memory badParams = CipherClearAuction.AuctionParams({
            assetLabel: "BAD",
            totalSupply: 100,
            priceTicks: badTicks,
            biddingDuration: 1 hours,
            maxBids: 8
        });
        vm.prank(issuer);
        vm.expectRevert(CipherClearAuction.InvalidTickLadder.selector);
        auction.createAuction(badParams, encRes, resProof);

        uint256 auctionId = _createDefaultAuction(500, 120);

        vm.expectRevert(CipherClearAuction.BiddingStillOpen.selector);
        auction.discoverClearingPrice(auctionId);

        _submitBid(auctionId, alice, 160, 200);
        EncryptedInput memory dupEnc = encryptValues(tvUint64(180), tvUint64(100), address(auction), alice);
        vm.prank(alice);
        vm.expectRevert(CipherClearAuction.DuplicateBid.selector);
        auction.submitSealedBid(auctionId, dupEnc.externalEuint64At(0), dupEnc.externalEuint64At(1), dupEnc.inputProof());

        vm.prank(alice);
        vm.expectRevert(CipherClearAuction.NotCleared.selector);
        auction.claimBidderSettlement(auctionId);

        vm.warp(block.timestamp + 1 hours + 1);
        EncryptedInput memory lateEnc = encryptValues(tvUint64(160), tvUint64(100), address(auction), bob);
        vm.prank(bob);
        vm.expectRevert(CipherClearAuction.BiddingClosed.selector);
        auction.submitSealedBid(auctionId, lateEnc.externalEuint64At(0), lateEnc.externalEuint64At(1), lateEnc.inputProof());

        auction.discoverClearingPrice(auctionId);
        vm.expectRevert(CipherClearAuction.InvalidPhase.selector);
        auction.discoverClearingPrice(auctionId);

        assertTrue(auction.allocateBids(auctionId, 4));
        vm.expectRevert(CipherClearAuction.InvalidPhase.selector);
        auction.allocateBids(auctionId, 4);

        vm.prank(alice);
        vm.expectRevert(CipherClearAuction.NotIssuer.selector);
        auction.claimIssuerProceeds(auctionId);

        vm.prank(alice);
        auction.claimBidderSettlement(auctionId);
        vm.prank(alice);
        vm.expectRevert(CipherClearAuction.AlreadySettled.selector);
        auction.claimBidderSettlement(auctionId);
    }

    function testFuzz_uniformClearing_conservationAndNoOverAllocation(
        uint8 rawP1Idx,
        uint16 rawQ1,
        uint8 rawP2Idx,
        uint16 rawQ2,
        uint8 rawResIdx
    ) public {
        uint64 supply = 500;
        uint64 reserve = defaultTicks[bound(uint256(rawResIdx), 0, 5)];
        uint256 auctionId = _createDefaultAuction(supply, reserve);

        _submitBid(auctionId, alice, defaultTicks[bound(uint256(rawP1Idx), 0, 5)], uint64(bound(uint256(rawQ1), 1, 500)));
        _submitBid(auctionId, bob, defaultTicks[bound(uint256(rawP2Idx), 0, 5)], uint64(bound(uint256(rawQ2), 1, 500)));

        vm.warp(block.timestamp + 1 hours + 1);
        _clearAndAllocate(auctionId, 4);

        _assertFuzzOutcome(auctionId, supply, reserve);

        vm.prank(alice);
        auction.claimBidderSettlement(auctionId);
        vm.prank(bob);
        auction.claimBidderSettlement(auctionId);
        vm.prank(issuer);
        auction.claimIssuerProceeds(auctionId);

        uint64 balA = decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK);
        uint64 balB = decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK);
        uint64 balI = decrypt(vault.encryptedBalanceOf(issuer), address(vault), ISSUER_PK);

        assertEq(balA + balB + balI, 400_000);
    }

    function _assertReceipt(
        uint256 auctionId,
        address bidder,
        uint256 pk,
        bool expectedAccepted,
        uint64 expectedFill,
        uint64 expectedCost,
        uint64 expectedRefund
    ) internal {
        (, , , ebool acc, euint64 fill, euint64 cost, euint64 ref,) = auction.getBidHandles(auctionId, bidder);
        assertEq(decrypt(acc, address(auction), pk), expectedAccepted);
        assertEq(decrypt(fill, address(auction), pk), expectedFill);
        assertEq(decrypt(cost, address(auction), pk), expectedCost);
        assertEq(decrypt(ref, address(auction), pk), expectedRefund);
    }

    function _assertFuzzOutcome(uint256 auctionId, uint64 supply, uint64 reserve) internal {
        (euint64 encClear, euint64 encFilled, ebool encHasCleared, euint64 encProceeds,) =
            auction.getAuctionEncryptedOutcome(auctionId);

        uint64 clearPrice = decryptPublic(encClear);
        uint64 totalFilled = decryptPublic(encFilled);
        bool cleared = decryptPublic(encHasCleared);
        uint64 proceeds = decrypt(encProceeds, address(auction), ISSUER_PK);

        assertLe(totalFilled, supply);
        if (cleared) {
            assertGe(clearPrice, reserve);
            assertEq(proceeds, clearPrice * totalFilled);
        } else {
            assertEq(clearPrice, 0);
            assertEq(totalFilled, 0);
            assertEq(proceeds, 0);
        }
    }

    function tryPublicDecrypt(euint64 handle) external returns (uint64) {
        return decryptPublic(handle);
    }

    function tryUserDecrypt(euint64 handle, uint256 pk) external returns (uint64) {
        return decrypt(handle, address(auction), pk);
    }
}
