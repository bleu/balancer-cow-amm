// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {ITokenAllocationPolicy} from '../interfaces/ITokenAllocationPolicy.sol';

/// @notice Constructor-only eligibility and allocation rules; no update authority.
contract TokenAllowlist is ITokenAllocationPolicy {
  /// @notice Per-token immutable allocation configuration.
  /// @param allowed Whether the token may be active.
  /// @param minWeightBps Minimum allocation; positive means mandatory membership.
  /// @param maxWeightBps Maximum allocation.
  struct Limits {
    bool allowed;
    uint16 minWeightBps;
    uint16 maxWeightBps;
  }
  /// @notice Constructor-defined token limits.
  mapping(address => Limits) public tokenLimits;
  /// @notice Required active tokens.
  address[] private _required;
  /// @notice Invalid or infeasible constructor configuration.
  error InvalidTokenLimits();

  constructor(
    address[] memory tokens,
    uint16[] memory minima,
    uint16[] memory maxima
  ) {
    if (tokens.length != minima.length || tokens.length != maxima.length) revert InvalidTokenLimits();
    uint256 sum;
    for (uint256 i; i < tokens.length; ++i) {
      if (
        tokens[i] == address(0) || tokenLimits[tokens[i]].allowed || minima[i] > maxima[i] || maxima[i] < 200
          || maxima[i] > 10_000
      ) revert InvalidTokenLimits();
      tokenLimits[tokens[i]] = Limits(true, minima[i], maxima[i]);
      if (minima[i] != 0) {
        _required.push(tokens[i]);
        sum += minima[i] < 200 ? 200 : minima[i];
      }
    }
    if (_required.length > 8 || sum > 10_000) revert InvalidTokenLimits();
  }

  /// @inheritdoc ITokenAllocationPolicy
  function requiredTokens() external view returns (address[] memory) {
    return _required;
  }
}
