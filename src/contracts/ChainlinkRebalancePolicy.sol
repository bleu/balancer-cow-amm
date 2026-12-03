// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IRebalancePolicy} from '../interfaces/IRebalancePolicy.sol';
import {IERC20Metadata} from '@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

/// @notice Chainlink-compatible price feed interface.
interface IRebalancePriceFeed {
  /// @notice Number of decimals in the answer.
  /// @return Feed precision.
  function decimals() external view returns (uint8);
  /// @notice Latest completed price round.
  /// @return roundId Round identifier.
  /// @return answer Price in the shared quote currency.
  /// @return startedAt Round start time.
  /// @return updatedAt Answer update time.
  /// @return answeredInRound Round providing the answer.
  function latestRoundData()
    external
    view
    returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Immutable feed configuration: zero oracle-valued loss and less than 2 bp target allocation deviation.
/// @dev All feeds must use the same quote currency. Deploy only with vetted feeds;
/// sequencer-affected networks require an external sequencer-aware feed adapter.
contract ChainlinkRebalancePolicy is IRebalancePolicy {
  /// @notice Immutable configuration for a supported token.
  /// @param feed Price feed.
  /// @param maxAge Maximum answer age in seconds.
  /// @param tokenUnit Raw token units per whole token.
  /// @param feedUnit Raw answer units per quote unit.
  struct Feed {
    IRebalancePriceFeed feed;
    uint32 maxAge;
    uint256 tokenUnit;
    uint256 feedUnit;
  }

  /// @notice Token configurations; there is no update authority.
  mapping(address token => Feed) public feeds;

  /// @notice Invalid feed, price, target or execution value.
  error InvalidRebalancePrice();

  constructor(
    address[] memory tokens,
    address[] memory priceFeeds,
    uint32[] memory maxAges
  ) {
    if (tokens.length == 0 || tokens.length != priceFeeds.length || tokens.length != maxAges.length) {
      revert InvalidRebalancePrice();
    }
    for (uint256 i; i < tokens.length; ++i) {
      uint8 tokenDecimals = IERC20Metadata(tokens[i]).decimals();
      uint8 feedDecimals = IRebalancePriceFeed(priceFeeds[i]).decimals();
      if (tokenDecimals > 18 || feedDecimals > 18 || maxAges[i] == 0 || address(feeds[tokens[i]].feed) != address(0)) {
        revert InvalidRebalancePrice();
      }
      feeds[tokens[i]] = Feed(IRebalancePriceFeed(priceFeeds[i]), maxAges[i], 10 ** tokenDecimals, 10 ** feedDecimals);
    }
  }

  /// @inheritdoc IRebalancePolicy
  function validateTargets(
    address[2] calldata tokens,
    uint256[2] calldata balances,
    uint256[2] calldata targets,
    uint256[2] calldata weights
  ) external view {
    uint256 sellPrice = _price(tokens[0]);
    uint256 buyPrice = _price(tokens[1]);
    uint256 original = _value(tokens[0], balances[0], sellPrice) + _value(tokens[1], balances[1], buyPrice);
    uint256 sellValue = _value(tokens[0], targets[0], sellPrice);
    uint256 total = sellValue + _value(tokens[1], targets[1], buyPrice);
    // Comparing floored basis-point allocations within one permits actual
    // allocation deviation of less than two basis points.
    uint256 allocation = Math.mulDiv(sellValue, 10_000, total);
    uint256 targetAllocation = Math.mulDiv(weights[0], 10_000, weights[0] + weights[1]);
    if (
      original == 0 || total < original
        || Math.max(allocation, targetAllocation) - Math.min(allocation, targetAllocation) > 1
    ) {
      revert InvalidRebalancePrice();
    }
  }

  /// @inheritdoc IRebalancePolicy
  function validateTrade(
    address sellToken,
    address buyToken,
    uint256 sold,
    uint256 bought
  ) external view {
    // Round outgoing value up and incoming value down; dust cannot buy a loss exemption.
    uint256 outgoing = Math.mulDiv(sold, _price(sellToken), feeds[sellToken].tokenUnit, Math.Rounding.Ceil);
    if (_value(buyToken, bought, _price(buyToken)) < outgoing) revert InvalidRebalancePrice();
  }

  /// @notice Reads a fresh positive price normalized to 18 decimals.
  /// @param token Token to price.
  /// @return Normalized quote price per whole token.
  function _price(
    address token
  ) private view returns (uint256) {
    Feed memory config = feeds[token];
    if (address(config.feed) == address(0)) revert InvalidRebalancePrice();
    (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = config.feed.latestRoundData();
    if (
      answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > config.maxAge
        || answeredInRound < roundId
    ) {
      revert InvalidRebalancePrice();
    }
    return Math.mulDiv(uint256(answer), 1e18, config.feedUnit);
  }

  /// @notice Converts a raw token amount to quote value, rounding down.
  /// @param token Token to value.
  /// @param amount Raw amount.
  /// @param price Normalized price.
  /// @return Quote value with 18 decimals.
  function _value(
    address token,
    uint256 amount,
    uint256 price
  ) private view returns (uint256) {
    return Math.mulDiv(amount, price, feeds[token].tokenUnit);
  }
}
