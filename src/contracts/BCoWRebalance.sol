// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWRebalance} from '../interfaces/IBCoWRebalance.sol';
import {BCoWRebalanceMath} from './BCoWRebalanceMath.sol';
import {BCoWRebalanceState} from './BCoWRebalanceState.sol';
import {BPool} from './BPool.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';

/// @notice Persistent pairwise rebalance accounting, independent of settlement's transient mutex.
abstract contract BCoWRebalance is BPool, BCoWRebalanceState, IBCoWRebalance {
  /// @inheritdoc IBCoWRebalance
  function setTokenPolicy(
    address
  ) external {
    _delegateLifecycle();
  }

  /// @inheritdoc IBCoWRebalance
  function proposeRebalance(
    RebalanceRequest calldata
  ) external {
    _delegateLifecycle();
  }

  /// @notice Executes only the fixed lifecycle module, preserving caller and storage.
  function _delegateLifecycle() private {
    (bool success, bytes memory result) = _rebalanceModule().delegatecall(msg.data);
    if (!success) {
      assembly ('memory-safe') { revert(add(result, 32), mload(result)) }
    }
  }

  /// @notice Quotes outgoing raw units at the fixed proposal snapshot.
  /// @param sold Raw sell amount.
  /// @return Minimum raw incoming amount.
  function rebalanceQuote(
    uint256 sold
  ) external view returns (uint256) {
    if (rebalance.id == 0) revert InvalidRebalance();
    return _rebalanceMath().quoteReference(rebalanceReference, sold);
  }

  /// @notice Reads the current asset order for proportional liquidity operations.
  /// @return Participating token addresses, including a pending addition.
  function getLiquidityTokens() external view _viewlock_ returns (address[] memory) {
    return _liquidityTokens();
  }

  /// @notice Identity used to reject liquidity calls based on obsolete token lists.
  /// @return Configuration, proposal and revision commitment.
  function liquidityIdentity() public view returns (bytes32) {
    return keccak256(abi.encode(configuration, rebalance.id, rebalance.revision));
  }

  /// @notice Deposits using a verified liquidity-token identity.
  /// @param shares BPT to mint.
  /// @param limits Maximum contributions in liquidity-token order.
  /// @param identity Expected liquidity identity.
  function joinPoolWithIdentity(
    uint256 shares,
    uint256[] calldata limits,
    bytes32 identity
  ) external _logs_ _lock_ _finalized_ {
    if (identity != liquidityIdentity()) revert InvalidRebalance();
    _joinPool(shares, limits);
  }

  /// @notice Withdraws all participating assets using a verified token identity.
  /// @param shares BPT to burn.
  /// @param limits Minimum receipts in liquidity-token order.
  /// @param identity Expected liquidity identity.
  function exitPoolWithIdentity(
    uint256 shares,
    uint256[] calldata limits,
    bytes32 identity
  ) external _logs_ _lock_ _finalized_ {
    if (identity != liquidityIdentity()) revert InvalidRebalance();
    _exitPool(shares, limits);
  }

  /// @notice Checks the initial or proposed active portfolio against immutable rules.
  /// @param proposed Whether to apply pending membership and weight changes.
  function _validatePortfolio(
    bool proposed
  ) internal view {
    _rebalanceMath().validatePoolPortfolio(address(this), proposed);
  }

  /// @notice Reads active membership and weights for immutable helper validation.
  /// @return tokens Active trading assets.
  /// @return weights Active denormalized weights.
  /// @return total Conserved total weight.
  function allocationState() external view returns (address[] memory tokens, uint256[] memory weights, uint256 total) {
    tokens = _tokens;
    weights = new uint256[](tokens.length);
    for (uint256 i; i < tokens.length; ++i) {
      weights[i] = _records[tokens[i]].denorm;
    }
    total = _totalWeight;
  }

  /// @notice Current minimum pair balances, rounded up from the original snapshot.
  /// @return sellMinimum Outgoing reserve floor.
  /// @return buyMinimum Incoming reserve floor.
  function rebalanceTargets() public view returns (uint256 sellMinimum, uint256 buyMinimum) {
    Rebalance storage proposal = rebalance;
    if (proposal.id == 0) return (0, 0);
    return (_scaled(proposal.sellTarget), _scaled(proposal.buyTarget));
  }

  /// @inheritdoc IBCoWRebalance
  function endRebalance() external {
    _delegateLifecycle();
  }

  /// @inheritdoc IBCoWRebalance
  function cancelRebalance() external {
    _delegateLifecycle();
  }

  /// @notice Consumes lifecycle state after an authenticated delegate operation.
  /// @param completed Whether new membership/weights were activated.
  function closeRebalance(
    bool completed
  ) external {
    if (msg.sender != address(this) || _getLock() == _MUTEX_FREE) revert InvalidRebalance();
    _closeRebalance(completed);
  }

  /// @notice Scales an original reserve floor to the current supply.
  /// @param amount Original raw reserve floor.
  /// @return Current raw reserve floor.
  function _scaled(
    uint256 amount
  ) private view returns (uint256) {
    return _rebalanceMath().scaleAmount(amount, totalSupply(), rebalance.supply, true);
  }

  /// @notice Consumes the proposal and invalidates all previous signing configurations.
  /// @param completed Whether the target weights were activated.
  function _closeRebalance(
    bool completed
  ) private {
    uint256 id = rebalance.id;
    delete rebalance;
    delete rebalanceKind;
    delete rebalanceReference;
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
    return _rebalanceMath().scaleAmount(balance, shares, supply, joining);
  }

  /// @inheritdoc BPool
  function _liquidityTokens() internal view override returns (address[] memory tokens) {
    if (rebalance.id == 0 || rebalanceKind != RebalanceKind.AddToken) return _tokens;
    tokens = new address[](_tokens.length + 1);
    for (uint256 i; i < _tokens.length; ++i) {
      tokens[i] = _tokens[i];
    }
    tokens[_tokens.length] = rebalance.buyToken;
  }

  /// @inheritdoc BPool
  function _allowZeroLiquidity() internal view override returns (bool) {
    return rebalance.id != 0;
  }

  /// @inheritdoc BPool
  function _beforeLegacyLiquidity() internal view override {
    if (rebalance.id != 0 && rebalanceKind != RebalanceKind.Reweight) revert RebalancePending();
  }

  /// @notice Fixed lifecycle implementation selected at deployment.
  /// @return Immutable module address.
  function _rebalanceModule() internal view virtual returns (address);
  /// @notice Stateless validation hosted by this pool's immutable verifier.
  /// @return Validation helper.
  function _rebalanceMath() internal view virtual returns (BCoWRebalanceMath);
  /// @notice Clears proposal-specific order execution state.
  function _resetRebalanceAttempt() internal virtual;
}
