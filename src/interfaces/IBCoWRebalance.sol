// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {GPv2Order} from '@cowprotocol/libraries/GPv2Order.sol';

/// @notice Pairwise weight transitions with supply-scaled reserve targets.
interface IBCoWRebalance {
  /// @notice Proposal activated and ordinary trading suspended.
  /// @param id Proposal identity.
  /// @param sellToken Outgoing token.
  /// @param buyToken Incoming token.
  event RebalanceProposed(uint256 indexed id, address indexed sellToken, address indexed buyToken);
  /// @notice A proposal completed or was safely cancelled.
  /// @param id Proposal identity.
  /// @param completed Whether new weights were activated.
  event RebalanceClosed(uint256 indexed id, bool completed);
  /// @notice Liquidity changed while a proposal was pending.
  /// @param id Proposal identity.
  /// @param revision New liquidity revision.
  event RebalanceLiquidityChanged(uint256 indexed id, uint256 revision);
  /// @notice The creator configured a policy before finalization.
  /// @param policy Frozen policy address.
  event TokenPolicySet(address indexed policy);
  /// @notice Active membership changed after a completed proposal.
  /// @param token Token added or removed.
  /// @param active Whether the token is now active.
  event TokenMembershipChanged(address indexed token, bool active);

  /// @notice A persistent proposal blocks ordinary trading.
  error RebalancePending();
  /// @notice Proposal, timing, authority or reserve requirements are invalid.
  error InvalidRebalance();
  /// @notice Reserve floors have not yet been reached.
  error RebalanceTargetsNotMet();

  /// @notice A committed target allocation with supply-scaled reserve floors.
  /// @param id Monotonic proposal identity.
  /// @param revision Liquidity revision invalidating unfilled orders.
  /// @param sellToken Outgoing token.
  /// @param buyToken Incoming token.
  /// @param sellTarget Original outgoing reserve floor.
  /// @param buyTarget Original incoming reserve floor.
  /// @param supply BPT supply at proposal time.
  /// @param sellWeight Final outgoing token weight.
  /// @param buyWeight Final incoming token weight.
  /// @param deadline Last execution time; completion remains available afterward.
  struct Rebalance {
    uint256 id;
    uint256 revision;
    address sellToken;
    address buyToken;
    uint256 sellTarget;
    uint256 buyTarget;
    uint256 supply;
    uint256 sellWeight;
    uint256 buyWeight;
    uint32 deadline;
  }

  /// @notice The pair transition to execute.
  enum RebalanceKind {
    Reweight,
    AddToken,
    RemoveToken
  }

  /// @notice Curator request; targets are derived by the pool.
  /// @param kind Membership operation.
  /// @param sellToken Outgoing active token.
  /// @param buyToken Incoming token.
  /// @param sellWeightAfter Final outgoing denormalized weight.
  /// @param initialPriceNumerator Raw buy units in the curator's addition price.
  /// @param initialPriceDenominator Raw sell units in the curator's addition price.
  /// @param deadline Last execution time.
  struct RebalanceRequest {
    RebalanceKind kind;
    address sellToken;
    address buyToken;
    uint256 sellWeightAfter;
    uint256 initialPriceNumerator;
    uint256 initialPriceDenominator;
    uint32 deadline;
  }

  /// @notice Freeze optional eligibility/allocation rules before finalization.
  /// @param policy Immutable policy, or zero for unrestricted eligibility.
  function setTokenPolicy(
    address policy
  ) external;
  /// @notice Propose one pair transition at a fixed reference price.
  /// @param request Requested weights, membership and optional addition price.
  function proposeRebalance(
    RebalanceRequest calldata request
  ) external;
  /// @notice Current target reserves after proportional joins and exits.
  /// @return sellMinimum Minimum outgoing reserve.
  /// @return buyMinimum Minimum incoming reserve.
  function rebalanceTargets() external view returns (uint256 sellMinimum, uint256 buyMinimum);
  /// @notice Authenticate an exact fill-or-kill order before settlement.
  /// @param order Zero-appData order.
  /// @param proposalId Proposal identity.
  /// @param revision Liquidity revision.
  /// @param epoch Revocable signing epoch.
  /// @param authorization Curator pre-hook signature.
  function startRebalance(
    GPv2Order.Data memory order,
    uint256 proposalId,
    uint256 revision,
    uint256 epoch,
    bytes memory authorization
  ) external;
  /// @notice Permissionlessly activate committed weights once targets are met.
  function endRebalance() external;
  /// @notice Permissionlessly cancel an expired proposal with restored reserves.
  function cancelRebalance() external;
}
