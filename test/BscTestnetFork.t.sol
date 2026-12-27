// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {IERC20Minimal} from "../src/interfaces/IERC20Minimal.sol";
import {CipherStableVault} from "../src/CipherStableVault.sol";
import {CipherClearAuction} from "../src/CipherClearAuction.sol";

/// @title BscTestnetForkTest
/// @notice Verifies CipherClear deployment & live Zama Protocol v0.14 integration directly on a
///         LIVE fork of BNB Smart Chain Testnet (chainId 97) with zero spend and zero external writes.
contract BscTestnetForkTest is Test {
    // Official Zama Protocol v0.14 contracts on BNB Smart Chain Testnet (chainId 97)
    address internal constant ZAMA_BSC_ACL = 0x9Adac873Ae2f737AF011f0778305Cff0B220ac36;
    address internal constant ZAMA_BSC_EXECUTOR = 0x24f6bBCd97E2FE90E43cb9C32B89A9828d8Ece08;
    address internal constant ZAMA_BSC_KMS = 0x1F7CAD0c05fDED5F988683AdfDB4F242b310cdcB;
    address internal constant ZAMA_BSC_PROTOCOL_CONFIG = 0xC320dd3d4e15D8E4c20dff42fE09Aa936A88b3ED;
    address internal constant ZAMA_BSC_REGISTRY = 0x84c5B9669b1BA109D31096c64AFEF1473Ac4Db43;
    address internal constant ZAMA_BSC_CUSDC_MOCK = 0xbD875FBC6048461f703691793049Da082CeF9e78;
    address internal constant ZAMA_BSC_USDC_MOCK = 0xF468c93b4F9c5Fc72698d0674B7C5c61ceD124DC;

    bool internal forked;

    function setUp() public {
        if (vm.envOr("RUN_BSC_FORK", false)) {
            vm.createSelectFork("bnb_smart_chain_testnet");
            forked = true;
        }
    }

    function test_bscTestnetFork_verifyLiveZamaProtocolStack() public {
        vm.skip(!forked);

        assertEq(block.chainid, 97);
        assertGt(block.number, 50_000_000);
        assertGt(ZAMA_BSC_ACL.code.length, 0);
        assertGt(ZAMA_BSC_EXECUTOR.code.length, 0);
        assertGt(ZAMA_BSC_KMS.code.length, 0);
        assertGt(ZAMA_BSC_PROTOCOL_CONFIG.code.length, 0);
        assertGt(ZAMA_BSC_REGISTRY.code.length, 0);
        assertGt(ZAMA_BSC_CUSDC_MOCK.code.length, 0);
        assertGt(ZAMA_BSC_USDC_MOCK.code.length, 0);
    }

    function test_bscTestnetFork_deployCipherClearBoundToLiveZamaUsdcAndProtocolId() public {
        vm.skip(!forked);

        // Deploy CipherStableVault wrapping Zama's live BSC Testnet USDCMock and CipherClearAuction
        CipherStableVault vault =
            new CipherStableVault(ZAMA_BSC_USDC_MOCK, "CipherClear Confidential USDC", "ccUSDC");
        CipherClearAuction auction = new CipherClearAuction(address(vault));

        // ZamaMultiChainConfig auto-routes chainId 97 -> Zama Testnet Protocol ID 10001
        assertEq(vault.confidentialProtocolId(), 10001);
        assertEq(auction.confidentialProtocolId(), 10001);
        assertEq(address(vault.underlying()), ZAMA_BSC_USDC_MOCK);
        assertEq(address(auction.vault()), address(vault));
        assertEq(IERC20Minimal(ZAMA_BSC_USDC_MOCK).decimals(), 6);
    }
}
