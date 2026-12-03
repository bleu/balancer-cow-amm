import { ethers } from "ethers";
import {
  POOL_ABI,
  FACTORY_ABI,
  TOKEN_ABI,
  lower,
  ESCROW_ABI,
} from "./shared.mjs";
export class Chain {
  constructor(config) {
    this.config = config;
    this.provider = new ethers.providers.JsonRpcProvider(
      { url: config.rpcUrl, timeout: 20000 },
      config.chainId
    );
  }
  pool(address) {
    return new ethers.Contract(address, POOL_ABI, this.provider);
  }
  async snapshot(address, { wallet, strict = true } = {}) {
    const c = this.config,
      p = this.pool(address);
    const block = await this.provider.getBlock("latest");
    const opt = { blockTag: block.number };
    if ((await this.provider.getNetwork()).chainId !== c.chainId)
      throw Error("RPC network mismatch");
    if (!c.factory) throw Error("Factory not configured");
    const factory = new ethers.Contract(c.factory, FACTORY_ABI, this.provider);
    const [ownerFactory, registered, finalized] = await Promise.all([
      p.FACTORY(opt),
      factory.isBPool(address, opt),
      p.isFinalized(opt),
    ]);
    if (lower(ownerFactory) !== lower(c.factory) || !registered)
      throw Error("Pool is not registered by the configured factory");
    const addresses = await p[
      finalized ? "getFinalTokens" : "getCurrentTokens"
    ](opt);
    const preset = c.assets;
    const readToken = async (a, active = true) => {
      const token = new ethers.Contract(a, TOKEN_ABI, this.provider);
      const fallback = preset.find((x) => lower(x.address) === lower(a));
      const [balance, denorm, decimals, symbol, name] = await Promise.all([
        token.balanceOf(address, opt),
        active ? p.getDenormalizedWeight(a, opt) : Promise.resolve(0),
        token.decimals(opt),
        token.symbol(opt).catch(() => fallback?.symbol ?? "TOKEN"),
        token.name(opt).catch(() => fallback?.name ?? "Unknown token"),
      ]);
      const item = {
        address: a,
        balance: balance.toString(),
        denorm: denorm.toString(),
        decimals,
        symbol,
        name,
      };
      if (wallet) {
        const [bal, allowance] = await Promise.all([
          token.balanceOf(wallet, opt),
          token.allowance(wallet, address, opt),
        ]);
        item.walletBalance = bal.toString();
        item.allowance = allowance.toString();
      }
      return item;
    };
    const tokens = await Promise.all(addresses.map((a) => readToken(a)));
    const rebalanceVersion = await p
      .REBALANCE_VERSION(opt)
      .then(Number)
      .catch(() => 0);
    const liquidityAddresses =
      rebalanceVersion >= 2 ? await p.getLiquidityTokens(opt) : addresses;
    const liquidityTokens = await Promise.all(
      liquidityAddresses.map(
        (a) =>
          tokens.find((t) => lower(t.address) === lower(a)) ??
          readToken(a, false)
      )
    );
    const liquidityIdentity =
      rebalanceVersion >= 2 ? await p.liquidityIdentity(opt) : null;
    const tokenPolicy = rebalanceVersion >= 2 ? await p.tokenPolicy(opt) : null;

    const [
      name,
      symbol,
      supply,
      curator,
      creator,
      controller,
      duration,
      feeBps,
      swapFee,
      maxFee,
      epoch,
      escrow,
    ] = await Promise.all([
      p.name(opt),
      p.symbol(opt),
      p.totalSupply(opt),
      p.curator(opt),
      p.creator(opt),
      p.getController(opt),
      p.orderDuration(opt),
      p.curatorFeeBps(opt),
      p.getSwapFee(opt),
      p.MAX_FEE(opt),
      p.minEpoch(opt),
      p.feeEscrow(opt),
    ]);
    // Older deployed factories/pools remain readable; they have no solver-order toggle.
    const solverOrdersEnabled = await p
      .solverOrdersEnabled(opt)
      .catch(() => null);
    const rebalanceState = await p.rebalance(opt).catch(() => null);
    const rebalance =
      rebalanceState && !rebalanceState.id.eq(0)
        ? {
            id: rebalanceState.id.toString(),
            revision: rebalanceState.revision.toString(),
            kind:
              rebalanceVersion >= 2 ? Number(await p.rebalanceKind(opt)) : 0,
            reference:
              rebalanceVersion >= 2
                ? (await p.rebalanceReference(opt)).map(String)
                : null,
            sellToken: rebalanceState.sellToken,
            buyToken: rebalanceState.buyToken,
            deadline: rebalanceState.deadline,
            targets: (await p.rebalanceTargets(opt)).map((value) =>
              value.toString()
            ),
          }
        : null;
    const feeContract = new ethers.Contract(escrow, ESCROW_ABI, this.provider);
    await Promise.all(
      tokens.map(async (t) => {
        t.curatorClaimable = (
          await feeContract.claimable(curator, t.address, opt)
        ).toString();
      })
    );
    if (strict) {
      if (
        !finalized ||
        tokens.length < 2 ||
        tokens.length > 8 ||
        duration !== 180
      )
        throw Error("Pool is incomplete or has unsupported settings");
      let total = 0n;
      for (const t of tokens) {
        const weight = BigInt(t.denorm);
        if (weight < 10n ** 18n || weight > 50n * 10n ** 18n)
          throw Error("Pool token weight is outside the supported limits");
        total += weight;
      }
      if (total > 50n * 10n ** 18n)
        throw Error("Pool total weight exceeds the limit");
    }
    return {
      address,
      name,
      symbol,
      finalized,
      tokens,
      liquidityTokens,
      liquidityIdentity,
      rebalanceVersion,
      tokenPolicy,
      supply: supply.toString(),
      curator,
      creator,
      controller,
      duration,
      feeBps,
      swapFee: swapFee.toString(),
      solverOrdersEnabled,
      rebalance,
      maxFee: maxFee.toString(),
      epoch: epoch.toString(),
      escrow,
      block: block.number,
      blockHash: block.hash,
      timestamp: block.timestamp,
      walletShares: wallet ? (await p.balanceOf(wallet, opt)).toString() : "0",
    };
  }
  async verify(order, address) {
    await this.pool(address).verify(order);
  }
  async confirmed(txHash) {
    const receipt = await this.provider.getTransactionReceipt(txHash);
    if (!receipt || receipt.status !== 1) return false;
    const head = await this.provider.getBlockNumber();
    if (head - receipt.blockNumber + 1 < this.config.confirmations)
      return false;
    const block = await this.provider.getBlock(receipt.blockNumber);
    return block.hash === receipt.blockHash;
  }
}
