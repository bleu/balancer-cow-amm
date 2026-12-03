// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

/// @notice Immutable token eligibility and normalized allocation bounds.
interface ITokenAllocationPolicy {
  /// @notice Reads a token's eligibility and allocation bounds.
  /// @param token ERC-20 asset.
  /// @return allowed Whether the token can participate.
  /// @return minWeightBps Required minimum; positive values make membership mandatory.
  /// @return maxWeightBps Maximum normalized weight in basis points.
  function tokenLimits(
    address token
  ) external view returns (bool allowed, uint16 minWeightBps, uint16 maxWeightBps);

  /// @notice Enumerates tokens that must be active.
  /// @return Tokens with positive minimum allocations.
  function requiredTokens() external view returns (address[] memory);
}
