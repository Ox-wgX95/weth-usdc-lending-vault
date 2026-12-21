// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";
import {MockV3Aggregator} from "../test/mocks/MockV3Aggregator.sol";

/// @notice Resolves deployment parameters: deploys mocks on Anvil (31337) or reads env vars on live networks.
contract HelperConfig is Script {
    struct NetworkConfig {
        address weth;
        address usdc;
        address priceFeed;
        address owner;
    }

    uint256 public constant ANVIL_CHAIN_ID = 31337;
    uint8 public constant ETH_USD_DECIMALS = 8;
    int256 public constant ETH_USD_INITIAL_PRICE = 2000e8;

    NetworkConfig private s_activeAnvilConfig;

    function getConfig() external returns (NetworkConfig memory) {
        return getConfig(msg.sender);
    }

    function getConfig(address defaultAnvilOwner) public returns (NetworkConfig memory) {
        if (block.chainid == ANVIL_CHAIN_ID) return getOrCreateAnvilConfig(defaultAnvilOwner);
        return getEnvConfig();
    }

    // Reads OWNER_ADDRESS explicitly on live chains so parameterless vm.startBroadcast() never falls back to DEFAULT_SENDER.
    function getEnvConfig() public view returns (NetworkConfig memory) {
        return NetworkConfig({
            weth: vm.envAddress("WETH_ADDRESS"),
            usdc: vm.envAddress("USDC_ADDRESS"),
            priceFeed: vm.envAddress("ETH_USD_PRICE_FEED"),
            owner: vm.envAddress("OWNER_ADDRESS")
        });
    }

    function getOrCreateAnvilConfig(address defaultOwner) public returns (NetworkConfig memory config) {
        address resolvedOwner = vm.envOr("OWNER_ADDRESS", defaultOwner);
        if (s_activeAnvilConfig.priceFeed != address(0)) {
            config = s_activeAnvilConfig;
            config.owner = resolvedOwner;
            return config;
        }

        vm.startBroadcast();
        MockERC20 weth = new MockERC20("Wrapped Ether", "WETH", 18);
        MockERC20 usdc = new MockERC20("USD Coin", "USDC", 6);
        MockV3Aggregator priceFeed = new MockV3Aggregator(ETH_USD_DECIMALS, ETH_USD_INITIAL_PRICE);
        vm.stopBroadcast();

        s_activeAnvilConfig = NetworkConfig({
            weth: address(weth), usdc: address(usdc), priceFeed: address(priceFeed), owner: resolvedOwner
        });
        return s_activeAnvilConfig;
    }
}
