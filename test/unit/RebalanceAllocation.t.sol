// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {BCoWRebalanceMath} from 'contracts/BCoWRebalanceMath.sol';
import {TokenAllowlist} from 'contracts/TokenAllowlist.sol';
import {Test} from 'forge-std/Test.sol';
import {ITokenAllocationPolicy} from 'interfaces/ITokenAllocationPolicy.sol';

contract RebalanceAllocationTest is Test {
  BCoWRebalanceMath private _math;

  function setUp() public {
    _math = new BCoWRebalanceMath();
  }

  function testFuzz_ReferenceQuoteNeverRoundsBelowExactPoolPrice(
    uint256 sold,
    uint256 a,
    uint256 b,
    uint256 u,
    uint256 v
  ) public view {
    sold = bound(sold, 1, 1e20);
    a = bound(a, 1, 1e20);
    b = bound(b, 1, 1e20);
    u = bound(u, 1e18, 50e18);
    v = bound(v, 1e18, 50e18);
    uint256 quote = _math.quoteReference(BCoWRebalanceMath.ReferencePrice(a, b, u, v, 0, 0), sold);
    assertGe(quote * a * v, sold * b * u);
    // Two upward-rounded divisions overquote by less than u/v + one raw unit.
    assertLe(quote, (sold * b * u + a * v - 1) / (a * v) + (u + v - 1) / v);
  }

  function testFuzz_AdditionQuoteUsesExactCuratorRatio(
    uint256 sold,
    uint256 numerator,
    uint256 denominator
  ) public view {
    sold = bound(sold, 1, 1e20);
    numerator = bound(numerator, 1, 1e20);
    denominator = bound(denominator, 1, 1e20);
    uint256 quote =
      _math.quoteReference(BCoWRebalanceMath.ReferencePrice(1e18, 0, 5e18, 0, numerator, denominator), sold);
    assertEq(quote, (sold * numerator + denominator - 1) / denominator);
  }

  function test_OptionalAndMandatoryPolicyBoundsAreExact() public {
    address[] memory tokens = new address[](3);
    tokens[0] = address(1);
    tokens[1] = address(2);
    tokens[2] = address(3);
    uint16[] memory minima = new uint16[](3);
    minima[0] = 500;
    uint16[] memory maxima = new uint16[](3);
    maxima[0] = 2000;
    maxima[1] = 10_000;
    maxima[2] = 2000;
    TokenAllowlist policy = new TokenAllowlist(tokens, minima, maxima);
    address[] memory active = new address[](2);
    active[0] = tokens[0];
    active[1] = tokens[1];
    uint256[] memory weights = new uint256[](2);
    weights[0] = 2.5e18;
    weights[1] = 47.5e18;
    _math.validatePortfolio(active, weights, 50e18, policy);
    weights[0]--;
    weights[1]++;
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _math.validatePortfolio(active, weights, 50e18, policy);
    weights[0] = 10e18;
    weights[1] = 40e18;
    _math.validatePortfolio(active, weights, 50e18, policy);
    weights[0]++;
    weights[1]--;
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _math.validatePortfolio(active, weights, 50e18, policy);
    active[0] = tokens[2];
    weights[0] = 5e18;
    weights[1] = 45e18;
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _math.validatePortfolio(active, weights, 50e18, policy);
  }

  function test_NoPolicyAllowsUnlistedTokensAndEnforcesActiveMinimum() public {
    address[] memory active = new address[](2);
    active[0] = address(123);
    active[1] = address(456);
    uint256[] memory weights = new uint256[](2);
    weights[0] = 1e18;
    weights[1] = 49e18;
    _math.validatePortfolio(active, weights, 50e18, ITokenAllocationPolicy(address(0)));
    weights[0]--;
    weights[1]++;
    vm.expectRevert(BCoWRebalanceMath.InvalidPortfolio.selector);
    _math.validatePortfolio(active, weights, 50e18, ITokenAllocationPolicy(address(0)));
  }

  function test_AllowlistRejectsDuplicatesInvalidBoundsAndImpossibleMinima() public {
    address[] memory tokens = new address[](2);
    tokens[0] = address(1);
    tokens[1] = address(1);
    uint16[] memory minima = new uint16[](2);
    uint16[] memory maxima = new uint16[](2);
    maxima[0] = 10_000;
    maxima[1] = 10_000;
    vm.expectRevert(TokenAllowlist.InvalidTokenLimits.selector);
    new TokenAllowlist(tokens, minima, maxima);
    tokens[1] = address(2);
    maxima[1] = 199;
    vm.expectRevert(TokenAllowlist.InvalidTokenLimits.selector);
    new TokenAllowlist(tokens, minima, maxima);
    maxima[1] = 10_000;
    minima[0] = 6000;
    minima[1] = 6000;
    vm.expectRevert(TokenAllowlist.InvalidTokenLimits.selector);
    new TokenAllowlist(tokens, minima, maxima);
  }
}
