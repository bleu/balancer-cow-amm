// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWRebalance} from '../interfaces/IBCoWRebalance.sol';
import {IRebalancePolicy} from '../interfaces/IRebalancePolicy.sol';
import {BPool} from './BPool.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

/// @notice Persistent pairwise rebalance accounting, independent of settlement's transient mutex.
abstract contract BCoWRebalance is BPool, IBCoWRebalance {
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

  /// @notice Pricing policy frozen at pool finalization; zero disables rebalancing.
  IRebalancePolicy public rebalancePolicy;
  /// @notice Pending proposal; zero ID means ordinary operation.
  Rebalance public rebalance;
  /// @notice Monotonic identity, never reused after completion or cancellation.
  uint256 private _rebalanceNonce;
  /// @notice Earliest next proposal time; at most one proposal per day.
  uint256 private _nextRebalanceAt;
  /// @notice Configuration revision included in ordinary order signatures.
  uint256 public configuration;
  /// @notice Original all-token balances for safe restoration and third-token protection.
  mapping(address token => uint256 balance) private _restoration;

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
  event RebalancePolicySet(address indexed policy);

  /// @notice A persistent proposal blocks ordinary trading.
  error RebalancePending();
  /// @notice Proposal, timing, authority or reserve requirements are invalid.
  error InvalidRebalance();
  /// @notice Reserve floors have not yet been reached.
  error RebalanceTargetsNotMet();

  /// @notice Configures the independent policy before LP shares exist.
  /// @param policy Reviewed policy contract; zero disables rebalance proposals.
  function setRebalancePolicy(
    address policy
  ) external _lock_ _notFinalized_ {
    if (msg.sender != _rebalanceCreator() || (policy != address(0) && policy.code.length == 0)) {
      revert InvalidRebalance();
    }
    rebalancePolicy = IRebalancePolicy(policy);
    emit RebalancePolicySet(policy);
  }

  /// @notice Commits pair targets; only proportional liquidity changes remain available.
  /// @param sellToken Outgoing bound token.
  /// @param buyToken Incoming bound token.
  /// @param targets Minimum outgoing/incoming balances at current BPT supply.
  /// @param sellWeight Final outgoing weight; the pair weight sum is preserved.
  /// @param deadline Last execution time, at most five minutes ahead.
  function proposeRebalance(
    address sellToken,
    address buyToken,
    uint256[2] calldata targets,
    uint256 sellWeight,
    uint32 deadline
  ) external _lock_ _finalized_ {
    if (
      msg.sender != _rebalanceCurator() || address(rebalancePolicy) == address(0) || rebalance.id != 0
        || totalSupply() == 0 || block.timestamp < _nextRebalanceAt
    ) revert InvalidRebalance();
    if (
      sellToken == buyToken || !_records[sellToken].bound || !_records[buyToken].bound || deadline <= block.timestamp
        || deadline > block.timestamp + 5 minutes
    ) revert InvalidRebalance();
    uint256 weightSum = _records[sellToken].denorm + _records[buyToken].denorm;
    if (sellWeight < MIN_WEIGHT || sellWeight >= weightSum) revert InvalidRebalance();
    uint256 buyWeight = weightSum - sellWeight;
    if (buyWeight < MIN_WEIGHT || sellWeight >= _records[sellToken].denorm) {
      revert InvalidRebalance();
    }
    // Bound each proposal to a 30 percentage point shift of the whole pool.
    if (_records[sellToken].denorm - sellWeight > Math.mulDiv(_totalWeight, 30, 100)) revert InvalidRebalance();
    uint256[2] memory balances = [IERC20(sellToken).balanceOf(address(this)), IERC20(buyToken).balanceOf(address(this))];
    if (targets[0] < MIN_BALANCE || targets[0] >= balances[0] || targets[1] <= balances[1]) revert InvalidRebalance();
    rebalancePolicy.validateTargets([sellToken, buyToken], balances, targets, [sellWeight, buyWeight]);
    rebalance = Rebalance(
      ++_rebalanceNonce, 0, sellToken, buyToken, targets[0], targets[1], totalSupply(), sellWeight, buyWeight, deadline
    );
    for (uint256 i; i < _tokens.length; ++i) {
      _restoration[_tokens[i]] = IERC20(_tokens[i]).balanceOf(address(this));
    }
    _nextRebalanceAt = block.timestamp + 1 days;
    ++configuration;
    _resetRebalanceAttempt();
    emit RebalanceProposed(rebalance.id, sellToken, buyToken);
  }

  /// @notice Current minimum pair balances, rounded up from the original reference.
  /// @return sellMinimum Outgoing reserve floor.
  /// @return buyMinimum Incoming reserve floor.
  function rebalanceTargets() public view returns (uint256 sellMinimum, uint256 buyMinimum) {
    Rebalance storage proposal = rebalance;
    if (proposal.id == 0) return (0, 0);
    return (_scaled(proposal.sellTarget), _scaled(proposal.buyTarget));
  }

  /// @notice Permissionless completion; works even when the settlement omitted its post-hook.
  /// @dev Retains an existing transaction mutex until transaction end. During token
  /// callbacks only a rebalance's exact order-hash lock is accepted, not a generic mutex.
  function endRebalance() external {
    bytes32 previousLock = _getLock();
    if (previousLock != _MUTEX_FREE && !_isRebalancePostContext(previousLock)) revert BPool_Reentrancy();
    _setLock(_MUTEX_TAKEN);
    Rebalance storage proposal = rebalance;
    if (proposal.id == 0) revert InvalidRebalance();
    _checkRebalanceCompletion([_restoration[proposal.sellToken], _restoration[proposal.buyToken]]);
    _checkRestoration(false);
    _records[proposal.sellToken].denorm = proposal.sellWeight;
    _records[proposal.buyToken].denorm = proposal.buyWeight;
    _closeRebalance(true);
    _setLock(previousLock);
  }

  /// @notice Cancels only after expiry and restoration of the original holdings per BPT.
  function cancelRebalance() external _lock_ {
    if (rebalance.id == 0 || block.timestamp <= rebalance.deadline) revert InvalidRebalance();
    _checkRestoration(true);
    _closeRebalance(false);
  }

  /// @notice Scales an original reserve floor to the current supply.
  /// @param amount Original raw reserve floor.
  /// @return Current raw reserve floor.
  function _scaled(
    uint256 amount
  ) private view returns (uint256) {
    return Math.mulDiv(amount, totalSupply(), rebalance.supply, Math.Rounding.Ceil);
  }

  /// @notice Verifies unaffected reserves, or all reserves when cancelling.
  /// @param allTokens Whether to include the traded pair.
  function _checkRestoration(
    bool allTokens
  ) private view {
    for (uint256 i; i < _tokens.length; ++i) {
      address token = _tokens[i];
      if (!allTokens && (token == rebalance.sellToken || token == rebalance.buyToken)) continue;
      if (IERC20(token).balanceOf(address(this)) < _scaled(_restoration[token])) revert RebalanceTargetsNotMet();
    }
  }

  /// @notice Consumes the proposal and invalidates all previous signing configurations.
  /// @param completed Whether the target weights were activated.
  function _closeRebalance(
    bool completed
  ) private {
    uint256 id = rebalance.id;
    delete rebalance;
    ++configuration;
    _resetRebalanceAttempt();
    emit RebalanceClosed(id, completed);
  }

  /// @inheritdoc BPool
  function _beforeSwap() internal view override {
    if (rebalance.id != 0) revert RebalancePending();
  }

  /// @inheritdoc BPool
  function _afterLiquidityChange() internal override {
    if (rebalance.id == 0) return;
    ++rebalance.revision;
    emit RebalanceLiquidityChanged(rebalance.id, rebalance.revision);
    if (totalSupply() == 0) _closeRebalance(false);
  }

  /// @inheritdoc BPool
  function _liquidityAmount(
    uint256 balance,
    uint256 shares,
    uint256 supply,
    bool joining
  ) internal view override returns (uint256) {
    if (rebalance.id == 0) return super._liquidityAmount(balance, shares, supply, joining);
    return Math.mulDiv(balance, shares, supply, joining ? Math.Rounding.Ceil : Math.Rounding.Floor);
  }

  /// @notice Creator allowed to configure a policy.
  /// @return Creator address.
  function _rebalanceCreator() internal view virtual returns (address);
  /// @notice Current authorized proposer.
  /// @return Curator address.
  function _rebalanceCurator() internal view virtual returns (address);
  /// @notice Validates target floors and prevents activating an unexecuted stale curve.
  /// @param originalBalances Original pair holdings at proposal supply.
  function _checkRebalanceCompletion(
    uint256[2] memory originalBalances
  ) internal view virtual;
  /// @notice Clears proposal-specific order execution state.
  function _resetRebalanceAttempt() internal virtual;
  /// @notice Whether the current lock belongs to this rebalance's pre-hook.
  /// @param lock Current transient mutex value.
  /// @return Whether post-hook completion is permitted in this context.
  function _isRebalancePostContext(
    bytes32 lock
  ) internal view virtual returns (bool);
}
