// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

/// @notice Independent pricing policy fixed before a pool is finalized.
interface IRebalancePolicy {
  /// @notice Checks target value and allocation against fresh independent prices.
  /// @param tokens Outgoing and incoming tokens.
  /// @param balances Current pair reserves.
  /// @param targets Proposed minimum pair reserves.
  /// @param weights Proposed pair weights.
  function validateTargets(
    address[2] calldata tokens,
    uint256[2] calldata balances,
    uint256[2] calldata targets,
    uint256[2] calldata weights
  ) external view;

  /// @notice Rejects execution below the independently priced value of the sale.
  /// @param sellToken Outgoing token.
  /// @param buyToken Incoming token.
  /// @param sold Exact outgoing amount.
  /// @param bought Minimum incoming amount.
  function validateTrade(
    address sellToken,
    address buyToken,
    uint256 sold,
    uint256 bought
  ) external view;
}
