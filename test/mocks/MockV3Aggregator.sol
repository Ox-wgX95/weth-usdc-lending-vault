// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";

/// @notice Configurable Chainlink AggregatorV3 mock for testing and local Anvil deployments.
contract MockV3Aggregator is AggregatorV3Interface {
    struct RoundData {
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredInRound;
    }

    uint256 public constant VERSION = 4;

    uint8 private s_decimals;
    uint80 private s_latestRoundId;
    mapping(uint80 roundId => RoundData) private s_rounds;

    constructor(uint8 decimals_, int256 initialAnswer) {
        s_decimals = decimals_;
        updateAnswer(initialAnswer);
    }

    function updateAnswer(int256 answer) public {
        uint80 roundId = s_latestRoundId + 1;
        s_latestRoundId = roundId;
        s_rounds[roundId] = RoundData(answer, block.timestamp, block.timestamp, roundId);
    }

    function updateRoundData(
        uint80 roundId,
        int256 answer,
        uint256 startedAt,
        uint256 updatedAt,
        uint80 answeredInRound
    ) external {
        s_latestRoundId = roundId;
        s_rounds[roundId] = RoundData(answer, startedAt, updatedAt, answeredInRound);
    }

    function setDecimals(uint8 decimals_) external {
        s_decimals = decimals_;
    }

    function decimals() external view returns (uint8) {
        return s_decimals;
    }

    function description() external pure returns (string memory) {
        return "MockV3Aggregator ETH / USD";
    }

    function version() external pure returns (uint256) {
        return VERSION;
    }

    function getRoundData(uint80 requestedRoundId) external view returns (uint80, int256, uint256, uint256, uint80) {
        RoundData memory round = s_rounds[requestedRoundId];
        return (requestedRoundId, round.answer, round.startedAt, round.updatedAt, round.answeredInRound);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint80 roundId = s_latestRoundId;
        RoundData memory round = s_rounds[roundId];
        return (roundId, round.answer, round.startedAt, round.updatedAt, round.answeredInRound);
    }
}
