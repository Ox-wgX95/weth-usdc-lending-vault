// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";

/// @title OracleLib
/// @notice Fail-closed validator for Chainlink ETH/USD price feeds.
library OracleLib {
    error OracleLib__InvalidPrice(int256 answer);
    error OracleLib__IncompleteRound(uint80 roundId, uint80 answeredInRound);
    error OracleLib__InvalidTimestamp();
    error OracleLib__FutureTimestamp(uint256 updatedAt, uint256 currentTime);
    error OracleLib__StalePrice(uint256 updatedAt, uint256 currentTime);
    error OracleLib__InvalidDecimals(uint8 expected, uint8 actual);

    uint256 internal constant TIMEOUT = 3 hours;
    uint8 internal constant EXPECTED_DECIMALS = 8;

    /// @notice Reverts unless `feed.decimals() == EXPECTED_DECIMALS`.
    /// @param feed Price feed to validate.
    function checkDecimals(AggregatorV3Interface feed) internal view {
        uint8 actual = feed.decimals();
        if (actual != EXPECTED_DECIMALS) revert OracleLib__InvalidDecimals(EXPECTED_DECIMALS, actual);
    }

    /// @notice Returns the latest validated price scaled to 8 decimals.
    /// @param feed Price feed to query.
    /// @return price Validated positive price.
    function getValidatedPrice(AggregatorV3Interface feed) internal view returns (uint256 price) {
        checkDecimals(feed);
        // forge-lint: disable-next-line(unused-return)
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = feed.latestRoundData();

        if (answer <= 0) revert OracleLib__InvalidPrice(answer);
        if (updatedAt == 0) revert OracleLib__InvalidTimestamp();
        uint256 currentTime = block.timestamp;
        // Checked before subtracting from currentTime to prevent underflow.
        // forge-lint: disable-next-line(block-timestamp)
        if (updatedAt > currentTime) revert OracleLib__FutureTimestamp(updatedAt, currentTime);
        if (answeredInRound < roundId) revert OracleLib__IncompleteRound(roundId, answeredInRound);
        uint256 age;
        unchecked {
            // Safe: updatedAt <= currentTime checked above.
            age = currentTime - updatedAt;
        }
        // forge-lint: disable-next-line(block-timestamp)
        if (age > TIMEOUT) revert OracleLib__StalePrice(updatedAt, currentTime);

        // Safe: answer > 0 checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        price = uint256(answer);
    }
}
