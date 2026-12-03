<h1 align=center><code>Balancer CoW AMM</code></h1>

**Balancer CoW AMM** is an automated **portfolio manager**, **liquidity provider**, and **price sensor**, that allows swaps to be executed via the CoW Protocol.

Balancer is based on an N-dimensional invariant surface which is a generalization of the constant product formula described by Vitalik Buterin and proven viable by the popular Uniswap dapp.

## Development

Most users will want to consume the ABI definitions for BPool, BCoWPool, BFactory and BCoWFactory.

Use Node 22.9+ and pnpm 10. The repository pins Node for asdf and pnpm through `packageManager`. Run `pnpm install --frozen-lockfile` before development, followed by `pnpm prepare` to install Git hooks. Dependency lifecycle scripts are disabled because Foundry consumes the pinned Solidity sources directly.

This project follows the standard Foundry project structure. 

```
pnpm build   # build artifacts to `out/`
pnpm test    # run the tests
```

## Changes on BPool from [Balancer V1](https://github.com/balancer/balancer-core)
- Migrated to Foundry project structure
- Implementation of interfaces with Natspec documentation
- Replaced `require(cond, 'STRING')` for `if(!cond) revert CustomError()`
- Bumped Solidity version from `0.5.12` to `0.8.25` (required for transient storage)
  - Added explicit `unchecked` blocks to `BNum` operations (to avoid Solidity overflow checks)
- Deprecated `Record.balance` storage (in favour of `ERC20.balanceOf(address(this))`)
- Deprecated `gulp` method (not needed since reading ERC20 balances)
- Deprecated manageable pools:
  - Deprecated `isPublicSwap` mechanism (for pools to be swapped before being finalized)
  - Deprecated `rebind` method (in favour of `bind + unbind + bind`)
  - Deprecated exit fee on `unbind` (since the pool is not supposed to have collected any fees)
- Deprecated `BBaseToken` (in favour of OpenZeppelin `ERC20` implementation)
- Deprecated `BColor` and `BBronze` (unused contracts)
- Deprecated `Migrations` contract (not needed)
- Added an `_afterFinalize` hook (to be called at the end of the finalize routine)
- Implemented reentrancy locks using transient storage.
- Deprecated `joinswap` and `exitswap` methods (avoid single-token math precision issues)

## Features on BCoWPool

- Curator-signed, fill-or-kill standing orders accepted through ERC-1271.
- Canonical appData containing an order-specific `commit(h0, buyAmount)` pre-hook and `transferFee()` post-hook.
- Transaction-scoped reserve locks and the existing Balancer curve check protect liquidity.
- Curator fees come from limit surplus and are held in a separate escrow for withdrawal.
- Creator-controlled curator replacement and monotonic epoch revocation.
- Pairwise reweighting and token addition/removal with fixed reference prices, optional immutable allocation rules, proportional liquidity accounting and permissionless completion. No price feeds or 30-point movement cap. See [the implementation and operations](docs/token-membership-rebalance-design.md).

See [the design](docs/curated-standing-orders.md) and [curator operations and migration](docs/curator-operations.md) for deployment settings, exact signing bytes, hook budgets and validation limits.

## Features on BCoWFactory
- Added a `logBCoWPool` to log the finalization of BCoWPool contracts, to be called by a child pool.

## Features on BCoWHelper
- Supports the full set of tokens bound to a finalized pool.
- Returns the pairwise order with the greatest surplus at the supplied price vector.
- Bounds candidate output by Balancer's `MAX_OUT_RATIO` before inverse quoting, then bounds input by `MAX_IN_RATIO`.
- Returns unsigned curator quotes with canonical appData and both settlement hooks. The curator must sign before posting.
- Supports explicit token pairs in the amount-specific helper overloads; legacy methods remain two-token-only.

## Local seven-asset settlement

Run `pnpm run local:chain` in one terminal and `pnpm run local:demo` in another. This deploys CoW settlement and authentication, registers a local solver, creates an M7 portfolio, and executes and verifies signed orders on Anvil. No mainnet fork or submodule is required.

Run `pnpm run test:local:auction` with Anvil running to compare a funded local solver auction against ordinary weighted-AMM arbitrage. It exports JSON/CSV accounting reports and supports independent historical-state verification with `pnpm run local:auction:verify`. See [the auction methodology](docs/local-auction.md) for assumptions and limits.

Run `pnpm run test:local:protection` with Anvil running to verify proportional deposits/withdrawals before and after CoW settlement at the protective direct-swap fee.

Run `pnpm run test:local:rebalance` with Anvil running to deploy a fresh pool and verify progressive rebalancing through separate settlements.

See [the local M7 walkthrough](docs/local-m7.md) for prerequisites, commands, verification, and scope. Run `pnpm run test:local:settlement` for the corresponding tests without Anvil or an external RPC.

## Creating a Pool
- Create a new pool by calling the corresponding pool factory:
  - `IBFactory.newBPool(name, symbol)` for regular Balancer `BPool`s
  - `IBCoWFactory.newBPool(name, symbol)` for Balancer `BCoWPool`s, compatible with CoW Protocol
    > Being `name` and `symbol` strings with the desired name and symbol of the pool's ERC20 LP token
- Give ERC20 allowance to the pool by calling `IERC20.approve(pool, amount)`
- Bind tokens one by one by calling `IBPool.bind(token, amount, weight)`
  - The amount represents the initial balance of the token in the pool (pulled from the caller's balance)
  - The weight represents the intended distribution of value between the tokens in the pool
- For a CoW pool, choose the public swap fee during creation using the extended factory overload. Legacy overloads default to protective `MAX_FEE` (99.9999%). CoW pool fees are fixed from deployment; `setSwapFee` always reverts. Public fees do not apply to CoW orders. See [creator trading options](docs/creator-trading-options.md) for optional solver access and migration.
- Finalize the pool by calling `IBPool.finalize()`

# Deployments
Ethereum Mainnet:
  - BCoWFactory: [0xf76c421bAb7df8548604E60deCCcE50477C10462](https://etherscan.io/address/0xf76c421bAb7df8548604E60deCCcE50477C10462)
  - BCoWHelper: [0x3FF0041A614A9E6Bf392cbB961C97DA214E9CB31](https://etherscan.io/address/0x3FF0041A614A9E6Bf392cbB961C97DA214E9CB31)
  - BCoWHelper with arbitrary amounts: [0x03362f847b4fabc12e1ce98b6b59f94401e4588e](https://etherscan.io/address/0x03362f847b4fabc12e1ce98b6b59f94401e4588e#code)

Ethereum Sepolia:
  - BCoWFactory: [0x1E3D76AC2BB67a2D7e8395d3A624b30AA9056DF9](https://sepolia.etherscan.io/address/0x1E3D76AC2BB67a2D7e8395d3A624b30AA9056DF9)
  - BCoWHelper: [0xf5CEd4769ce2c90dfE0084320a0abfB9d99FB91D](https://sepolia.etherscan.io/address/0xf5CEd4769ce2c90dfE0084320a0abfB9d99FB91D)
  - BCoWPool: [0xE4aBfDa4E8c02fcAfC34981daFAeb426AA4186e6](https://sepolia.etherscan.io/address/0xE4aBfDa4E8c02fcAfC34981daFAeb426AA4186e6)

Gnosis Mainnet:
  - BCoWFactory: [0x703Bd8115E6F21a37BB5Df97f78614ca72Ad7624](https://gnosisscan.io/address/0x703Bd8115E6F21a37BB5Df97f78614ca72Ad7624)
  - BCoWHelper: [0x198B6F66dE03540a164ADCA4eC5db2789Fbd4751](https://gnosisscan.io/address/0x198B6F66dE03540a164ADCA4eC5db2789Fbd4751)
  - BCoWHelper with arbitrary amounts: [0xdb2aeab529c035469e190310def9957ef0398ba8](https://gnosisscan.io/address/0xdb2aeab529c035469e190310def9957ef0398ba8)

Arbitrum One:
  - BCowFactory with Pausable: [0xE0e2Ba143EE5268DA87D529949a2521115987302](https://arbiscan.io/address/0xe0e2ba143ee5268da87d529949a2521115987302)
  - BCoWHelper with arbitrary amounts: [0xdb2aeab529c035469e190310def9957ef0398ba8](https://arbiscan.io/address/0xdb2aeab529c035469e190310def9957ef0398ba8#code)

Base:
  - BCowFactory with Pausable: [0x03362f847B4fAbC12e1Ce98b6b59F94401E4588e](https://basescan.org/address/0x03362f847b4fabc12e1ce98b6b59f94401e4588e)
  - BCoWHelper with arbitrary amounts: [0x467665D4ae90e7A99c9C9AF785791058426d6eA0](https://basescan.org/address/0x467665d4ae90e7a99c9c9af785791058426d6ea0)
