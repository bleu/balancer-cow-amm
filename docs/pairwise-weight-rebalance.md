# Pairwise weight rebalancing: specification and PR plan

For the proposed next version, including token addition/removal, pool-reference pricing without feeds, and removal of the movement cap, see [Token membership and rebalance implementation design](token-membership-rebalance-design.md). The specification below records PR #14.

Status: implemented for review in the pairwise rebalancing PR, based on `feat/custom-portfolios`. Existing deployed pools retain their current behavior. The policy defaults and operational instructions below supersede the unresolved choices in the original discussion.

## Objective

Allow the curator to change a finalized pool's weights through one pairwise rebalance at a time. Commit minimum final token balances before execution, permit only the authorized exchange while pending, and activate the new weights only after those minimum balances are present. Anyone can finalize; an omitted or failed post-hook must not expose ordinary trading against the old weights and changed reserves.

Proportional joins and exits remain available between transactions. Their effect on BPT supply scales the active targets and invalidates outstanding rebalance orders. Existing transaction-scoped locking continues to protect settlement execution within a transaction.

Minimum balances alone do not prevent curator abuse: the protocol must independently constrain the targets, pricing, weight changes, and authorized outflows. Choosing allocations also retains investment risk even with fair execution.

## Example and accounting

Assume ETH = 2,000 USDC, USDC = $1, no execution costs, and 100 BPT. Weight ordering below is ETH/USDC: the requested final holdings are **20/80**, not 80/20.

| State | ETH | USDC | Active weights | BPT supply | Reference value/BPT |
| --- | ---: | ---: | --- | ---: | ---: |
| Initial | 1 | 2,000 | 50/50 | 100 | $40 |
| Pending, before trade | 1 | 2,000 | 50/50; target 20/80 committed | 100 | $40 |
| Trade filled, before finalization | 0.4 | 3,200 | 50/50; ordinary trading blocked | 100 | $40 |
| Finalized | 0.4 | 3,200 | 20/80 | 100 | $40 |

The authorized order sells 0.6 ETH for at least 1,200 USDC. Final minimum balances are 0.4 ETH and 3,200 USDC. Rebalancing itself neither mints nor burns BPT. An owner of 10 BPT retains 10% ownership: initially 0.1 ETH + 200 USDC, finally 0.04 ETH + 320 USDC.

The new curve starts at the resulting reserves. At the exact targets its fee-free marginal price is `(3200 / 0.4) * (0.2 / 0.8) = 2000 USDC/ETH`. Do not compare old and new invariant constants as a measure of retained LP value: their exponents differ. The old 50/50 curve would reject this exchange, so rebalance orders need a distinct validation path rather than weakening ordinary `verify()`.

## Scope

- One active proposal, one token pair, and at most one successfully executed fill-or-kill order per proposal. Replacement unfilled orders are allowed; a consumed proposal cannot authorize another fill, including when finalization was omitted.
- Both tokens must already be bound. No token additions/removals, single-asset liquidity operations, multi-pair settlement, or gradual weight interpolation.
- Update only the pair's weights and preserve their combined denormalized weight. Other weights and the total weight remain unchanged; enforce existing weight bounds.
- No curve-surplus curator fee on rebalance orders. Any future rebalance fee requires separate, explicit accounting within the execution budget.
- New deployment/version of the pool and factory as needed; do not assume existing deployed pools are upgradeable.

## State and proposed interface

Separate the persistent rebalance state from the existing transient settlement mutex. Reuse internal locking, balance-reading, hashing and authorization helpers where appropriate. The implementation exposes these APIs:

| Function | Authority | Purpose |
| --- | --- | --- |
| `proposeRebalance(...)` | Current curator, subject to independent policy | Persist the approved pair, targets, weights and deadlines; enter pending state. |
| `startRebalance(...)` | Settlement/trampoline, with authenticated rebalance authorization | Commit one exact order, snapshot execution state and take the transient settlement lock. |
| `endRebalance()` | Anyone | Check scaled minimum balances, activate committed weights, consume the proposal and unlock ordinary operations. |
| `cancelRebalance()` | Permissionless after defined expiry and safe-restoration checks | Invalidate authorizations and leave pending state only when restoring the old configuration is safe. |

Persist at least: proposal ID, pair, original targets, reference BPT supply, original weights and restoration balance baselines, proposed weights, deadlines, policy/reference data, liquidity revision and execution/consumption status. Bind an authorized order to the pool, chain, proposal ID, liquidity revision, and its complete order fields.

The settlement-only caller restriction is not sufficient authorization for a persistent lock: arbitrary solver interactions can call the trampoline. Authenticate the proposal and order before `startRebalance()` can change persistent state. A failed signature check elsewhere must not leave a successful pre-hook able to persist a malicious or unauthenticated lock.

## Lifecycle and operation permissions

1. **Active:** current behavior. No rebalance authorization is usable.
2. **Pending:** current curator has committed a policy-valid proposal. Ordinary CoW commitments and direct swaps are blocked pool-wide. Proportional joins/exits are permitted between transactions. Only the proposal's authorized pair order can trade.
3. **Executing:** this is an execution context inside one transaction, not an additional persistent phase. The existing transient lock blocks other commitments, joins, exits and swaps through the remainder of that transaction. No unrelated transaction can interleave.
4. **Pending after execution:** if the post-hook was omitted or reverted, persistent pending state survives. The executed proposal cannot authorize another fill. Anyone may call `endRebalance()` in a later transaction.
5. **Completed:** weights updated, authorizations invalidated, proposal consumed, ordinary operation restored. Keep the transient mutex taken until transaction end if finalization occurred inside a settlement; persistent completion must not enable a second commitment in that transaction.

Separate normal appData (`commit` / `transferFee`) from canonical rebalance appData (`startRebalance` / `endRebalance`). Both templates remain contract-derived; the curator cannot choose arbitrary hooks. Include the proposal/revision identity in the committed data. Re-measure hook gas budgets.

The current trampoline ignores hook failures. Therefore this design guarantees quarantine and permissionless completion, **not mandatory same-transaction completion**. It does not require a settlement wrapper.

## Target scaling with proportional liquidity

Store each original target `T0` and original BPT supply `S0`. At current supply `S`, require:

```text
minimumBalance = mulDiv(T0, S, S0, roundingUp)
```

Use full-precision arithmetic in raw token units. Derive targets from the original reference each time; do not repeatedly multiply already-rounded targets. Existing ETH/WETH naming in examples does not imply native ETH support: actual execution uses the bound ERC-20.

| Event before execution | Supply | Actual reserves | Scaled target ETH / USDC | Required sale |
| --- | ---: | --- | --- | --- |
| Initial | 100 | 1 ETH / 2,000 USDC | 0.4 / 3,200 | 0.6 ETH |
| Withdraw 10 BPT | 90 | 0.9 ETH / 1,800 USDC | 0.36 / 2,880 | 0.54 ETH |
| Alternatively deposit for 10 BPT | 110 | 1.1 ETH / 2,200 USDC | 0.44 / 3,520 | 0.66 ETH |

The existing exit fee is zero. Implement against actual minted/burned supply and proportional reserve deltas; do not assume arbitrary future fee policies preserve this relationship. BPT transfers do not change supply or targets.

Each successful join/exit increments a liquidity revision and invalidates previously signed rebalance orders under the existing transient mutex, so token callbacks cannot use stale authorization. An unfilled order may be replaced using the new revision. If an order already executed, a revision change must not reset consumption status or permit another fill. Joins/exits after execution scale the targets just as before execution; validate rounding bounds on both paths.

For pools with other bound assets, protect their holdings per BPT as well: they cannot fund the rebalance or be withdrawn through another order. Ordinary proportional joins/exits are the only authorized reductions. Define and test rounding tolerances rather than assuming exact integer proportionality.

Reject proposals at zero supply. Define a terminal path when all BPT exits while pending: consume/invalidate the proposal and clear pending state safely without dividing by zero or leaving an empty pool permanently pending. Confirm compatibility with existing empty-pool behavior.

## Execution validation and finalization

Before accepting a rebalance order, verify:

- Current authorized proposal, signer, epoch, revision, deadline and canonical appData; no unsigned solver path may bypass policy or curator approval.
- One full sell order, pair and direction fixed, receiver is the pool, zero CoW order fee, and supported balance markers.
- Sell amount cannot reduce the sold reserve below its scaled target. Buy limit must cover the incoming reserve's deficit to its scaled target. For the example: sell at most 0.6 ETH, receive at least 1,200 USDC.
- Independent execution-price/value limits remain valid at execution time, with token decimals, staleness, price movement and slippage handled explicitly.
- A proposal cannot authorize more than one successful fill even if hooks are omitted, fail, or are repeated in a later transaction. Establish this from durable consumption/order identity or settlement fill data; transient flags alone are insufficient.

`endRebalance()` must be permissionless and reentrancy-safe. It checks **both actual balances >= current scaled minimum balances**, applies any all-token safety checks, activates only the committed weights, invalidates signed ordinary and rebalance orders from the prior configuration, marks completion, and clears the persistent restriction last. Failure rolls back that call and leaves the pool pending.

Exact equality is forbidden: donations and execution surplus must not block completion. Donations can legitimately enable completion without a fill, but that unexecuted transition must pass a fresh independent target-value/allocation check against the original holdings per BPT. Meeting stale reserve targets alone is insufficient. Finalization must invalidate unfilled orders before unlocking so donated assets cannot enable a later stale outflow.

A later finalizer should not reprice an already executed exchange against a new market price. Execution is established by a nonzero settlement fill record, or by an authenticated attempt plus a decrease in outgoing holdings per BPT. The latter remains valid after settlement prunes an expired fill record: while pending, only that authenticated order can reduce the outgoing holdings per BPT, and proportional liquidity rounding preserves the original floor. The committed final reserve floors still apply.

Supported assets must be standard ERC-20 tokens without transfer fees, rebases or external balance confiscation. Such external reserve changes invalidate the outflow evidence and are outside this accounting model. When no execution can be established, completion revalidates original holdings and committed targets at the original reference supply against fresh prices (both scale homogeneously, avoiding false loss checks from integer target rounding), so an unfilled obsolete proposal cannot be activated through donations. If outgoing holdings were restored after a fill and its fill record has been pruned, fresh revalidation is conservative; expiry-based cancellation remains available with all original holdings restored.

## Recovery and economic limits

There is no function that reverses a previously mined trade. Cancellation must not restore old weights over depleted reserves merely because a deadline passed or no fill was recorded.

Recommended safe cancellation condition: after expiry, invalidate every proposal authorization and require restoration of the original minimum holdings per BPT for **all bound tokens**, using current supply and reviewed rounding rules. This can succeed when no exchange occurred, or when someone restores the original holdings. If restoration is unsatisfied, keep trading blocked, retain proportional withdrawals, and allow anyone to fund the deficits and finalize or restore. Do not give the curator an unconditional force-unlock.

Minimum holdings do not guarantee exact final allocation. Surplus or donations can change the ratio and introduce a price discrepancy when the committed weights activate. Accepting arbitrary positive surplus avoids donation-based finalization griefing, but its economic effects must be reviewed. Do not silently add exact allocation equality or a narrow ratio bound that an unsolicited transfer can violate.

Repeated joins/exits can invalidate orders and impair liveness. Proportional exits also let an LP leave before remaining execution costs are incurred. These are known tradeoffs of keeping liquidity operations available, not solved by target scaling.

## Economic policy implemented in this PR

- Rebalancing is disabled unless the immutable creator configures a reviewed `IRebalancePolicy` contract before finalization. There is no policy update after LP shares exist. Ordinary factory creation signatures remain compatible; setup can opt in before calling `finalize()`.
- `ChainlinkRebalancePolicy` freezes token/feed/max-age/decimal configuration at deployment. All feeds must use the same quote currency. It checks positive, completed, nonfuture, fresh answers using the [Chainlink feed interface](https://docs.chain.link/data-feeds/api-reference). USDC is independently priced rather than assumed permanently worth $1. Tokens/feed precision above 18 decimals are unsupported by this implementation.
- Proposal creation checks that target pair value retains the original pair's oracle value and that target allocation differs from the proposed pair weights by less than 2 bp. The policy floors both allocations to whole basis points and accepts a difference of at most one between those rounded values; this is not a symmetric 2 bp threshold. Execution checks the actual projected reserves at the signed order limit against current balances and prices, including rounding, rather than treating rounded minimum targets as an exact post-trade portfolio. The exact execution order must also buy at least the oracle-valued amount sold: outgoing quote value rounds up, incoming value down. There is no slippage allowance or rebalance fee. Real executions must cover their costs through external liquidity or price improvement.
- Each proposal can shift at most 30 percentage points of total pool weight, reduces the outgoing token's weight, and preserves the pair's weight sum. There is a one-day cooldown between proposals, including cancelled proposals. Proposal execution expires within five minutes; there is no notice period in this first version. The ordinary order-duration cap applies too.
- Finalization accepts surplus without imposing an allocation-ratio check; surplus/donation-driven curve deviations remain a documented tradeoff. Once execution is established, it does not query fresh prices. Unfilled/donation completion requires fresh independent revalidation.
- A new curator or signing-epoch revocation invalidates execution authorizations while permissionless completion and safe cancellation remain available. Ordinary curator signatures now include a configuration revision, invalidating previous configurations at proposal creation, closure, or curator replacement. Unsigned solver orders are always checked against the current curve; their authority comes from the current solver policy rather than a historical curator signature.
- Fill protection remembers the last authorized UID across liquidity revisions. Replacement attempts require an unfilled settlement record and must occur before that previous order expires. Once its validity expires, a record may have been cleared by settlement, so a new attempt is conservatively rejected; complete the proposal or cancel after safe restoration/expiry instead. This intentionally trades some liveness for single-fill protection.
- Proportional liquidity uses full-precision amounts while pending: joins round token contributions up and exits round withdrawals down. Target floors round up from the original supply reference, preventing repeated rounding from eroding per-share floors. Complete exit consumes the proposal with old weights unchanged; the pool retains its existing zero-supply re-entry limitations.

Feed selection, feed governance, market liquidity and oracle error remain economic dependencies. A malicious creator can configure an unsafe policy before initialization; LPs must inspect that choice. L2 deployments must use a sequencer-aware adapter when appropriate; this PR does not select chain-specific production feeds or publish a production deployment. Zero oracle-valued loss is not a guarantee of zero market loss.

## Operator tooling

Use Node 22.9+ and the shared `RPC_URL` / `PRIVATE_KEY` environment variables. The commands below do not load an environment file automatically; invoke Node with `--env-file-if-exists=.env` when needed. Never commit private keys. Amounts are raw token units and weights are denormalized 18-decimal values.

```sh
node script/rebalance.mjs status <pool>
node script/rebalance.mjs policy <pool> <reviewedPolicyAddress>
node script/rebalance.mjs propose <pool> <sellToken> <buyToken> <sellTargetRaw> <buyTargetRaw> <sellWeightRaw> <deadlineUnixSeconds>
node script/rebalance.mjs sign <pool> <sellAmountRaw> <buyAmountRaw> <validToUnixSeconds>
node script/rebalance.mjs finalize <pool>
node script/rebalance.mjs cancel <pool>
```

Configure the policy before finalization; `propose` requires the curator key. `sign` prints an authorized order, canonical appData, settlement signature and wrapped interactions; it sends no transaction and does not automatically post to CoW. API posting must strip the 20-byte owner prefix as with ordinary curated orders. Obtain fresh state and re-sign after any liquidity revision. Status requires no key; completion/cancellation can use any funded account.

The demo displays pending targets and offers permissionless completion/cancellation with wallet simulation. Ordinary curation skips pending pools. Existing deployments remain readable, and signing tooling falls back to the legacy ordinary signing type when the configuration getter is absent. No arbitrary-token feed discovery or policy configuration UI is included.

## Implementation delivered in this PR

1. **Policy and interfaces:** implement the defaults above; define proposal/order structs, events, custom errors, read APIs, and proposal/revision signing domain. Extend `IBCoWPool.sol`; wire new constructor settings through factory/deployer interfaces if required.
2. **Persistent state and gates:** implement proposal creation, permissions and state transitions in `BCoWPool.sol`. Add narrow extension hooks to `BPool.sol` for direct-swap gates and proportional liquidity callbacks; preserve base-pool behavior and transient settlement locking. Review modifier order and all callback paths.
3. **Liquidity accounting:** implement original-reference target scaling, revisions, restoration baselines and zero-supply handling. Verify finalization after joins/exits both before and after execution.
4. **Order authorization and hooks:** extend `BCoWAppData.sol` with the rebalance template; add authenticated `startRebalance`, rebalance-specific signature verification, durable single-fill protection, permissionless `endRebalance`, safe cancellation, and explicit ordinary-order invalidation. Keep normal curve checks and fee accounting intact.
5. **Tooling:** extend curator signing/appData utilities and ABI consumers under `demo/lib/`; expose proposal status, scaled targets and permissionless finalization/recovery calls. The ordinary curator must stop posting normal orders for pending pools. Add a local rebalance exercise using the real settlement/trampoline path.
6. **Documentation and deployment:** update curated-standing-order and curator-operation docs, README links, migration/deployment settings and generated ABI consumers. State that existing deployed contracts retain fixed weights.

## Required verification and acceptance criteria

- Exact ETH/USDC example, with actual ERC-20 decimals and 100 BPT; supply unchanged by rebalance, expected weights and withdrawal claims after completion.
- Stale unfilled donation completion is rejected, and completed fills remain finalizable after oracle staleness or pruning of settlement fill storage. Failed/omitted post-hook leaves persistent quarantine; any account can later finalize. Repeated finalization cannot update weights or pay fees twice.
- Both minimum balances required, equality succeeds, donations/surplus accepted, and unfilled orders invalidated when a donation enables completion.
- No malicious proposal, stale reference, unauthorized pre-hook, wrong revision, unsigned solver shortcut, replay, replacement order or second settlement can exceed the authorized outflow or fill a consumed proposal twice.
- Ordinary swaps/commitments remain blocked while pending. Joins/exits and competing commitments remain blocked inside the settlement transaction even after successful finalization. Exercise token callbacks and repeated hooks.
- Proportional mint/burn examples; multiple joins/exits, BPT transfers, tiny amounts, rounding boundaries, post-fill liquidity changes and complete exit. Stale orders fail after revisions.
- Cancellation after expiry succeeds only with safe restored holdings, invalidates all old authorizations, and cannot unlock the old curve over depleted reserves. Withdrawals remain possible between transactions when completion is unavailable.
- Multi-asset pool: only the selected pair moves, other weights remain fixed, pair weight sum preserved, and other-token per-share reserves protected.
- Curator replacement/revocation, order expiry, failed/no-fill settlement, oracle failure/staleness and deadline boundaries.
- Integration coverage must exercise ignored hook failures using the real trampoline semantics. Add fuzz/invariant coverage for scaled minimums, authorization consumption, and rounding; a happy-path unit test is insufficient.

Run focused Foundry tests during implementation, then `pnpm build`, `pnpm test`, `pnpm lint:check`, and `pnpm lint:natspec`. Run `pnpm test:demo` for changed signing/tooling, plus `pnpm demo:typecheck` and `pnpm demo:build` if UI/ABI consumers change. Measure hook gas for the maximum supported token count and check deployment bytecode size.

Suggested PR title: **Add protected pairwise weight rebalancing with permissionless finalization**.

## Build and deployment limits

The default Foundry profile enables IR compilation and optimizes for bytecode size (`optimizer_runs = 1`). Canonical appData and common/exact-order validation live in an immutable `BCoWOrderVerifier` deployed during pool construction; balances, authorization attempts, weights and lifecycle state stay in the pool. `BCoWOrderHash` uses the exact CoW type hash with a memory-safe copy of the static order tuple to avoid the legacy hashing routine's unsafe-memory optimizer restriction. Real-settlement tests exercise compatibility with CoW's own hashing.

The factory's creation-code fragments continue to deploy the extended pool. Regression tests assert EIP-170 runtime and EIP-3860 initcode limits on production contracts, rather than relying on the larger limits available to test harnesses. Re-measure sizes when changing compiler/optimizer settings.

The new settlement tests run with `pnpm test:rebalance` and are included in CI. For a cross-language smoke test using actual separate transactions, start `anvil --host 127.0.0.1 --port 18546 --chain-id 31339 --silent`, compile fixtures with `pnpm build`, and run `pnpm test:rebalance:transactions`. This script refuses other chain IDs, deploys the production factory/pool and local test tokens/feeds, signs with the shared JavaScript helper, omits the post-hook, and finalizes from another account in a later transaction.

## Validation recorded for this PR

- 305 unit tests passed, one existing skip; includes production deployment-size assertions.
- 55 local settlement tests passed, including 32 pairwise-rebalance cases and supply-scaling fuzz coverage (1,000 runs).
- 21 mainnet-fork integration tests passed, two existing skips; gas snapshots refreshed for the IR build and helper deployment.
- The separate-transaction Anvil smoke test passed with the production factory/pool and JavaScript signer.
- 34 JavaScript tests, production demo build, TypeScript, Solhint/format checks and NatSpec passed. The tracked base mocks regenerate and compile using `pnpm smock`; generation is now scoped to the three tracked base contracts because the upstream abstract-constructor generator cannot synthesize this extension.
- `pnpm lint:bulloak` reports 182 existing tree/name mismatches. The unchanged base branch reports the same 182 failures in a separate checkout; this PR does not rename unrelated tests.

Measured production runtime: pool 24,509 bytes; order verifier 7,811 bytes; factory 4,589 bytes. Pool creation code is 37,431 bytes before constructor arguments; factory creation code is 43,771 bytes before arguments. The pool has limited remaining EIP-170 headroom, and the regression assertion must stay enabled.
