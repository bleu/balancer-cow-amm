// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBPool} from '../interfaces/IBPool.sol';
import {BToken} from './BToken.sol';

/// @notice Shared base storage for the pool and its immutable lifecycle module.
abstract contract BPoolState is BToken {
  /// @dev Has CONTROL role
  address internal _controller;
  /// @dev Fee for swapping
  uint256 internal _swapFee;
  /// @dev Status of the pool. True if finalized, False otherwise
  bool internal _finalized;
  /// @dev Array of bound tokens
  address[] internal _tokens;
  /// @dev Metadata for each bound token
  mapping(address => IBPool.Record) internal _records;
  /// @dev Sum of all token weights
  uint256 internal _totalWeight;

  constructor(
    string memory name,
    string memory symbol
  ) BToken(name, symbol) {}
}
