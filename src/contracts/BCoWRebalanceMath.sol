// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWRebalance} from '../interfaces/IBCoWRebalance.sol';
import {ITokenAllocationPolicy} from '../interfaces/ITokenAllocationPolicy.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

/// @notice Read-only active portfolio context, also callable under the pool mutex.
interface IAllocationPoolContext {
  /// @notice Reads active membership and weights without invoking token contracts.
  /// @return tokens Active token addresses.
  /// @return weights Active denormalized weights.
  /// @return total Conserved total weight.
  function allocationState() external view returns (address[] memory tokens, uint256[] memory weights, uint256 total);
  /// @notice Optional immutable eligibility rules.
  /// @return Policy address.
  function tokenPolicy() external view returns (ITokenAllocationPolicy);
  /// @notice Pending proposal fields.
  /// @return Proposal fields.
  function rebalance() external view returns (IBCoWRebalance.Rebalance memory);
  /// @notice Pending membership mode.
  /// @return Membership operation.
  function rebalanceKind() external view returns (IBCoWRebalance.RebalanceKind);
}

/// @notice Stateless reference pricing and portfolio validation, hosted by the order verifier.
contract BCoWRebalanceMath {
  /// @notice Exact snapshot factors; no mutable market or oracle input.
  /// @param sellBalance Original outgoing reserve.
  /// @param buyBalance Original incoming reserve.
  /// @param sellWeight Original outgoing weight.
  /// @param buyWeight Original incoming weight, zero for addition.
  /// @param numerator Curator addition price numerator.
  /// @param denominator Curator addition price denominator.
  struct ReferencePrice {
    uint256 sellBalance;
    uint256 buyBalance;
    uint256 sellWeight;
    uint256 buyWeight;
    uint256 numerator;
    uint256 denominator;
  }
  /// @notice Invalid reference price or final portfolio.
  error InvalidPortfolio();

  /// @notice Full-precision proportional reserve scaling.
  /// @param amount Reference token amount.
  /// @param shares Current supply or liquidity shares.
  /// @param supply Reference supply.
  /// @param up Whether to round upward.
  /// @return Scaled raw token amount.
  function scaleAmount(
    uint256 amount,
    uint256 shares,
    uint256 supply,
    bool up
  ) external pure returns (uint256) {
    return Math.mulDiv(amount, shares, supply, up ? Math.Rounding.Ceil : Math.Rounding.Floor);
  }

  /// @notice Converts outgoing raw units to a conservative incoming minimum.
  /// @param price Immutable price factors.
  /// @param amount Outgoing raw amount.
  /// @return Incoming raw units rounded upward.
  function quoteReference(
    ReferencePrice memory price,
    uint256 amount
  ) public pure returns (uint256) {
    if (price.buyWeight == 0) {
      return Math.mulDiv(amount, price.numerator, price.denominator, Math.Rounding.Ceil);
    }
    // Both stages round up: no rounding can weaken the exact rational price.
    return Math.mulDiv(
      Math.mulDiv(amount, price.buyBalance, price.sellBalance, Math.Rounding.Ceil),
      price.sellWeight,
      price.buyWeight,
      Math.Rounding.Ceil
    );
  }

  /// @notice Derives reserve floors from weights and a committed reference.
  /// @param price Snapshot reserves/weights and addition price.
  /// @param sellWeight Final outgoing weight.
  /// @param buyWeight Final incoming weight.
  /// @return sellTarget Original outgoing reserve floor.
  /// @return buyTarget Original incoming reserve floor.
  function deriveTargets(
    ReferencePrice memory price,
    uint256 sellWeight,
    uint256 buyWeight
  ) external pure returns (uint256 sellTarget, uint256 buyTarget) {
    sellTarget = Math.mulDiv(price.sellBalance, sellWeight, price.sellWeight, Math.Rounding.Ceil);
    buyTarget = price.buyWeight == 0
      ? quoteReference(price, Math.mulDiv(price.sellBalance, buyWeight, price.sellWeight, Math.Rounding.Ceil))
      : Math.mulDiv(price.buyBalance, buyWeight, price.buyWeight, Math.Rounding.Ceil);
  }

  /// @notice Checks active count, absolute/normalized bounds and immutable token rules.
  /// @param tokens Proposed active assets.
  /// @param weights Proposed denormalized weights.
  /// @param total Conserved total weight.
  /// @param policy Optional immutable eligibility/allocation policy.
  function validatePortfolio(
    address[] memory tokens,
    uint256[] memory weights,
    uint256 total,
    ITokenAllocationPolicy policy
  ) public view {
    if (tokens.length < 2 || tokens.length > 8 || tokens.length != weights.length || total > 50e18 || total == 0) {
      revert InvalidPortfolio();
    }
    uint256 sum;
    for (uint256 i; i < tokens.length; ++i) {
      uint256 weight = weights[i];
      if (tokens[i] == address(0) || weight < 1e18 || weight > 50e18 || weight * 100 < total * 2) {
        revert InvalidPortfolio();
      }
      sum += weight;
      if (address(policy) != address(0)) {
        (bool allowed, uint16 minimum, uint16 maximum) = policy.tokenLimits(tokens[i]);
        if (
          !allowed || minimum > maximum || maximum > 10_000 || weight * 10_000 < total * minimum
            || weight * 10_000 > total * maximum
        ) revert InvalidPortfolio();
      }
    }
    if (sum != total) revert InvalidPortfolio();
    if (address(policy) != address(0)) {
      address[] memory required = policy.requiredTokens();
      if (required.length > 8) revert InvalidPortfolio();
      for (uint256 i; i < required.length; ++i) {
        bool found;
        for (uint256 j; j < tokens.length; ++j) {
          if (tokens[j] == required[i]) found = true;
        }
        if (!found) revert InvalidPortfolio();
      }
    }
  }

  /// @notice Validates and derives a curator's requested pair transition.
  /// @param pool Pool whose active portfolio is read.
  /// @param request Requested transition.
  /// @return proposal Derived pair and reserve targets; caller supplies lifecycle identity.
  /// @return snapshot Immutable reference-price factors.
  function prepareProposal(
    address pool,
    IBCoWRebalance.RebalanceRequest memory request
  ) external view returns (IBCoWRebalance.Rebalance memory proposal, ReferencePrice memory snapshot) {
    (address[] memory tokens, uint256[] memory weights,) = IAllocationPoolContext(pool).allocationState();
    bool adding = request.kind == IBCoWRebalance.RebalanceKind.AddToken;
    bool removing = request.kind == IBCoWRebalance.RebalanceKind.RemoveToken;
    uint256 sellWeight;
    uint256 buyWeight;
    for (uint256 i; i < tokens.length; ++i) {
      if (tokens[i] == request.sellToken) sellWeight = weights[i];
      if (tokens[i] == request.buyToken) buyWeight = weights[i];
    }
    if (
      request.sellToken == request.buyToken || sellWeight == 0 || request.buyToken.code.length == 0
        || (adding ? buyWeight != 0 : buyWeight == 0) || (adding && tokens.length >= 8)
        || (removing && tokens.length <= 2) || request.sellWeightAfter >= sellWeight
        || (removing ? request.sellWeightAfter != 0 : request.sellWeightAfter == 0)
        || (adding
            ? (request.initialPriceNumerator == 0 || request.initialPriceDenominator == 0)
            : (request.initialPriceNumerator != 0 || request.initialPriceDenominator != 0))
    ) revert InvalidPortfolio();
    snapshot = ReferencePrice(
      IERC20(request.sellToken).balanceOf(pool),
      IERC20(request.buyToken).balanceOf(pool),
      sellWeight,
      buyWeight,
      request.initialPriceNumerator,
      request.initialPriceDenominator
    );
    if (snapshot.sellBalance < 1e6 || (!adding && snapshot.buyBalance < 1e6)) revert InvalidPortfolio();
    proposal.sellToken = request.sellToken;
    proposal.buyToken = request.buyToken;
    proposal.sellWeight = request.sellWeightAfter;
    proposal.buyWeight = sellWeight + buyWeight - request.sellWeightAfter;
    proposal.deadline = request.deadline;
    (proposal.sellTarget, proposal.buyTarget) = this.deriveTargets(snapshot, proposal.sellWeight, proposal.buyWeight);
    if (
      (!removing && proposal.sellTarget < 1e6) || proposal.sellTarget >= snapshot.sellBalance
        || proposal.buyTarget < 1e6
    ) {
      revert InvalidPortfolio();
    }
    _validatePoolPortfolio(pool, proposal, request.kind, true);
  }

  /// @notice Validates initial membership or the pending final portfolio.
  /// @param pool Portfolio owner.
  /// @param proposed Whether to apply the pending transition.
  function validatePoolPortfolio(
    address pool,
    bool proposed
  ) external view {
    _validatePoolPortfolio(
      pool, IAllocationPoolContext(pool).rebalance(), IAllocationPoolContext(pool).rebalanceKind(), proposed
    );
  }

  /// @notice Builds a final active portfolio for allocation validation.
  /// @param pool Portfolio owner.
  /// @param proposal Derived transition.
  /// @param kind Membership operation.
  /// @param proposed Whether to apply the transition.
  function _validatePoolPortfolio(
    address pool,
    IBCoWRebalance.Rebalance memory proposal,
    IBCoWRebalance.RebalanceKind kind,
    bool proposed
  ) private view {
    (address[] memory active, uint256[] memory oldWeights, uint256 total) =
      IAllocationPoolContext(pool).allocationState();
    if (proposed) {
      (active, oldWeights) = _applyProposal(active, oldWeights, proposal, kind);
    }
    validatePortfolio(active, oldWeights, total, IAllocationPoolContext(pool).tokenPolicy());
  }

  /// @notice Builds final membership and weights without external calls.
  /// @param active Initial tokens.
  /// @param oldWeights Initial weights.
  /// @param proposal Pair transition.
  /// @param kind Membership operation.
  /// @return tokens Final active tokens.
  /// @return weights Final weights.
  function _applyProposal(
    address[] memory active,
    uint256[] memory oldWeights,
    IBCoWRebalance.Rebalance memory proposal,
    IBCoWRebalance.RebalanceKind kind
  ) private pure returns (address[] memory tokens, uint256[] memory weights) {
    bool adding = kind == IBCoWRebalance.RebalanceKind.AddToken;
    bool removing = kind == IBCoWRebalance.RebalanceKind.RemoveToken;
    uint256 count = active.length + (adding ? 1 : 0) - (removing ? 1 : 0);
    tokens = new address[](count);
    weights = new uint256[](count);
    uint256 j;
    for (uint256 i; i < active.length; ++i) {
      address token = active[i];
      if (removing && token == proposal.sellToken) continue;
      tokens[j] = token;
      weights[j] = token == proposal.sellToken
        ? proposal.sellWeight
        : token == proposal.buyToken ? proposal.buyWeight : oldWeights[i];
      ++j;
    }
    if (adding) {
      tokens[j] = proposal.buyToken;
      weights[j] = proposal.buyWeight;
    }
  }
}
