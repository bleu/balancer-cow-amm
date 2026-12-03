// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWRebalance} from '../interfaces/IBCoWRebalance.sol';
import {IBPool} from '../interfaces/IBPool.sol';
import {ITokenAllocationPolicy} from '../interfaces/ITokenAllocationPolicy.sol';
import {BCoWRebalanceMath} from './BCoWRebalanceMath.sol';
import {BCoWRebalanceState} from './BCoWRebalanceState.sol';
import {BPoolState} from './BPoolState.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

/// @notice Pool immutables and authenticated lifecycle callback.
interface IMembershipPool {
  /// @notice Creator authorized to choose initialization policy.
  /// @return Creator address.
  function creator() external view returns (address);
  /// @notice Current authorized proposer.
  /// @return Curator address.
  function curator() external view returns (address);
  /// @notice Immutable per-pool stateless verifier.
  /// @return Verifier address.
  function rebalanceValidator() external view returns (address);
  /// @notice Authenticated callback invalidating consumed authorizations.
  /// @param completed Whether new weights were activated.
  function closeRebalance(
    bool completed
  ) external;
  /// @notice Supply-scaled committed reserve floors.
  /// @return sellFloor Outgoing floor.
  /// @return buyFloor Incoming floor.
  function rebalanceTargets() external view returns (uint256 sellFloor, uint256 buyFloor);
  /// @notice Configured settlement hook trampoline.
  /// @return Trampoline address.
  function hooksTrampoline() external view returns (address);
  /// @notice Configured CoW settlement.
  /// @return Settlement address.
  function SOLUTION_SETTLER() external view returns (address);
  /// @notice Relayer approved for active assets.
  /// @return Relayer address.
  function VAULT_RELAYER() external view returns (address);
}

/// @notice Immutable shared lifecycle implementation, delegatecalled by each pool.
/// @dev Shares BCoWRebalanceState exactly; never deployed or selected by a curator.
contract BCoWRebalanceModule is BCoWRebalanceState {
  using SafeERC20 for IERC20;
  /// @notice Original deployment address used to reject direct lifecycle calls.
  address private immutable _SELF;
  /// @notice Same transient mutex slot used by BPool.
  uint256 private constant _LOCK_SLOT = 0x3f8f4c536ce1b925b469af1b09a44da237dab5bbc584585648c12be1ca25a8c4;
  /// @notice Unlocked mutex value.
  bytes32 private constant _MUTEX_FREE = bytes32(0);
  /// @notice Generic mutex value during callbacks.
  bytes32 private constant _MUTEX_TAKEN = bytes32(uint256(1));

  constructor() BPoolState('', '') {
    _SELF = address(this);
  }

  /// @notice Requires execution in the calling pool context.
  modifier onlyDelegate() {
    if (address(this) == _SELF) revert IBCoWRebalance.InvalidRebalance();
    _;
  }
  /// @notice Guards mutation with the pool transient mutex.
  modifier _lock_() {
    if (_getLock() != _MUTEX_FREE) revert IBPool.BPool_Reentrancy();
    _setLock(_MUTEX_TAKEN);
    _;
    _setLock(_MUTEX_FREE);
  }
  /// @notice Allows configuration only before pool initialization completes.
  modifier _notFinalized_() {
    if (_finalized) revert IBPool.BPool_PoolIsFinalized();
    _;
  }
  /// @notice Requires an initialized pool.
  modifier _finalized_() {
    if (!_finalized) revert IBPool.BPool_PoolNotFinalized();
    _;
  }

  /// @notice Configures immutable allocation rules before finalization.
  /// @param policy Immutable policy or zero for unrestricted eligibility.
  function setTokenPolicy(
    address policy
  ) external onlyDelegate _lock_ _notFinalized_ {
    if (msg.sender != IMembershipPool(address(this)).creator() || (policy != address(0) && policy.code.length == 0)) {
      revert IBCoWRebalance.InvalidRebalance();
    }
    tokenPolicy = ITokenAllocationPolicy(policy);
    emit IBCoWRebalance.TokenPolicySet(policy);
  }

  /// @notice Commits one curator-authorized pair transition and reference price.
  /// @param request Membership operation, weights, initial price and deadline.
  function proposeRebalance(
    IBCoWRebalance.RebalanceRequest calldata request
  ) external onlyDelegate _lock_ _finalized_ {
    if (
      msg.sender != IMembershipPool(address(this)).curator() || rebalance.id != 0 || totalSupply() == 0
        || block.timestamp < _nextRebalanceAt || request.deadline <= block.timestamp
        || request.deadline > block.timestamp + 5 minutes || request.sellToken == request.buyToken
        || !_records[request.sellToken].bound
    ) revert IBCoWRebalance.InvalidRebalance();
    (IBCoWRebalance.Rebalance memory proposal, BCoWRebalanceMath.ReferencePrice memory snapshot) =
      BCoWRebalanceMath(IMembershipPool(address(this)).rebalanceValidator()).prepareProposal(address(this), request);
    proposal.id = ++_rebalanceNonce;
    proposal.supply = totalSupply();
    rebalance = proposal;
    rebalanceKind = request.kind;
    rebalanceReference = snapshot;
    for (uint256 i; i < _tokens.length; ++i) {
      _restoration[_tokens[i]] = IERC20(_tokens[i]).balanceOf(address(this));
    }
    _nextRebalanceAt = block.timestamp + 1 days;
    ++configuration;

    emit IBCoWRebalance.RebalanceProposed(rebalance.id, request.sellToken, request.buyToken);
  }

  /// @notice Permissionless completion; works even when the settlement omitted its post-hook.
  /// @dev Retains an existing transaction mutex until transaction end. During token
  /// callbacks only a rebalance's exact order-hash lock is accepted, not a generic mutex.
  function endRebalance() external onlyDelegate {
    bytes32 previousLock = _getLock();
    if (previousLock != _MUTEX_FREE && !_isRebalancePostContext(previousLock)) revert IBPool.BPool_Reentrancy();
    _setLock(_MUTEX_TAKEN);
    IBCoWRebalance.Rebalance storage proposal = rebalance;
    if (proposal.id == 0) revert IBCoWRebalance.InvalidRebalance();
    (uint256 sellFloor, uint256 buyFloor) = IMembershipPool(address(this)).rebalanceTargets();
    uint256 sellBalance = IERC20(proposal.sellToken).balanceOf(address(this));
    if (
      sellBalance < sellFloor || IERC20(proposal.buyToken).balanceOf(address(this)) < buyFloor
        || (rebalanceKind == IBCoWRebalance.RebalanceKind.RemoveToken && sellBalance != 0)
    ) revert IBCoWRebalance.RebalanceTargetsNotMet();
    _checkRestoration(false);
    BCoWRebalanceMath(IMembershipPool(address(this)).rebalanceValidator()).validatePoolPortfolio(address(this), true);
    if (rebalanceKind == IBCoWRebalance.RebalanceKind.AddToken) {
      _records[proposal.buyToken] = IBPool.Record(true, _tokens.length, proposal.buyWeight);
      _tokens.push(proposal.buyToken);
      _setMembershipApproval(proposal.buyToken, true);
      emit IBCoWRebalance.TokenMembershipChanged(proposal.buyToken, true);
    }
    if (rebalanceKind == IBCoWRebalance.RebalanceKind.RemoveToken) {
      _setMembershipApproval(proposal.sellToken, false);
      _removeTokenRecord(proposal.sellToken);
      emit IBCoWRebalance.TokenMembershipChanged(proposal.sellToken, false);
    } else {
      _records[proposal.sellToken].denorm = proposal.sellWeight;
    }
    _records[proposal.buyToken].denorm = proposal.buyWeight;
    IMembershipPool(address(this)).closeRebalance(true);
    _setLock(previousLock);
  }

  /// @notice Cancels only after expiry and restoration of the original holdings per BPT.
  function cancelRebalance() external onlyDelegate _lock_ {
    if (rebalance.id == 0 || block.timestamp <= rebalance.deadline) revert IBCoWRebalance.InvalidRebalance();
    _checkRestoration(true);
    if (
      rebalanceKind == IBCoWRebalance.RebalanceKind.AddToken && IERC20(rebalance.buyToken).balanceOf(address(this)) != 0
    ) {
      revert IBCoWRebalance.RebalanceTargetsNotMet();
    }
    IMembershipPool(address(this)).closeRebalance(false);
  }

  /// @notice Verifies unaffected reserves, or all reserves when cancelling.
  /// @param allTokens Whether to include the traded pair.
  function _checkRestoration(
    bool allTokens
  ) private view {
    for (uint256 i; i < _tokens.length; ++i) {
      address token = _tokens[i];
      if (!allTokens && (token == rebalance.sellToken || token == rebalance.buyToken)) continue;
      if (IERC20(token).balanceOf(address(this)) < _scaled(_restoration[token])) {
        revert IBCoWRebalance.RebalanceTargetsNotMet();
      }
    }
  }

  /// @notice Scales an original balance conservatively by current supply.
  /// @param amount Original reserve floor.
  /// @return Supply-scaled reserve floor.
  function _scaled(
    uint256 amount
  ) private view returns (uint256) {
    return Math.mulDiv(amount, totalSupply(), rebalance.supply, Math.Rounding.Ceil);
  }

  /// @notice Reads the shared transient mutex.
  /// @return value Current lock value.
  function _getLock() private view returns (bytes32 value) {
    uint256 slot = _LOCK_SLOT;
    assembly ('memory-safe') { value := tload(slot) }
  }

  /// @notice Writes the shared transient mutex.
  /// @param value New lock value.
  function _setLock(
    bytes32 value
  ) private {
    uint256 slot = _LOCK_SLOT;
    assembly ('memory-safe') { tstore(slot, value) }
  }

  /// @notice Identifies the authorized settlement post-hook context.
  /// @param lock Current transaction lock.
  /// @return Whether completion is authorized while locked.
  function _isRebalancePostContext(
    bytes32 lock
  ) private view returns (bool) {
    bytes32 slot = keccak256('BCoWPool.rebalanceOrder');
    uint256 order;
    assembly ('memory-safe') { order := tload(slot) }
    return lock != _MUTEX_TAKEN && order != 0
      && (msg.sender == IMembershipPool(address(this)).hooksTrampoline()
        || msg.sender == IMembershipPool(address(this)).SOLUTION_SETTLER());
  }

  /// @notice Changes relayer approval while the pool is locked.
  /// @param token Added or removed asset.
  /// @param active Whether outgoing allowance should be enabled.
  function _setMembershipApproval(
    address token,
    bool active
  ) private {
    IERC20(token).forceApprove(IMembershipPool(address(this)).VAULT_RELAYER(), active ? type(uint256).max : 0);
  }

  /// @notice Removes membership bookkeeping without transferring assets.
  /// @param token Active token to remove.
  function _removeTokenRecord(
    address token
  ) private {
    uint256 index = _records[token].index;
    uint256 last = _tokens.length - 1;
    _tokens[index] = _tokens[last];
    _records[_tokens[index]].index = index;
    _tokens.pop();
    delete _records[token];
  }
}
