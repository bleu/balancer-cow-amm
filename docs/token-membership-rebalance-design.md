# Token membership and rebalance implementation design

Status: implemented in the token membership rebalance branch. This extends the implementation described in [Pairwise weight rebalancing](pairwise-weight-rebalance.md). That document records PR #14; this design replaces its oracle pricing requirements and 30-percentage-point movement cap for the next pool version.

The curator can rebalance two existing tokens, introduce one token by selling an existing token, or remove one token by selling its entire balance into another existing token. Every proposal concerns one pair and authorizes at most one successful fill-or-kill trade. BPT ownership is unchanged by the transition itself.

## Agreed behavior

| Concern | Behavior |
| --- | --- |
| Existing pair pricing | Snapshot the pool's fee-free marginal price at proposal creation and retain that reference through completion. |
| New token pricing | The curator supplies the initial price. CoW competition can improve execution; it does not guarantee correction of a poor curator limit. |
| Execution | Sell at the reference price or better. Surplus remains in the pool; no rebalance curator fee. |
| Price feeds | No feed configuration, oracle calls, freshness checks, or oracle-based policy requirements. |
| Movement cap | Remove the 30-percentage-point cap. |
| Active membership | Between 2 and 8 active tokens after completion. No active token has zero weight. |
| Minimum allocation | At least 2% of total weight for each active token, plus the existing underlying denormalized weight bounds. |
| Token restrictions | An optional immutable token policy selected by the creator before finalization. No policy means unrestricted token eligibility. |
| Policy minimum | A positive minimum makes a token mandatory. Optional tokens have a zero policy minimum, but still need at least 2% whenever active. |
| Liquidity | Proportional joins and exits include all participating assets, including an incoming token not yet active for trading. |
| Recovery | Retain pending-state trading restrictions, permissionless completion, and expiry-based cancellation only after safe restoration. |

Keep the existing one-day proposal cooldown, five-minute maximum proposal execution window, order-duration limit, and curator authorization model. Removing the movement cap does not remove these timing rules. Existing deployed pools remain unchanged.

This version does not support replacing one token with another in a single proposal. At eight active tokens, remove an existing token before adding another. At two active tokens, add another before removing one.

## Components and responsibilities

`BCoWRebalanceState` holds proposal state, reference snapshots, and restoration accounting in the pool. A fixed `BCoWRebalanceModule` executes proposal creation, policy configuration, completion, and cancellation by delegatecall. `BCoWRebalance` exposes the pool entry points and proportional liquidity accounting. `BCoWPool` retains signature authorization, settlement locking, consumed-order protection, and relayer approvals. `BCoWOrderVerifier` validates the exact order and committed price. Keep calculation/validation code outside pool runtime where practical because PR #14 left little EIP-170 headroom.

Use the stateless `BCoWRebalanceMath` helper for target and price calculations. Add an immutable `TokenAllowlist` implementation and `ITokenAllocationPolicy` interface for eligibility and allocation bounds. The policy has no pricing responsibility.

Refactor `BPool` to expose internal membership bookkeeping and a virtual liquidity-token list. Do not enable its external setup-only `bind`/`unbind` functions after finalization. In particular, do not reuse `unbind`'s transfer to the controller: removal must not send LP assets to a privileged account.

## Proposal interface and stored state

Use one proposal entry point with an explicit mode:

```solidity
enum RebalanceKind { Reweight, AddToken, RemoveToken }

struct RebalanceRequest {
    RebalanceKind kind;
    address sellToken;
    address buyToken;
    uint256 sellWeightAfter;
    uint256 initialPriceNumerator;
    uint256 initialPriceDenominator;
    uint32 deadline;
}

function proposeRebalance(RebalanceRequest calldata request) external;
function setTokenPolicy(address policy) external; // creator, before finalization
function getLiquidityTokens() external view returns (address[] memory);
```

The initial price means raw buy-token units per raw sell-token unit. Both price fields must be positive for addition and zero for other modes. Tooling converts human prices using token decimals; on-chain comparisons use raw amounts and full-precision arithmetic. Do not introduce a price precision limit inherited from the removed feed implementation.

The contract derives reserve targets; the curator no longer supplies arbitrary targets. For additions, the curator controls the new token's initial price and requested allocation, not an independent set of balances.

Extend `Rebalance` with the kind, old weights, reference balances, committed price representation, and reference supply. Preserve the proposal ID, liquidity revision, deadline, target balances, new weights, and all-token restoration baselines. Reference values never change during a proposal. Store existing-pair prices as snapshot factors. Quote with two upward-rounded full-precision divisions: `ceil(ceil(sold * b / a) * u / v)`. This never weakens the exact rational reference; the overquote is less than `u/v + 1` raw incoming units. Extreme inputs whose intermediate/result cannot fit uint256 revert.

Retain proposal-ID/revision/epoch/order binding. The signed order is transitively bound to the mode, initial price, targets, and membership through its immutable proposal ID. Expose a new capability/version getter so clients distinguish this ABI from PR #14 and older fixed-weight pools.

### Mode validation

| Mode | Before proposal | Weight transition | Membership at completion |
| --- | --- | --- | --- |
| Reweight | Both tokens active | Sell weight decreases but stays positive; buy weight increases by the same amount | Unchanged |
| AddToken | Sell active, buy inactive; fewer than 8 active tokens | Sell weight decreases but stays positive; new buy weight is the difference | Bind buy token internally |
| RemoveToken | Both tokens active; more than 2 active tokens | Sell weight becomes zero; buy receives all of its weight | Unbind sell token internally |

Reject same-token pairs, zero supply, another pending proposal, invalid deadlines, and unauthorized proposers. Preserve total denormalized weight in every mode. Validate all resulting active weights against `MIN_WEIGHT`, `MAX_WEIGHT`, `MAX_TOTAL_WEIGHT`, the explicit 2% floor, and optional policy bounds. Zero is allowed only for the token being removed, outside the final active set.

The current `MIN_WEIGHT = 1e18` represents 2% only when total denormalized weight is `50e18`. For other totals, enforce both the absolute existing bound and `weight / totalWeight >= 2%` with exact comparisons. Do not silently rescale deployed-style portfolios or change their total weight.

## Reference price and reserve targets

The reference is the fee-free marginal pool price, not a finite-size quote along the old curve and not the public-swap-fee-adjusted price. This is a dedicated portfolio transition, so it does not require satisfying the old invariant. Ordinary trading continues to use its existing checks.

Let `A` be the sell token and `B` the buy token. At proposal creation, snapshot balances `a`, `b`, weights `u`, `v`, and BPT supply `S0`. New weights are `u1`, `v1`, with `u1 + v1 = u + v` for existing pairs. Define `p` as buy-token raw units per sell-token raw unit.

For an existing pair:

```text
p = (b / v) / (a / u) = b*u / (a*v)
aTargetExact = a * u1 / u
bTargetExact = b * v1 / v
```

At exact arithmetic, selling `a - aTargetExact` at `p` produces `bTargetExact`. The new marginal price equals the old price. For removal, `u1 = 0`, so the outgoing target is zero and the entire outgoing balance is sold. The receiving token's balance and weight grow proportionally; prices between remaining tokens are preserved at the reference execution.

For addition, let `v = 0` as a proposal accounting convention only; never insert a zero-weight token into active trading math. The curator supplies `p`:

```text
v1 = u - u1
aTargetExact = a * u1 / u
bTargetExact = p * a * v1 / u
```

An existing unsolicited balance of the inactive buy token is included in liquidity accounting once proposed, but does not lower the committed per-unit exchange rate. Treat balances beyond required reserves as surplus; never allow donations to subsidize an order below `p`.

Round nonzero reference reserve targets upward in raw units. A removal target is exactly zero. At current supply `S`, scale every target directly from its original reference:

```text
target(S) = ceil(target(S0) * S / S0)
```

Never repeatedly scale rounded values. Reject additions/reweights whose nonzero target would violate `MIN_BALANCE`. Conservative rounding may require a small amount of execution improvement; the CLI must expose the actual integer amounts.

At authorization, compute sellable quantity from current actual balances and the scaled outgoing target. Require one exact sell amount equal to that quantity, rather than permitting a smaller trade that may leave the transition incomplete. For removal, this is the entire current outgoing balance. Reject zero-amount orders; donation-only completion can be checked separately.

Require the order's minimum buy amount to cover both:

1. The deficit to the scaled incoming target.
2. The sold amount converted at the committed reference price, rounded upward.

The verifier checks these conditions independently. No amount of incoming donations may relax the price limit. Outgoing donations present before authorization are included in the exact sell amount and priced at the same reference.

Proportional liquidity changes invalidate unfilled signatures and may change exact integer amounts. They never update the reference price. A changed balance after signing may make execution revert; fetch state and re-sign an unfilled order through the existing replacement rules.

### Examples

Assume exact arithmetic and no surplus:

| Operation | Initial holdings and weights | Trade | Final holdings and weights |
| --- | --- | --- | --- |
| Reweight | 1 ETH + 2,000 USDC at 50/50 | Sell 0.6 ETH for 1,200 USDC | 0.4 ETH + 3,200 USDC at 20/80 |
| Add SOL | 1 ETH + 2,000 USDC at 50/50; curator sets 20 SOL/ETH | Sell 0.2 ETH for 4 SOL | 0.8 ETH + 2,000 USDC + 4 SOL at 40/50/10 |
| Remove SOL | 0.8 ETH + 2,000 USDC + 4 SOL at 40/50/10 | Sell all 4 SOL for 0.2 ETH | 1 ETH + 2,000 USDC at 50/50 |

These examples keep the same BPT supply and ownership percentages. Better execution increases LP assets but can move the resulting marginal price away from the reference. The guarantee is the committed exchange floor and reserve floors, not exact post-surplus spot-price equality or protection against subsequent market moves.

## Immutable token eligibility and allocation policy

Replace the mandatory `rebalancePolicy` pricing configuration with an optional `tokenPolicy`. A zero policy address imposes no token allowlist or per-token allocation bounds; it must not disable rebalancing. Retain the creator's existing ability to replace/revoke curator authorization. No additional rebalance-enable setting is introduced in this design.

The creator sets the policy before pool finalization. Freeze its address afterward. The supplied `TokenAllowlist` has constructor-only configuration, no owner/setters, and no upgrade mechanism. Anyone can deploy this helper; only the pool creator chooses which instance the pool uses. A custom policy must also have immutable behavior to match this design; freezing a proxy address alone would not provide that property.

Suggested read interface:

```solidity
function tokenLimits(address token)
    external view returns (bool allowed, uint16 minWeightBps, uint16 maxWeightBps);
function requiredTokens() external view returns (address[] memory);
```

Unlisted tokens in `TokenAllowlist` are disallowed. Validate duplicate addresses, invalid ranges, more than eight required tokens, impossible aggregate required minima, and required maxima below the effective active minimum. The required-token list lets initialization detect missing mandatory assets, rather than inspecting only tokens already bound.

Validate the initial active portfolio at finalization and the proposed final portfolio at proposal creation/completion. A policy allocation means normalized weight, not a continuously enforced market-value allocation: prices and surplus can move actual value shares.

For each active token, require eligibility, the global active minimum, and its configured min/max. For an absent token, require its configured minimum to be zero. Use exact integer comparisons against total weight; do not floor percentages before comparing. A token with a 5% minimum must be present initially and cannot be removed. A token with a zero minimum and 20% maximum can be absent or active between the effective minimum and 20%.

## Pending liquidity and asset ownership

Separate active trading tokens from liquidity tokens:

```text
ordinary state: liquidityTokens = activeTokens
pending addition: liquidityTokens = activeTokens followed by incomingToken
pending reweight/removal: liquidityTokens = activeTokens
```

Use this list in both `joinPool` and `exitPool`, including after a trade whose finalization hook failed. Ordinary trading and unsigned solver orders remain blocked while pending. The incoming token becomes eligible for ordinary trading only after completion.

For a pending addition before execution, the incoming balance can be zero. After a removal fill, the outgoing balance can be zero. The existing liquidity loops reject zero amounts; change the pending path to allow a zero contribution/withdrawal for a zero balance or rounded-zero amount, while still enforcing the caller's amount limits. Keep ordinary-state behavior unchanged unless separately required.

Require amount-array lengths to match the returned liquidity list. Clients must fetch the list and proposal/configuration identity together; add a versioned liquidity entry point that checks the expected identity before executing. This prevents an old positional array from applying to a changed token list of the same length. Reject legacy liquidity calls while a membership proposal is pending; updated clients use the identity-checked interface. Preserve legacy entry points for ordinary state and pending reweights.

Joins round contributions up; exits round withdrawals down. On a complete exit, transfer every liquidity token's full remaining balance, invalidate all authorizations, and clear the proposal without activating new membership. This avoids stranded incoming tokens and zero-supply target division. Retain existing empty-pool re-entry limitations.

Every join/exit increments the proposal's liquidity revision. A revision invalidates unfilled orders but never resets execution consumption. Rebalance itself mints/burns no BPT. Protect unaffected tokens' balances per BPT using the existing restoration accounting.

## Settlement and completion

Retain canonical `startRebalance`/`endRebalance` hooks, complete order-field checks, exact curator authentication, zero CoW order fee, and the transaction-scoped mutex. The incoming token exception applies only to the exact authorized addition order; ordinary order verification still requires both tokens active.

Preserve durable single-fill protection and conservative replacement restrictions around expired/pruned settlement fill records. A completed fill cannot be replaced after a liquidity revision or a failed finalization hook. Continue to invalidate ordinary curator signatures when proposals open/close or membership changes.

Permissionless completion checks the scaled reserve floors, unaffected-token restoration floors, and final token policy. There are no fresh-price calls. For reweight/addition, donations may satisfy the committed floors without a fill; completion still consumes and invalidates all authorizations before trading resumes. This explicitly replaces PR #14's oracle-based donation revalidation with the fixed proposal reference.

For addition, create the incoming token's active record and index only at completion, set the committed positive weight, and grant the vault relayer allowance under the mutex. A received token does not need an outgoing allowance during the addition trade. If allowance setup fails, completion reverts and withdrawals remain available through the pending liquidity list.

For removal, require the outgoing balance to be exactly zero before deleting its active record. Revoke its vault relayer allowance, update the receiving weight, and remove the outgoing address using the existing swap-and-pop index bookkeeping. No transfer to the creator/curator/controller occurs. An ordinary zero-weight record is never exposed.

All external token calls run under the mutex. Keep the mutex taken to transaction end after completion inside settlement; clearing persistent pending state must not enable another commitment in that transaction. Emit mode, final membership, weights, and proposal identity so indexers refresh the portfolio.

## Cancellation and residual tokens

After expiry, cancellation requires all original active assets' holdings per BPT to be restored. It never restores old weights over depleted holdings. Incoming tokens from a pending addition remain LP-owned; cancellation must additionally require their balance to be zero before discarding the pending liquidity list. An unfilled addition with no incoming donations cancels directly. A filled addition normally completes; restoration alone does not authorize gifting or abandoning the acquired token.

The strict zero-balance rule for removal has a deliberate liveness limitation: a donation after order construction can invalidate the exact sell amount, and a donation after the fill can prevent removal completion. The one-fill rule forbids selling a residual in a second trade under the same proposal. Keep the pool pending with proportional withdrawals available; full exit drains all participating assets, or restoration enables cancellation. Do not silently sweep or ignore the residual.

Likewise, an incoming donation can prevent cancellation of an addition while remaining LP-owned. Zero-balance requirements cannot simultaneously guarantee unrestricted donation tolerance. A retirement-asset accounting system or a separate residual-distribution mechanism would be an additional feature; neither is included here. Post-removal donations to an already inactive token are outside active LP reserve accounting and have no privileged sweep path in this version. Frontends must not present arbitrary inactive balances as portfolio reserves.

These are explicit consequences of requiring complete liquidation, one successful trade, and no abandoned participating assets. They require visibility in operator status/recovery guidance.

## Contract and tooling changes

| Area | Change |
| --- | --- |
| `BCoWRebalance.sol` and shared state/module | Expose lifecycle delegation and liquidity identities; store references and floors; derive targets and apply membership in the fixed module; remove the cap and feed policy. |
| `BCoWOrderVerifier.sol` | Replace oracle validation with reference-price/target checks, enforce exact sell amount, support the incoming token only for an authorized addition, remove fresh-price completion checks. |
| `BCoWPool.sol` | Select the immutable lifecycle module, expose its validator/callback, and retain signature/consumption protections. |
| `BPool.sol` | Extract internal membership bookkeeping and virtual liquidity iteration; support pending zero-amount entries through narrow extension hooks. |
| Interfaces | Update `IBCoWRebalance`; add `ITokenAllocationPolicy`; retire `IRebalancePolicy` from the new pool path. |
| Chainlink policy | Remove `ChainlinkRebalancePolicy` and feed fixtures from the new implementation once no consumers remain; preserve historical PR documentation. |
| Factory/helper | Ensure creation-code deployment, initialization validation, capability discovery, and production bytecode checks match the new pool. |
| CLI/signing | Commands for reweight/add/remove and token policy; addition price conversion; display exact trade amounts, reference price, liquidity tokens, residual blockers, policy bounds, and final membership. |
| Demo | Add incoming-token proposal controls and initial price; removal action; mandatory-token explanations; liquidity identity checks and zero-amount entries; refresh membership after completion. |
| Tests/docs | Replace feed-dependent economics tests and deployment fixtures; retain authorization/recovery tests; document reference pricing and immutable policy setup. |

Do not leave a zero-policy check that accidentally disables unrestricted pools. Do not reuse the old `setRebalancePolicy` ABI with new semantics; version the capability and update consumers explicitly. Legacy signing fallback remains for older deployed pools.

## Deployment and shared storage

Deploy `BCoWRebalanceModule` first, then `BCoWFactory(settlement, trampoline, bdaoMsig, module)`. The factory reports settings version 3 and supplies this fixed module in every pool's settings. Direct pool deployments supply `Settings.rebalanceModule`. There is no module setter or upgrade path. Existing deployed pools and factories keep their own behavior.

`BPoolState` and `BCoWRebalanceState` are shared abstract storage definitions inherited in the same order by the pool and module. The module uses the same transient lock slot as the pool and rejects direct lifecycle calls. Only the four pool lifecycle entry points delegate; ordinary calls do not pass through a fallback router. The pool's `closeRebalance` callback requires a self-call under the mutex and invalidates order attempts before unlocking. ERC-20 callbacks cannot invoke it.

The per-pool order verifier remains immutable and stateless. Ordinary curator signature recovery also runs there to retain deployment headroom; ordinary order pricing and curator fee accounting retain their existing behavior. The factory continues using its original creation-code fragment deployer. Size regression checks cover pool, verifier, module, and factory runtimes plus pool/factory initcode. `pnpm test:rebalance:layout` independently compiles storage layouts and checks all 19 shared fields, including nested struct/mapping layouts; CI runs it alongside settlement tests.

Foundry deployment scripts create the shared module before the factory. `demo/deploy.mjs` requires `REBALANCE_MODULE` pointing to a deployed module; its dry-run/export and broadcast paths encode the fourth constructor argument. No production deployment is part of this change.

## Operator commands

Run with Node 22.9+, `RPC_URL`, and `PRIVATE_KEY` for signing or transactions. Addresses are ERC-20 addresses. Weights are raw denormalized 18-decimal integers; deadlines are Unix seconds. The addition price is human-readable incoming tokens per outgoing token, converted using both tokens' decimals. `status` requires no key.

```sh
node script/rebalance.mjs status <pool>
node script/rebalance.mjs policy <pool> <immutablePolicyOrZero>
node script/rebalance.mjs reweight <pool> <sellToken> <buyToken> <sellWeightAfterRaw> <deadline>
node script/rebalance.mjs add <pool> <sellToken> <newToken> <sellWeightAfterRaw> <initialBuyTokensPerSellToken> <deadline>
node script/rebalance.mjs remove <pool> <sellToken> <buyToken> <deadline>
node script/rebalance.mjs sign <pool> <sellAmountRaw> <buyAmountRaw> <validTo>
node script/rebalance.mjs finalize <pool>
node script/rebalance.mjs cancel <pool>
```

`status` shows current targets, reference factors, active/liquidity assets, and exact sell/minimum buy amounts. `sign` prints the order, authorization, canonical appData and interactions without posting or executing it. Use the real settlement path to execute the single signed order. After a fill, use completion or recovery rather than signing a second trade. The UI offers curator proposal controls and permissionless recovery; it does not submit rebalance auctions automatically.

## Implementation sequence

1. Implement reference-price math and replace oracle checks for existing-pair reweights. Remove the 30-point cap. Verify the existing ETH/USDC example and larger shifts before introducing membership changes.
2. Implement the immutable allocation helper, initial/final portfolio validation, and unrestricted zero-policy behavior.
3. Extract internal membership and liquidity iteration hooks. Add identity-checked liquidity calls and test pending zero balances.
4. Implement addition with curator price, incoming reserve ownership, approval activation, completion/cancellation, and complete-exit handling.
5. Implement removal with exact full-balance sale, allowance revocation, active-list cleanup, and residual-donation recovery behavior.
6. Update signing/CLI/demo/deployment consumers, measure sizes and hook gas, and run real-settlement and separate-transaction recovery coverage.

Each stage must keep production runtime/initcode within EIP-170/EIP-3860. Move stateless work into the verifier/helper if necessary; do not raise production size limits to make the build pass.

## Verification and acceptance

- Reweight, add, and remove examples produce expected balances, weights, membership, and unchanged BPT ownership. Include actual differing ERC-20 decimals.
- Existing-pair reference prices and unaffected pair prices are preserved within conservative integer rounding at reference execution. Better execution leaves additional LP assets.
- Movements above 30 percentage points succeed when final weights and policy allow them. No feed address, oracle response, or freshness condition is needed in any new-pool path.
- Fuzz price comparisons, target derivation/scaling, tiny balances, maximum supported inputs, and overflow boundaries. Reference limits cannot be bypassed by incoming donations or rounding.
- Reject invalid membership modes, additions at eight tokens, removals at two, zero/subminimum active weights, and nonzero removal weights. Active zero weights never reach swap math.
- Validate immutable policy setup, missing required tokens at initialization, mandatory-token removal rejection, optional-token addition/removal, absent policy, exact min/max boundaries, and unchanged total weight.
- Pending addition withdrawals return incoming assets before finalization; pending removal withdrawals tolerate zero outgoing balance. Joins include incoming holdings and cannot dilute them. Cover zero-rounded entries and complete exits before/after fills.
- Old liquidity identities and signatures fail after proposal/membership/revision changes. Completed fills cannot execute twice across liquidity changes, hook failures, or settlement record pruning.
- Omitted/failed post-hook leaves ordinary trading blocked and permissionless completion available. Donation-only completion uses committed floors without oracle calls. Cancellation cannot abandon incoming assets or restore an unsafe old curve.
- Removal sells all current outgoing holdings and revokes approval; remaining token indexes are correct. Exercise donations before signing, after signing, after fill, and after removal, including documented completion blockers.
- Exercise malicious callbacks, allowance failure, failed/no-fill settlement, curator replacement, epoch revocation, deadlines, and standard unsupported-token assumptions. Fee-on-transfer, rebasing, and confiscatable balances remain outside this accounting model.
- Update JavaScript signer tests, demo typecheck/build, real CoW settlement tests, and separate-transaction permissionless recovery smoke tests. Re-measure maximum-token hook gas and production deployment sizes.

Run focused Foundry tests during implementation, then the repository build, unit/integration/rebalance suites, JavaScript tests, formatting/Solhint/NatSpec, demo typecheck/build, and deployment-size checks appropriate to changed consumers. This design records future acceptance criteria, not completed implementation validation.

## Validation recorded for this implementation

- 380 unit/local tests passed, one existing skip. This includes 47 real-settlement rebalance tests and 1,000-run pricing/scaling fuzz tests.
- Production deployment-size assertions passed. Runtime sizes: pool 24,274 bytes, verifier 11,867 bytes, lifecycle module 8,370 bytes, factory 4,671 bytes. Pool initcode is 41,346 bytes before arguments; factory initcode is 47,967 bytes before arguments.
- Separate-transaction Anvil smoke tests passed for reweighting, addition/removal, omitted post-hook recovery, pending incoming-token withdrawals, stale liquidity identity rejection, approval revocation and BPT claims using production contracts and the JavaScript signer.
- The 19-field storage layout check, full Foundry build, two deployment gas tests, 38 JavaScript tests, demo build/typecheck, formatting/Solhint and NatSpec passed. Deployment gas snapshots were refreshed.
- Mainnet-fork tests were not run because no archive RPC is configured. Bulloak reports 181 existing tree/name mismatches, reproduced from an unchanged `dev` snapshot.
