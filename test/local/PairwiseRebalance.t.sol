// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {BCoWRebalanceModule} from 'contracts/BCoWRebalanceModule.sol';

import {HooksTrampoline} from '../vendor/HooksTrampoline.sol';
import {GPv2TradeEncoder} from '@composable-cow/test/vendored/GPv2TradeEncoder.sol';
import {GPv2AllowListAuthentication} from '@cowprotocol/GPv2AllowListAuthentication.sol';
import {GPv2Settlement} from '@cowprotocol/GPv2Settlement.sol';
import {IERC20} from '@cowprotocol/interfaces/IERC20.sol';
import {IVault} from '@cowprotocol/interfaces/IVault.sol';
import {GPv2Interaction} from '@cowprotocol/libraries/GPv2Interaction.sol';
import {GPv2Order} from '@cowprotocol/libraries/GPv2Order.sol';
import {GPv2Trade} from '@cowprotocol/libraries/GPv2Trade.sol';
import {GPv2Signing} from '@cowprotocol/mixins/GPv2Signing.sol';
import {ERC20} from '@openzeppelin/contracts/token/ERC20/ERC20.sol';
import {BCoWPool} from 'contracts/BCoWPool.sol';
import {BCoWRebalance} from 'contracts/BCoWRebalance.sol';
import {BCoWRebalanceMath} from 'contracts/BCoWRebalanceMath.sol';
import {TokenAllowlist} from 'contracts/TokenAllowlist.sol';
import {Test} from 'forge-std/Test.sol';
import {IBCoWPool} from 'interfaces/IBCoWPool.sol';
import {IBCoWRebalance} from 'interfaces/IBCoWRebalance.sol';
import {IBPool} from 'interfaces/IBPool.sol';

contract RebalanceToken is ERC20 {
  uint8 private immutable _DECIMALS;

  constructor(
    uint8 precision
  ) ERC20('Rebalance token', 'RBT') {
    _DECIMALS = precision;
  }

  function decimals() public view override returns (uint8) {
    return _DECIMALS;
  }

  function mint(
    address recipient,
    uint256 amount
  ) external {
    _mint(recipient, amount);
  }
}

/// @dev Foundry executes a whole test as one transaction. This test-only method
/// models a new transaction by clearing precisely the production transient slots.
contract RebalancePoolHarness is BCoWPool {
  constructor(
    address settlement,
    address trampoline,
    address curator_
  )
    BCoWPool(
      settlement,
      trampoline,
      Settings(msg.sender, curator_, 180, 100, 0.003e18, true, address(new BCoWRebalanceModule())),
      'Rebalance',
      'BPT'
    )
  {}

  function nextTransaction() external {
    _setLock(bytes32(0));
    bytes32 slot = keccak256('BCoWPool.rebalanceOrder');
    bytes32 pending = keccak256('BCoWPool.pending');
    assembly ('memory-safe') {
      tstore(slot, 0)
      tstore(pending, 0)
    }
  }
}

/// @notice Exercises the real pinned settlement, vault relayer and ignored-failure trampoline.
contract PairwiseRebalanceTest is Test {
  using GPv2Order for GPv2Order.Data;

  uint256 private constant _CURATOR_KEY = 0xc01234;
  uint256 private constant _TRADER_KEY = 0x123456;
  address private _solver;
  RebalancePoolHarness private _pool;
  RebalanceToken private _eth;
  RebalanceToken private _usdc;
  GPv2Settlement private _settlement;
  HooksTrampoline private _trampoline;

  struct SignedOrder {
    GPv2Order.Data zeroOrder;
    GPv2Order.Data order;
    uint256 id;
    uint256 revision;
    bytes authorization;
  }

  function setUp() public {
    vm.warp(1_000_000);
    _solver = vm.addr(0x51501);
    GPv2AllowListAuthentication authentication = new GPv2AllowListAuthentication();
    authentication.initializeManager(address(this));
    authentication.addSolver(_solver);
    _settlement = new GPv2Settlement(authentication, IVault(address(0)));
    _trampoline = new HooksTrampoline(address(_settlement));
    _eth = new RebalanceToken(18);
    _usdc = new RebalanceToken(6);
    _pool = new RebalancePoolHarness(address(_settlement), address(_trampoline), vm.addr(_CURATOR_KEY));
    _eth.mint(address(this), 10e18);
    _usdc.mint(address(this), 20_000e6);
    _eth.approve(address(_pool), type(uint256).max);
    _usdc.approve(address(_pool), type(uint256).max);
    _pool.bind(address(_eth), 1e18, 5e18);
    _pool.bind(address(_usdc), 2000e6, 5e18);
    _pool.finalize();
  }

  function _propose() private {
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.Reweight, address(_eth), address(_usdc), 2e18, 0, 0, uint32(block.timestamp + 180)
      )
    );
  }

  function _sign(
    uint256 sellAmount,
    uint256 buyAmount
  ) private returns (SignedOrder memory signed) {
    address sellToken;
    address buyToken;
    (signed.id, signed.revision, sellToken, buyToken,,,,,,) = _pool.rebalance();
    signed.zeroOrder = GPv2Order.Data(
      IERC20(sellToken),
      IERC20(buyToken),
      address(0),
      sellAmount,
      buyAmount,
      uint32(block.timestamp + 120),
      bytes32(0),
      0,
      GPv2Order.KIND_SELL,
      false,
      GPv2Order.BALANCE_ERC20,
      GPv2Order.BALANCE_ERC20
    );
    bytes32 h0 = signed.zeroOrder.hash(_settlement.domainSeparator());
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(_CURATOR_KEY, _pool.rebalanceDigest(h0, signed.id, signed.revision, 0));
    signed.authorization = abi.encodePacked(r, s, v);
    signed.order = abi.decode(abi.encode(signed.zeroOrder), (GPv2Order.Data));
    signed.order.appData =
      keccak256(_pool.rebalanceAppData(signed.zeroOrder, signed.id, signed.revision, 0, signed.authorization));
  }

  function _start(
    SignedOrder memory signed
  ) private {
    vm.prank(address(_settlement));
    _pool.startRebalance(signed.zeroOrder, signed.id, signed.revision, 0, signed.authorization);
  }

  function _trade(
    GPv2Order.Data memory order,
    uint256 sellIndex,
    uint256 buyIndex,
    GPv2Signing.Scheme scheme,
    bytes memory signature
  ) private pure returns (GPv2Trade.Data memory) {
    return GPv2Trade.Data(
      sellIndex,
      buyIndex,
      order.receiver,
      order.sellAmount,
      order.buyAmount,
      order.validTo,
      order.appData,
      0,
      GPv2TradeEncoder.encodeFlags(order, scheme),
      order.sellAmount,
      signature
    );
  }

  function _settle(
    SignedOrder memory signed,
    uint256 postGas
  ) private {
    IERC20[] memory tokens = new IERC20[](2);
    tokens[0] = signed.order.sellToken;
    tokens[1] = signed.order.buyToken;
    uint256[] memory prices = new uint256[](2);
    prices[0] = signed.order.buyAmount;
    prices[1] = signed.order.sellAmount;
    GPv2Trade.Data[] memory trades = new GPv2Trade.Data[](2);
    trades[0] = _trade(
      signed.order,
      0,
      1,
      GPv2Signing.Scheme.Eip1271,
      abi.encodePacked(address(_pool), abi.encode(signed.order, uint256(0), signed.authorization))
    );
    GPv2Order.Data memory counter = abi.decode(abi.encode(signed.order), (GPv2Order.Data));
    counter.sellToken = signed.order.buyToken;
    counter.buyToken = signed.order.sellToken;
    counter.sellAmount = signed.order.buyAmount;
    counter.buyAmount = signed.order.sellAmount;
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(_TRADER_KEY, counter.hash(_settlement.domainSeparator()));
    address trader = vm.addr(_TRADER_KEY);
    RebalanceToken(address(counter.sellToken)).mint(trader, counter.sellAmount);
    address relayer = address(_settlement.vaultRelayer());
    vm.prank(trader);
    RebalanceToken(address(counter.sellToken)).approve(relayer, counter.sellAmount);
    trades[1] = _trade(counter, 1, 0, GPv2Signing.Scheme.Eip712, abi.encodePacked(r, s, v));
    GPv2Interaction.Data[][3] memory interactions;
    HooksTrampoline.Hook[] memory pre = new HooksTrampoline.Hook[](1);
    pre[0] = HooksTrampoline.Hook(
      address(_pool),
      abi.encodeCall(_pool.startRebalance, (signed.zeroOrder, signed.id, signed.revision, 0, signed.authorization)),
      1_000_000
    );
    interactions[0] = new GPv2Interaction.Data[](1);
    interactions[0][0] = GPv2Interaction.Data(address(_trampoline), 0, abi.encodeCall(_trampoline.execute, (pre)));
    interactions[1] = new GPv2Interaction.Data[](0);
    interactions[2] = new GPv2Interaction.Data[](postGas == 0 ? 0 : 1);
    if (postGas != 0) {
      HooksTrampoline.Hook[] memory post = new HooksTrampoline.Hook[](1);
      post[0] = HooksTrampoline.Hook(address(_pool), abi.encodeCall(_pool.endRebalance, ()), postGas);
      interactions[2][0] = GPv2Interaction.Data(address(_trampoline), 0, abi.encodeCall(_trampoline.execute, (post)));
    }
    vm.prank(_solver);
    _settlement.settle(tokens, prices, trades, interactions);
  }

  function test_ExactRebalancePreservesBptAndActivatesWeights() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 350_000);
    assertEq(_eth.balanceOf(address(_pool)), 0.4e18);
    assertEq(_usdc.balanceOf(address(_pool)), 3200e6);
    assertEq(_pool.totalSupply(), 100e18);
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertEq(id, 0);
    _pool.nextTransaction();
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 2e18);
    assertEq(_pool.getDenormalizedWeight(address(_usdc)), 8e18);
    assertEq(_pool.feeEscrow().claimable(vm.addr(_CURATOR_KEY), address(_usdc)), 0);
    _pool.exitPool(10e18, new uint256[](2));
    assertEq(_pool.totalSupply(), 90e18);
    assertEq(_eth.balanceOf(address(_pool)), 0.36e18);
    assertEq(_usdc.balanceOf(address(_pool)), 2880e6);
  }

  function test_OmittedPostHookCanBeCompletedByAnyoneLater() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 0);
    vm.expectRevert(IBPool.BPool_Reentrancy.selector);
    _pool.exitPool(1e18, new uint256[](2));
    _pool.nextTransaction();
    vm.expectRevert(IBCoWRebalance.RebalancePending.selector);
    vm.prank(address(_settlement));
    _pool.commit(bytes32('normal'), 1);
    vm.prank(makeAddr('finalizer'));
    _pool.endRebalance();
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _pool.endRebalance();
  }

  function test_FailedPostHookDoesNotRevertTradeAndRemainsRecoverable() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 1);
    assertEq(_usdc.balanceOf(address(_pool)), 3200e6);
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertGt(id, 0);
    _pool.nextTransaction();
    _pool.endRebalance();
  }

  function test_CompletionDoesNotReleaseTransactionMutex() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 350_000);
    vm.expectRevert(IBPool.BPool_Reentrancy.selector);
    _pool.joinPool(1e18, new uint256[](2));
    vm.expectRevert(IBPool.BPool_Reentrancy.selector);
    vm.prank(address(_settlement));
    _pool.commit(bytes32('another'), 1);
  }

  function test_JoinScalesTargetsAndInvalidatesOldAuthorization() public {
    _propose();
    SignedOrder memory old = _sign(0.6e18, 1200e6);
    uint256[] memory limits = new uint256[](2);
    limits[0] = type(uint256).max;
    limits[1] = type(uint256).max;
    _pool.joinPool(10e18, limits);
    (uint256 ethTarget, uint256 usdcTarget) = _pool.rebalanceTargets();
    assertEq(ethTarget, 0.44e18);
    assertEq(usdcTarget, 3520e6);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(old);
    _settle(_sign(0.66e18, 1320e6), 350_000);
    assertEq(_pool.totalSupply(), 110e18);
  }

  function test_ExitScalesTargetsAndReplacementCanSettle() public {
    _propose();
    _pool.exitPool(10e18, new uint256[](2));
    (uint256 ethTarget, uint256 usdcTarget) = _pool.rebalanceTargets();
    assertEq(ethTarget, 0.36e18);
    assertEq(usdcTarget, 2880e6);
    _settle(_sign(0.54e18, 1080e6), 350_000);
    assertEq(_pool.totalSupply(), 90e18);
  }

  function test_PostFillLiquidityChangeCannotAuthorizeSecondFill() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 0);
    _pool.nextTransaction();
    _pool.exitPool(10e18, new uint256[](2));
    // Donation restores room to sell, but the prior fill still prevents replacement.
    _eth.mint(address(_pool), 0.54e18);
    SignedOrder memory replacement = _sign(0.54e18, 1080e6);
    vm.expectRevert();
    _start(replacement);
    _pool.endRebalance();
  }

  function test_DonationsPermitCompletionWithoutFillAndInvalidateOrder() public {
    _propose();
    SignedOrder memory old = _sign(0.6e18, 1200e6);
    _usdc.mint(address(_pool), 1200e6);
    _pool.endRebalance();
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(old);
  }

  function test_UnfilledDonationCompletionUsesCommittedReferenceWithoutFeeds() public {
    _propose();
    _usdc.mint(address(_pool), 1200e6);
    vm.warp(block.timestamp + 2 hours);
    _pool.endRebalance();
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 2e18);
  }

  function test_UnfilledAttemptStillAllowsDonationCompletionWithoutFeeds() public {
    _propose();
    _start(_sign(0.6e18, 1200e6));
    _pool.nextTransaction();
    _usdc.mint(address(_pool), 1200e6);
    _pool.endRebalance();
  }

  function test_FilledCompletionWithRestoredOutgoingReserveUsesFillRecord() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 0);
    _pool.nextTransaction();
    _eth.mint(address(_pool), 0.6e18);
    _pool.endRebalance();
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 2e18);
  }

  function test_LateFilledCompletionSurvivesPrunedSettlementRecordAndStaleOracle() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 0);
    _pool.nextTransaction();
    vm.warp(block.timestamp + 2 hours);
    vm.mockCall(
      address(_settlement), abi.encodeWithSelector(bytes4(keccak256('filledAmount(bytes)'))), abi.encode(uint256(0))
    );
    _pool.endRebalance();
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 2e18);
  }

  function test_BothTargetsAreRequired() public {
    _propose();
    vm.expectRevert(IBCoWRebalance.RebalanceTargetsNotMet.selector);
    _pool.endRebalance();
  }

  function test_ExpiredUnfilledProposalCanBeCancelledByAnyone() public {
    _propose();
    vm.warp(block.timestamp + 181);
    vm.prank(makeAddr('recovery'));
    _pool.cancelRebalance();
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 5e18);
  }

  function test_FilledProposalCannotCancelOverDepletedReserves() public {
    _propose();
    _settle(_sign(0.6e18, 1200e6), 0);
    _pool.nextTransaction();
    vm.warp(block.timestamp + 181);
    vm.expectRevert(IBCoWRebalance.RebalanceTargetsNotMet.selector);
    _pool.cancelRebalance();
    _pool.endRebalance(); // Later price changes do not reprice a completed exchange.
  }

  function test_CompleteExitConsumesProposal() public {
    _propose();
    _pool.exitPool(100e18, new uint256[](2));
    assertEq(_pool.totalSupply(), 0);
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertEq(id, 0);
  }

  function test_CuratorReplacementInvalidatesRebalanceAuthorization() public {
    _propose();
    SignedOrder memory signed = _sign(0.6e18, 1200e6);
    _pool.setCurator(makeAddr('new-curator'));
    vm.expectRevert(IBCoWPool.InvalidCuratorSignature.selector);
    _start(signed);
    _usdc.mint(address(_pool), 1200e6);
    _pool.endRebalance();
  }

  function test_ReferencePriceRejectsUnderpaymentDespiteIncomingDonation() public {
    _propose();
    _usdc.mint(address(_pool), 5000e6);
    SignedOrder memory invalid = _sign(0.6e18, 1199e6);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(invalid);
  }

  function test_TargetsAreDerivedAndMovementAboveThirtyPointsIsAllowed() public {
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.Reweight, address(_eth), address(_usdc), 1e18, 0, 0, uint32(block.timestamp + 180)
      )
    );
    (uint256 outgoing, uint256 incoming) = _pool.rebalanceTargets();
    assertEq(outgoing, 0.2e18);
    assertEq(incoming, 3600e6);
    _settle(_sign(0.8e18, 1600e6), 350_000);
  }

  function test_PolicyCannotChangeAfterFinalization() public {
    vm.expectRevert(IBPool.BPool_PoolIsFinalized.selector);
    _pool.setTokenPolicy(address(0));
  }

  function test_UnauthorizedPreHookCannotCreateAnAttempt() public {
    _propose();
    SignedOrder memory signed = _sign(0.6e18, 1200e6);
    signed.authorization[0] ^= bytes1(uint8(1));
    vm.expectRevert();
    _start(signed);
    _settle(_sign(0.6e18, 1200e6), 350_000);
  }

  function test_PendingProposalBlocksDirectSwaps() public {
    _propose();
    vm.expectRevert(IBCoWRebalance.RebalancePending.selector);
    _pool.swapExactAmountIn(address(_eth), 0.01e18, address(_usdc), 0, type(uint256).max);
    vm.expectRevert(IBCoWRebalance.RebalancePending.selector);
    _pool.swapExactAmountOut(address(_usdc), type(uint256).max, address(_eth), 0.01e18, type(uint256).max);
  }

  function test_RevokedEpochCannotStartRebalance() public {
    _propose();
    SignedOrder memory signed = _sign(0.6e18, 1200e6);
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.revoke(1);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(signed);
  }

  function test_ProposalAndCompletionInvalidateOrdinarySigningConfiguration() public {
    bytes32 oldDigest = _pool.curatorDigest(bytes32('order'), 0);
    _propose();
    assertNotEq(_pool.curatorDigest(bytes32('order'), 0), oldDigest);
    bytes32 pendingDigest = _pool.curatorDigest(bytes32('order'), 0);
    _usdc.mint(address(_pool), 1200e6);
    _pool.endRebalance();
    assertNotEq(_pool.curatorDigest(bytes32('order'), 0), pendingDigest);
  }

  function test_MultipleUnfilledAttemptsCannotReplaceAfterExpiry() public {
    _propose();
    SignedOrder memory first = _sign(0.6e18, 1200e6);
    _start(first);
    _pool.nextTransaction();
    vm.warp(block.timestamp + 121);
    SignedOrder memory second = _sign(0.6e18, 1200e6);
    second.zeroOrder.validTo = uint32(block.timestamp + 30);
    bytes32 h0 = second.zeroOrder.hash(_settlement.domainSeparator());
    (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(_CURATOR_KEY, _pool.rebalanceDigest(h0, second.id, second.revision, 0));
    second.authorization = abi.encodePacked(r, sigS, v);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(second);
    vm.warp(block.timestamp + 60);
    _pool.cancelRebalance();
  }

  function test_UnfilledAttemptCanBeReplacedAfterLiquidityChangeBeforeExpiry() public {
    _propose();
    _start(_sign(0.6e18, 1200e6));
    _pool.nextTransaction();
    _pool.exitPool(10e18, new uint256[](2));
    _settle(_sign(0.54e18, 1080e6), 350_000);
  }

  function test_ReferencePriceAndExactSellAmountAreEnforced() public {
    _propose();
    assertEq(_pool.rebalanceQuote(0.6e18), 1200e6);
    SignedOrder memory invalid = _sign(0.5e18, 1200e6);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(invalid);
  }

  function test_ExpiredOrderAndProposalCannotExecute() public {
    _propose();
    SignedOrder memory signed = _sign(0.6e18, 1200e6);
    vm.warp(block.timestamp + 121);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(signed);
    vm.warp(block.timestamp + 60);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _start(signed);
  }

  function test_OnlyCuratorCanProposeAndOnlyOneProposalCanBePending() public {
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.Reweight, address(_eth), address(_usdc), 2e18, 0, 0, uint32(block.timestamp + 180)
      )
    );
    _propose();
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _propose();
  }

  function test_MaximumTokenPoolPreservesOtherWeightsAndReservesWithinHookBudget() public {
    _pool = new RebalancePoolHarness(address(_settlement), address(_trampoline), vm.addr(_CURATOR_KEY));
    _eth.approve(address(_pool), type(uint256).max);
    _usdc.approve(address(_pool), type(uint256).max);
    _pool.bind(address(_eth), 1e18, 5e18);
    _pool.bind(address(_usdc), 2000e6, 5e18);
    RebalanceToken[] memory other = new RebalanceToken[](6);
    for (uint256 i; i < other.length; ++i) {
      other[i] = new RebalanceToken(18);
      other[i].mint(address(this), 100e18);
      other[i].approve(address(_pool), 100e18);
      _pool.bind(address(other[i]), 100e18, 1e18);
    }
    _pool.finalize();
    _propose();
    _settle(_sign(0.6e18, 1200e6), 350_000);
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertEq(id, 0);
    _pool.nextTransaction();
    assertEq(_pool.getTotalDenormalizedWeight(), 16e18);
    for (uint256 i; i < other.length; ++i) {
      assertEq(other[i].balanceOf(address(_pool)), 100e18);
      assertEq(_pool.getDenormalizedWeight(address(other[i])), 1e18);
    }
  }

  function testFuzz_ProportionalExitAllowsFairExecutionDespiteRounding(
    uint256 shares
  ) public {
    shares = bound(shares, 1e12, 99e18);
    _propose();
    _pool.exitPool(shares, new uint256[](2));
    (uint256 ethTarget, uint256 usdcTarget) = _pool.rebalanceTargets();
    uint256 sold = _eth.balanceOf(address(_pool)) - ethTarget;
    uint256 minimumBuy = usdcTarget - _usdc.balanceOf(address(_pool));
    uint256 fairBuy = (sold * 2000e6 + 1e18 - 1) / 1e18;
    uint256 bought = minimumBuy > fairBuy ? minimumBuy : fairBuy;
    _settle(_sign(sold, bought), 350_000);
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertEq(id, 0);
    assertGe(_eth.balanceOf(address(_pool)), ethTarget);
    assertGe(_usdc.balanceOf(address(_pool)), usdcTarget);
  }

  function testFuzz_ProportionalExitKeepsTargetsReachable(
    uint256 shares
  ) public {
    shares = bound(shares, 1e12, 99e18);
    _propose();
    _pool.exitPool(shares, new uint256[](2));
    (uint256 ethTarget, uint256 usdcTarget) = _pool.rebalanceTargets();
    assertGe(_eth.balanceOf(address(_pool)), ethTarget);
    // Fund precisely the missing incoming reserve; the finalizer must accept integer rounding.
    _usdc.mint(address(_pool), usdcTarget - _usdc.balanceOf(address(_pool)));
    _pool.endRebalance();
  }

  function _addRequest(
    RebalanceToken incoming
  ) private {
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.AddToken,
        address(_eth),
        address(incoming),
        4e18,
        20,
        1,
        uint32(block.timestamp + 180)
      )
    );
  }

  function _removeRequest(
    RebalanceToken outgoing
  ) private {
    vm.warp(block.timestamp + 1 days);
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.RemoveToken,
        address(outgoing),
        address(_eth),
        0,
        0,
        0,
        uint32(block.timestamp + 180)
      )
    );
  }

  function test_AddThenRemovePreservesOwnershipAndReferencePrices() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    assertFalse(_pool.isBound(address(sol)));
    assertEq(_pool.getLiquidityTokens().length, 3);
    _settle(_sign(0.2e18, 4e18), 500_000);
    _pool.nextTransaction();
    assertTrue(_pool.isBound(address(sol)));
    assertEq(_pool.getDenormalizedWeight(address(sol)), 1e18);
    assertEq(sol.allowance(address(_pool), address(_settlement.vaultRelayer())), type(uint256).max);
    assertEq(_pool.getSpotPriceSansFee(address(_eth), address(_usdc)), 500_000_000_000_000_000_000_000_000);
    _removeRequest(sol);
    _settle(_sign(4e18, 0.2e18), 500_000);
    _pool.nextTransaction();
    assertFalse(_pool.isBound(address(sol)));
    assertEq(_pool.getNumTokens(), 2);
    assertEq(sol.balanceOf(address(_pool)), 0);
    assertEq(sol.allowance(address(_pool), address(_settlement.vaultRelayer())), 0);
    assertEq(_eth.balanceOf(address(_pool)), 1e18);
    assertEq(_usdc.balanceOf(address(_pool)), 2000e6);
    assertEq(_pool.totalSupply(), 100e18);
  }

  function test_PendingAdditionWithdrawsIncomingAssetBeforeFinalization() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 0);
    _pool.nextTransaction();
    vm.expectRevert(IBCoWRebalance.RebalancePending.selector);
    _pool.exitPool(10e18, new uint256[](2));
    _pool.exitPoolWithIdentity(10e18, new uint256[](3), _pool.liquidityIdentity());
    assertEq(sol.balanceOf(address(this)), 0.4e18);
    assertEq(_eth.balanceOf(address(_pool)), 0.72e18);
    _pool.endRebalance();
    assertTrue(_pool.isBound(address(sol)));
  }

  function test_AdditionJoinsIncludeIncomingAndCannotDilute() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 0);
    _pool.nextTransaction();
    sol.mint(address(this), 1e18);
    sol.approve(address(_pool), type(uint256).max);
    uint256[] memory limits = new uint256[](3);
    limits[0] = type(uint256).max;
    limits[1] = type(uint256).max;
    limits[2] = type(uint256).max;
    _pool.joinPoolWithIdentity(10e18, limits, _pool.liquidityIdentity());
    assertEq(sol.balanceOf(address(_pool)), 4.4e18);
    assertEq(_pool.totalSupply(), 110e18);
    _pool.endRebalance();
  }

  function test_ZeroIncomingBalanceAllowsProportionalLiquidityAndInvalidatesIdentity() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    bytes32 identity = _pool.liquidityIdentity();
    _pool.exitPoolWithIdentity(10e18, new uint256[](3), identity);
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _pool.exitPoolWithIdentity(10e18, new uint256[](3), identity);
    _settle(_sign(0.18e18, 3.6e18), 500_000);
    _pool.nextTransaction();
    assertEq(sol.balanceOf(address(_pool)), 3.6e18);
  }

  function test_FullExitDuringAdditionReturnsEveryTokenAndClearsProposal() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 0);
    _pool.nextTransaction();
    _pool.exitPoolWithIdentity(100e18, new uint256[](3), _pool.liquidityIdentity());
    assertEq(sol.balanceOf(address(this)), 4e18);
    assertEq(sol.balanceOf(address(_pool)), 0);
    assertEq(_pool.totalSupply(), 0);
    assertFalse(_pool.isBound(address(sol)));
    (uint256 id,,,,,,,,,) = _pool.rebalance();
    assertEq(id, 0);
  }

  function test_RemovalZeroBalanceAllowsExitAndLaterCompletion() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 500_000);
    _pool.nextTransaction();
    _removeRequest(sol);
    _settle(_sign(4e18, 0.2e18), 0);
    _pool.nextTransaction();
    _pool.exitPoolWithIdentity(10e18, new uint256[](3), _pool.liquidityIdentity());
    _pool.endRebalance();
    assertFalse(_pool.isBound(address(sol)));
    assertEq(_eth.balanceOf(address(_pool)), 0.9e18);
  }

  function test_RemovalResidualDonationBlocksCompletionButAllowsFullExit() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 500_000);
    _pool.nextTransaction();
    _removeRequest(sol);
    _settle(_sign(4e18, 0.2e18), 0);
    _pool.nextTransaction();
    sol.mint(address(_pool), 1);
    vm.expectRevert(IBCoWRebalance.RebalanceTargetsNotMet.selector);
    _pool.endRebalance();
    _pool.exitPoolWithIdentity(100e18, new uint256[](3), _pool.liquidityIdentity());
    assertEq(sol.balanceOf(address(this)), 1);
    assertEq(_pool.totalSupply(), 0);
  }

  function test_AdditionCancellationDoesNotAbandonIncomingDonation() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    sol.mint(address(_pool), 1);
    vm.warp(block.timestamp + 181);
    vm.expectRevert(IBCoWRebalance.RebalanceTargetsNotMet.selector);
    _pool.cancelRebalance();
    _pool.exitPoolWithIdentity(100e18, new uint256[](3), _pool.liquidityIdentity());
    assertEq(sol.balanceOf(address(this)), 1);
  }

  function test_UnfilledAdditionCanCancelWithoutBinding() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    vm.warp(block.timestamp + 181);
    _pool.cancelRebalance();
    assertFalse(_pool.isBound(address(sol)));
    assertEq(_pool.getLiquidityTokens().length, 2);
  }

  function test_TwoTokenPoolCannotRemove() public {
    vm.prank(vm.addr(_CURATOR_KEY));
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.RemoveToken, address(_eth), address(_usdc), 0, 0, 0, uint32(block.timestamp + 180)
      )
    );
  }

  function test_RequiredTokenMustExistAtInitializationAndCannotBeRemoved() public {
    RebalanceToken sol = new RebalanceToken(18);
    address[] memory assets = new address[](3);
    assets[0] = address(_eth);
    assets[1] = address(_usdc);
    assets[2] = address(sol);
    uint16[] memory minima = new uint16[](3);
    minima[2] = 500;
    uint16[] memory maxima = new uint16[](3);
    maxima[0] = 10_000;
    maxima[1] = 10_000;
    maxima[2] = 2000;
    TokenAllowlist policy = new TokenAllowlist(assets, minima, maxima);
    RebalancePoolHarness pool =
      new RebalancePoolHarness(address(_settlement), address(_trampoline), vm.addr(_CURATOR_KEY));
    pool.setTokenPolicy(address(policy));
    _eth.approve(address(pool), type(uint256).max);
    _usdc.approve(address(pool), type(uint256).max);
    pool.bind(address(_eth), 1e18, 4e18);
    pool.bind(address(_usdc), 2000e6, 5e18);
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    pool.finalize();
    sol.mint(address(this), 4e18);
    sol.approve(address(pool), 4e18);
    pool.bind(address(sol), 4e18, 1e18);
    pool.finalize();
    vm.prank(vm.addr(_CURATOR_KEY));
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.RemoveToken, address(sol), address(_eth), 0, 0, 0, uint32(block.timestamp + 180)
      )
    );
  }

  function test_ModuleCannotMutateItsOwnLifecycleAndCallbackRejectsStrangers() public {
    BCoWRebalanceModule module = BCoWRebalanceModule(_pool.REBALANCE_MODULE());
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    module.setTokenPolicy(address(0));
    vm.expectRevert(IBCoWRebalance.InvalidRebalance.selector);
    _pool.closeRebalance(true);
  }

  function test_RemovingNonLastTokenRepairsIndexesAndPreservesOtherAssets() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 4e18), 500_000);
    _pool.nextTransaction();
    vm.warp(block.timestamp + 1 days);
    vm.prank(vm.addr(_CURATOR_KEY));
    _pool.proposeRebalance(
      IBCoWRebalance.RebalanceRequest(
        IBCoWRebalance.RebalanceKind.RemoveToken, address(_usdc), address(_eth), 0, 0, 0, uint32(block.timestamp + 180)
      )
    );
    _settle(_sign(2000e6, 1e18), 500_000);
    _pool.nextTransaction();
    address[] memory active = _pool.getCurrentTokens();
    assertEq(active.length, 2);
    assertEq(active[1], address(sol));
    assertEq(_pool.getDenormalizedWeight(address(_eth)), 9e18);
    assertEq(_pool.getDenormalizedWeight(address(sol)), 1e18);
    assertEq(sol.balanceOf(address(_pool)), 4e18);
    assertFalse(_pool.isBound(address(_usdc)));
    _pool.exitPool(10e18, new uint256[](2));
    assertEq(sol.balanceOf(address(this)), 0.4e18);
  }

  function test_AdditionAtMaximumTokenCountIsRejected() public {
    _pool = new RebalancePoolHarness(address(_settlement), address(_trampoline), vm.addr(_CURATOR_KEY));
    _eth.approve(address(_pool), type(uint256).max);
    _usdc.approve(address(_pool), type(uint256).max);
    _pool.bind(address(_eth), 1e18, 5e18);
    _pool.bind(address(_usdc), 2000e6, 5e18);
    for (uint256 i; i < 6; ++i) {
      RebalanceToken token = new RebalanceToken(18);
      token.mint(address(this), 1e18);
      token.approve(address(_pool), 1e18);
      _pool.bind(address(token), 1e18, 1e18);
    }
    _pool.finalize();
    RebalanceToken incoming = new RebalanceToken(18);
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _addRequest(incoming);
  }

  function test_AdditionSurplusStaysWithLiquidityProviders() public {
    RebalanceToken sol = new RebalanceToken(18);
    _addRequest(sol);
    _settle(_sign(0.2e18, 5e18), 500_000);
    _pool.nextTransaction();
    assertEq(sol.balanceOf(address(_pool)), 5e18);
    assertEq(_pool.feeEscrow().claimable(vm.addr(_CURATOR_KEY), address(sol)), 0);
    _pool.exitPool(10e18, new uint256[](3));
    assertEq(sol.balanceOf(address(this)), 0.5e18);
  }
}
