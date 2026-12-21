// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {LendingVault} from "../src/LendingVault.sol";
import {HelperConfig} from "./HelperConfig.s.sol";

/// @notice Deploys LendingVault using HelperConfig.
contract DeployLendingVault is Script {
    function run() external returns (LendingVault vault, HelperConfig helperConfig) {
        helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig(msg.sender);

        vm.startBroadcast();
        vault = new LendingVault(config.weth, config.usdc, config.priceFeed, config.owner);
        vm.stopBroadcast();
    }
}
