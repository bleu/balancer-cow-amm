// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWRebalance} from '../interfaces/IBCoWRebalance.sol';
import {ITokenAllocationPolicy} from '../interfaces/ITokenAllocationPolicy.sol';
import {BCoWRebalanceMath} from './BCoWRebalanceMath.sol';
import {BPoolState} from './BPoolState.sol';

/// @notice Identical storage layout shared by the pool and immutable delegate module.
abstract contract BCoWRebalanceState is BPoolState {
  /// @notice Reference-price and token-membership capability version.
  uint256 public constant REBALANCE_VERSION = 2;
  /// @notice Optional allocation policy frozen at finalization; zero allows any supported token.
  ITokenAllocationPolicy public tokenPolicy;
  /// @notice Pending transition mode; meaningful only while a proposal exists.
  IBCoWRebalance.RebalanceKind public rebalanceKind;
  /// @notice Proposal-time price factors, independent of proportional liquidity changes.
  BCoWRebalanceMath.ReferencePrice public rebalanceReference;
  /// @notice Pending proposal; zero ID means ordinary operation.
  IBCoWRebalance.Rebalance public rebalance;
  /// @notice Monotonic identity, never reused after completion or cancellation.
  uint256 internal _rebalanceNonce;
  /// @notice Earliest next proposal time; at most one proposal per day.
  uint256 internal _nextRebalanceAt;
  /// @notice Configuration revision included in ordinary order signatures.
  uint256 public configuration;
  /// @notice Original all-token balances for safe restoration and third-token protection.
  mapping(address token => uint256 balance) internal _restoration;
}
