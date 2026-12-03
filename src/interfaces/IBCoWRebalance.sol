// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {GPv2Order} from '@cowprotocol/libraries/GPv2Order.sol';

/// @notice Pairwise weight transitions with supply-scaled reserve targets.
interface IBCoWRebalance {
  /// @notice Configure independent pricing before pool finalization.
  /// @param policy Reviewed policy contract, or zero to disable.
  function setRebalancePolicy(
    address policy
  ) external;
  /// @notice Propose a curator-authorized change to one bound pair.
  /// @param sellToken Outgoing token.
  /// @param buyToken Incoming token.
  /// @param targets Minimum pair balances at current supply.
  /// @param sellWeight Final outgoing denormalized weight.
  /// @param deadline Last execution time.
  function proposeRebalance(
    address sellToken,
    address buyToken,
    uint256[2] calldata targets,
    uint256 sellWeight,
    uint32 deadline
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
