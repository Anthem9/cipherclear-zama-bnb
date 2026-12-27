// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {euint64, externalEuint64} from "encrypted-types/EncryptedTypes.sol";
import {TestFhevm} from "@fhevm/forge/TestFhevm.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {CipherStableVault} from "../src/CipherStableVault.sol";

contract CipherStableVaultTest is TestFhevm {
    MockUSDC internal usdc;
    CipherStableVault internal vault;

    uint256 internal constant ALICE_PK = 0xA11CE;
    uint256 internal constant BOB_PK = 0xB0B;
    uint256 internal constant CHARLIE_PK = 0xC4A71E;
    uint256 internal constant AUDITOR_PK = 0xAD1707;

    address internal alice;
    address internal bob;
    address internal charlie;
    address internal auditor;

    function setUp() public override {
        super.setUp();
        alice = vm.addr(ALICE_PK);
        bob = vm.addr(BOB_PK);
        charlie = vm.addr(CHARLIE_PK);
        auditor = vm.addr(AUDITOR_PK);

        usdc = new MockUSDC();
        vault = new CipherStableVault(address(usdc), "CipherClear Confidential USDC", "ccUSDC");

        usdc.mint(alice, 1_000_000);
        usdc.mint(bob, 500_000);

        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(vault), type(uint256).max);
    }

    function test_wrapAndUserPrivateDecrypt() public {
        vm.prank(alice);
        vault.wrap(250_000);

        assertEq(vault.totalWrappedSupply(), 250_000);
        assertEq(usdc.balanceOf(address(vault)), 250_000);

        euint64 handle = vault.encryptedBalanceOf(alice);
        assertEq(decrypt(handle, address(vault), ALICE_PK), 250_000);
    }

    function test_confidentialTransfer_success() public {
        vm.prank(alice);
        vault.wrap(300_000);

        (externalEuint64 encAmt, bytes memory proof) = encryptUint64(125_000, address(vault), alice);

        vm.prank(alice);
        vault.confidentialTransfer(bob, encAmt, proof);

        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 175_000);
        assertEq(decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK), 125_000);
    }

    function test_confidentialTransfer_branchlessInsufficientBalanceNoRevert() public {
        vm.prank(alice);
        vault.wrap(50_000);

        // Attempt to transfer 200,000 (> 50,000 balance): MUST NOT revert (no revert-oracle leakage)
        (externalEuint64 encAmt, bytes memory proof) = encryptUint64(200_000, address(vault), alice);

        vm.prank(alice);
        vault.confidentialTransfer(bob, encAmt, proof);

        // Both balances stay untouched (encrypted 0 transferred)
        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 50_000);
        assertEq(decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK), 0);
    }

    function test_confidentialTransfer_selfTransferPreservesBalance() public {
        vm.prank(alice);
        vault.wrap(75_000);

        (externalEuint64 encAmt, bytes memory proof) = encryptUint64(25_000, address(vault), alice);
        vm.prank(alice);
        vault.confidentialTransfer(alice, encAmt, proof);

        assertEq(decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK), 75_000);
    }

    function test_privacyACL_unauthorizedThirdPartyCannotDecryptBalance() public {
        vm.prank(alice);
        vault.wrap(420_000);

        euint64 aliceHandle = vault.encryptedBalanceOf(alice);

        // Charlie has no ACL permission on Alice's balance handle -> decrypt MUST revert
        vm.expectRevert();
        this.attemptUserDecrypt(aliceHandle, CHARLIE_PK);

        // Balance is also NOT publicly decryptable
        vm.expectRevert();
        this.attemptPublicDecrypt(aliceHandle);
    }

    function test_selectiveAuditAccess_grantsAuditorDecryptionOnly() public {
        vm.prank(alice);
        vault.wrap(333_000);

        vm.prank(alice);
        vault.grantBalanceAuditAccess(auditor);

        euint64 aliceHandle = vault.encryptedBalanceOf(alice);
        assertEq(decrypt(aliceHandle, address(vault), AUDITOR_PK), 333_000);

        // Unauthorized third party is still blocked
        vm.expectRevert();
        this.attemptUserDecrypt(aliceHandle, CHARLIE_PK);
    }

    function test_operatorLifecycle_expiryAndUnauthorizedReverts() public {
        vm.prank(alice);
        vault.wrap(100_000);

        assertFalse(vault.isOperator(alice, bob));

        uint48 expiry = uint48(block.timestamp + 3600);
        vm.prank(alice);
        vault.setOperator(bob, expiry);
        assertTrue(vault.isOperator(alice, bob));

        vm.warp(expiry + 1);
        assertFalse(vault.isOperator(alice, bob));

        euint64 aliceBalHandle = vault.encryptedBalanceOf(alice);
        vm.prank(bob);
        vm.expectRevert(CipherStableVault.NotAuthorizedOperator.selector);
        vault.pullEncryptedEscrow(alice, bob, aliceBalHandle);
    }

    function test_wrapValidation_zeroAmountReverts() public {
        vm.prank(alice);
        vm.expectRevert(CipherStableVault.ZeroAmount.selector);
        vault.wrap(0);
    }

    function testFuzz_confidentialTransfer_conservationOfSupply(uint32 rawWrap, uint32 rawSend) public {
        uint64 wrapAmt = uint64(bound(uint256(rawWrap), 1, 500_000));
        uint64 sendAmt = uint64(bound(uint256(rawSend), 0, 750_000));

        vm.prank(alice);
        vault.wrap(wrapAmt);

        (externalEuint64 encAmt, bytes memory proof) = encryptUint64(sendAmt, address(vault), alice);
        vm.prank(alice);
        vault.confidentialTransfer(bob, encAmt, proof);

        uint64 balA = decrypt(vault.encryptedBalanceOf(alice), address(vault), ALICE_PK);
        uint64 balB = decrypt(vault.encryptedBalanceOf(bob), address(vault), BOB_PK);

        assertEq(balA + balB, wrapAmt);
        if (sendAmt <= wrapAmt) {
            assertEq(balB, sendAmt);
            assertEq(balA, wrapAmt - sendAmt);
        } else {
            assertEq(balB, 0);
            assertEq(balA, wrapAmt);
        }
    }

    // External wrappers so vm.expectRevert catches internal FHEVM cheatcode reverts cleanly
    function attemptUserDecrypt(euint64 handle, uint256 pk) external returns (uint64) {
        return decrypt(handle, address(vault), pk);
    }

    function attemptPublicDecrypt(euint64 handle) external returns (uint64) {
        return decryptPublic(handle);
    }
}
