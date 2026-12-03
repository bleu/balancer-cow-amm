// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.25;

import {IBCoWPool} from '../interfaces/IBCoWPool.sol';
import {IBPool} from '../interfaces/IBPool.sol';
import {IRebalancePolicy} from '../interfaces/IRebalancePolicy.sol';
import {ISettlement} from '../interfaces/ISettlement.sol';
import {BCoWAppData} from './BCoWAppData.sol';
import {BCoWOrderHash} from './BCoWOrderHash.sol';
import {BCoWRebalance} from './BCoWRebalance.sol';
import {GPv2Order} from '@cowprotocol/libraries/GPv2Order.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {ECDSA} from '@openzeppelin/contracts/utils/cryptography/ECDSA.sol';
import {Math} from '@openzeppelin/contracts/utils/math/Math.sol';

/// @notice Read-only pool context used by the immutable verifier.
interface IRebalancePoolContext {
  /// @notice Active proposal.
  /// @return Proposal fields.
  function rebalance() external view returns (BCoWRebalance.Rebalance memory);
  /// @notice Scaled reserve floors.
  /// @return Outgoing floor.
  /// @return Incoming floor.
  function rebalanceTargets() external view returns (uint256, uint256);
  /// @notice Current BPT supply.
  /// @return Outstanding shares.
  function totalSupply() external view returns (uint256);
  /// @notice Current curator.
  /// @return Signing address.
  function curator() external view returns (address);
  /// @notice Minimum signing epoch.
  /// @return Epoch floor.
  function minEpoch() external view returns (uint256);
  /// @notice Maximum order lifetime.
  /// @return Seconds.
  function orderDuration() external view returns (uint32);
  /// @notice Independent frozen policy.
  /// @return Policy address.
  function rebalancePolicy() external view returns (IRebalancePolicy);
  /// @notice Typed proposal authorization digest.
  /// @param h0 Zero-appData order hash.
  /// @param id Proposal identity.
  /// @param revision Liquidity revision.
  /// @param epoch Signing epoch.
  /// @return Typed digest.
  function rebalanceDigest(
    bytes32 h0,
    uint256 id,
    uint256 revision,
    uint256 epoch
  ) external view returns (bytes32);
  /// @notice CoW settlement whose durable fill record authenticates execution.
  /// @return Settlement address.
  // solhint-disable-next-line style-guide-casing
  function SOLUTION_SETTLER() external view returns (ISettlement);
  /// @notice CoW signing domain.
  /// @return Domain separator.
  // solhint-disable-next-line style-guide-casing
  function SOLUTION_SETTLER_DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @notice Immutable stateless encoding and order-shape helper for one pool.
contract BCoWOrderVerifier is BCoWAppData {
  using BCoWOrderHash for GPv2Order.Data;
  /// @notice Pool whose canonical appData this helper encodes.
  address public immutable pool;

  constructor(
    address pool_
  ) BCoWAppData(pool_) {
    pool = pool_;
  }

  /// @notice Common order-shape checks shared by ordinary and rebalance orders.
  /// @param order Order to validate.
  /// @param orderDuration Maximum future order validity.
  /// @param tokensBound Whether both tokens are bound to the pool.
  function verifyOrderFields(
    GPv2Order.Data memory order,
    uint32 orderDuration,
    bool tokensBound
  ) external view {
    if (order.partiallyFillable) revert IBCoWPool.PartialFillNotAllowed();
    if (address(order.buyToken) == address(order.sellToken) || order.sellAmount == 0 || order.buyAmount == 0) {
      revert IBCoWPool.InvalidTradeDeltas();
    }
    if (!tokensBound) revert IBPool.BPool_TokenNotBound();
    if (order.receiver != GPv2Order.RECEIVER_SAME_AS_OWNER) {
      revert IBCoWPool.BCoWPool_ReceiverIsNotBCoWPool();
    }
    if (order.validTo > block.timestamp + orderDuration) {
      revert IBCoWPool.BCoWPool_OrderValidityTooLong();
    }
    if (order.feeAmount != 0) {
      revert IBCoWPool.BCoWPool_FeeMustBeZero();
    }
    if (order.kind != GPv2Order.KIND_SELL) {
      revert IBCoWPool.BCoWPool_InvalidOperation();
    }
    if (order.buyTokenBalance != GPv2Order.BALANCE_ERC20 || order.sellTokenBalance != GPv2Order.BALANCE_ERC20) {
      revert IBCoWPool.BCoWPool_InvalidBalanceMarker();
    }
  }

  /// @notice Builds the canonical rebalance document for an authenticated pre-hook.
  /// @param preCallData Exact pre-hook calldata derived by the pool.
  /// @return Canonical appData JSON bytes.
  function rebalanceAppData(
    bytes memory preCallData
  ) public view returns (bytes memory) {
    bytes memory target = _hex(abi.encodePacked(pool));
    return abi.encodePacked(
      '{"version":"1.6.0","appCode":"Bleu CoW AMM","metadata":{"hooks":{"pre":[{"target":"0x',
      target,
      '","callData":"0x',
      _hex(preCallData),
      '","gasLimit":"1000000"}],"post":[{"target":"0x',
      target,
      '","callData":"0x',
      _hex(abi.encodeWithSignature('endRebalance()')),
      '","gasLimit":"200000"}]}}}'
    );
  }

  /// @notice Authenticates a pre-hook and checks the complete independently priced exchange.
  /// @param order Order with zero appData.
  /// @param proposalId Proposal identity.
  /// @param revision Liquidity revision.
  /// @param epoch Signing epoch.
  /// @param authorization Curator authorization.
  /// @return h0 Zero-appData digest.
  /// @return fullHash Canonical full order digest.
  function prepareRebalance(
    GPv2Order.Data memory order,
    uint256 proposalId,
    uint256 revision,
    uint256 epoch,
    bytes memory authorization
  ) external view returns (bytes32 h0, bytes32 fullHash) {
    IRebalancePoolContext context = IRebalancePoolContext(pool);
    BCoWRebalance.Rebalance memory proposal = context.rebalance();
    if (
      proposal.id == 0 || proposalId != proposal.id || revision != proposal.revision || epoch < context.minEpoch()
        || block.timestamp > proposal.deadline || order.appData != bytes32(0)
    ) revert BCoWRebalance.InvalidRebalance();
    bytes32 domain = context.SOLUTION_SETTLER_DOMAIN_SEPARATOR();
    h0 = order.hash(domain);
    if (
      h0 == bytes32(0) || h0 == bytes32(uint256(1))
        || ECDSA.recover(context.rebalanceDigest(h0, proposalId, revision, epoch), authorization) != context.curator()
    ) revert IBCoWPool.InvalidCuratorSignature();
    this.verifyOrderFields(order, context.orderDuration(), true);
    if (
      address(order.sellToken) != proposal.sellToken || address(order.buyToken) != proposal.buyToken
        || order.validTo > proposal.deadline || order.validTo <= block.timestamp
    ) revert BCoWRebalance.InvalidRebalance();
    _validateExchange(order, proposal, context);
    bytes4 selector = bytes4(
      keccak256(
        'startRebalance((address,address,address,uint256,uint256,uint32,bytes32,uint256,bytes32,bool,bytes32,bytes32),uint256,uint256,uint256,bytes)'
      )
    );
    order.appData =
      keccak256(rebalanceAppData(abi.encodeWithSelector(selector, order, proposalId, revision, epoch, authorization)));
    fullHash = order.hash(domain);
  }

  /// @notice Checks completion floors and independently revalidates an unfilled proposal.
  /// @param orderUid Last authenticated attempt, or empty when no pre-hook ran.
  /// @param originalBalances Original pair holdings at proposal supply.
  function validateCompletion(
    bytes memory orderUid,
    uint256[2] memory originalBalances
  ) external view {
    IRebalancePoolContext context = IRebalancePoolContext(pool);
    BCoWRebalance.Rebalance memory proposal = context.rebalance();
    (uint256 sellMinimum, uint256 buyMinimum) = context.rebalanceTargets();
    uint256 sellBalance = IERC20(proposal.sellToken).balanceOf(pool);
    if (sellBalance < sellMinimum || IERC20(proposal.buyToken).balanceOf(pool) < buyMinimum) {
      revert BCoWRebalance.RebalanceTargetsNotMet();
    }
    // While pending, only the authenticated pair order can reduce holdings per
    // BPT. Conservative proportional liquidity rounding preserves that fact.
    // This also survives settlement's pruning of an expired fill record.
    if (
      orderUid.length != 0
        && (sellBalance < Math.mulDiv(originalBalances[0], context.totalSupply(), proposal.supply, Math.Rounding.Ceil)
          || context.SOLUTION_SETTLER().filledAmount(orderUid) != 0)
    ) return;
    // A donation can satisfy reserve floors without an exchange. It must not
    // activate an obsolete curve after the market has moved.
    context.rebalancePolicy()
      .validateTargets(
        [proposal.sellToken, proposal.buyToken],
        originalBalances,
        [proposal.sellTarget, proposal.buyTarget],
        [proposal.sellWeight, proposal.buyWeight]
      );
  }

  /// @notice Checks reserve floors and fresh independent exchange pricing.
  /// @param order Exact exchange order.
  /// @param proposal Active proposal.
  /// @param context Pool read interface.
  function _validateExchange(
    GPv2Order.Data memory order,
    BCoWRebalance.Rebalance memory proposal,
    IRebalancePoolContext context
  ) private view {
    (uint256 sellMinimum, uint256 buyMinimum) = context.rebalanceTargets();
    uint256 sellBalance = IERC20(proposal.sellToken).balanceOf(pool);
    uint256 buyBalance = IERC20(proposal.buyToken).balanceOf(pool);
    if (
      sellBalance < sellMinimum || order.sellAmount > sellBalance - sellMinimum
        || (buyBalance < buyMinimum && order.buyAmount < buyMinimum - buyBalance)
    ) revert BCoWRebalance.InvalidRebalance();
    IRebalancePolicy policy = context.rebalancePolicy();
    policy.validateTargets(
      [proposal.sellToken, proposal.buyToken],
      [sellBalance, buyBalance],
      [sellBalance - order.sellAmount, buyBalance + order.buyAmount],
      [proposal.sellWeight, proposal.buyWeight]
    );
    policy.validateTrade(proposal.sellToken, proposal.buyToken, order.sellAmount, order.buyAmount);
  }

  /// @notice Encodes bytes as lowercase hexadecimal without a prefix.
  /// @param input Bytes to encode.
  /// @return Encoded hexadecimal.
  function _hex(
    bytes memory input
  ) private pure returns (bytes memory) {
    bytes memory output = new bytes(input.length * 2);
    bytes16 digits = '0123456789abcdef';
    for (uint256 i; i < input.length; ++i) {
      output[2 * i] = digits[uint8(input[i]) >> 4];
      output[2 * i + 1] = digits[uint8(input[i]) & 15];
    }
    return output;
  }
}
