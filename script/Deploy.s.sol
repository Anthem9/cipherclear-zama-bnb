// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Script, console2} from "forge-std/Script.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {CipherStableVault} from "../src/CipherStableVault.sol";
import {CipherClearAuction} from "../src/CipherClearAuction.sol";

/// @title DeployCipherClear
/// @notice Deploys CipherStableVault + CipherClearAuction on BNB Smart Chain Testnet (chainId 97),
///         BNB Smart Chain Mainnet (chainId 56), or local Anvil (chainId 31337).
///         Defaults to Zama's deployed BSC Testnet USDCMock (0xf468c93b4f9c5fc72698d0674b7c5c61ced124dc)
///         when running on chainId 97 unless `DEPLOY_FRESH_MOCK_USDC=true` is set.
contract DeployCipherClear is Script {
    address public constant ZAMA_BSC_TESTNET_USDC_MOCK = 0xF468c93b4F9c5Fc72698d0674B7C5c61ceD124DC;

    function run() external returns (address underlyingToken, CipherStableVault vault, CipherClearAuction auction) {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        bool deployFreshMock = vm.envOr("DEPLOY_FRESH_MOCK_USDC", false);

        vm.startBroadcast(deployerKey);

        if (block.chainid == 97 && !deployFreshMock) {
            underlyingToken = vm.envOr("UNDERLYING_USDC", ZAMA_BSC_TESTNET_USDC_MOCK);
        } else {
            MockUSDC mock = new MockUSDC();
            underlyingToken = address(mock);
        }

        vault = new CipherStableVault(underlyingToken, "CipherClear Confidential USDC", "ccUSDC");
        auction = new CipherClearAuction(address(vault));

        vm.stopBroadcast();

        console2.log("Chain ID:", block.chainid);
        console2.log("Underlying Stablecoin:", underlyingToken);
        console2.log("CipherStableVault:", address(vault));
        console2.log("CipherClearAuction:", address(auction));
        console2.log("Zama Protocol ID:", auction.confidentialProtocolId());
    }
}
