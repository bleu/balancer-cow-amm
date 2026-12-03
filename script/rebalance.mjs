import { ethers } from "ethers";
import { POOL_ABI, TOKEN_ABI, initialPriceRatio } from "../demo/lib/shared.mjs";
import { signRebalanceOrder } from "./local/curated-order.mjs";

// Raw amounts and denormalized weights use integer units. Addition prices are
// human buy tokens per sell token and are converted using both token decimals.
const [command, poolAddress, ...args] = process.argv.slice(2);
if (
  ![
    "status",
    "policy",
    "reweight",
    "add",
    "remove",
    "sign",
    "finalize",
    "cancel",
  ].includes(command) ||
  !ethers.utils.isAddress(poolAddress)
) {
  throw Error(
    "Usage: node script/rebalance.mjs status|policy|reweight|add|remove|sign|finalize|cancel <pool> [arguments]; see docs/token-membership-rebalance-design.md"
  );
}
if (!process.env.RPC_URL) throw Error("RPC_URL is required");
const provider = new ethers.providers.JsonRpcProvider(process.env.RPC_URL);
if (command !== "status" && !process.env.PRIVATE_KEY)
  throw Error("PRIVATE_KEY is required");
const signer =
  command === "status"
    ? provider
    : new ethers.Wallet(process.env.PRIVATE_KEY, provider);
const pool = new ethers.Contract(
  poolAddress,
  [...POOL_ABI, "function SOLUTION_SETTLER() view returns(address)"],
  signer
);
if (Number(await pool.REBALANCE_VERSION()) !== 2)
  throw Error(
    "This command requires a reference-price membership pool (version 2)"
  );
if (command === "status") {
  const proposal = await pool.rebalance();
  const active = await pool.getCurrentTokens();
  const pending = !proposal.id.isZero();
  const kind = Number(await pool.rebalanceKind());
  let execution = null;
  if (pending) {
    const sell = new ethers.Contract(proposal.sellToken, TOKEN_ABI, provider);
    const buy = new ethers.Contract(proposal.buyToken, TOKEN_ABI, provider);
    const [sellFloor, buyFloor] = await pool.rebalanceTargets();
    const sellBalance = await sell.balanceOf(poolAddress);
    const buyBalance = await buy.balanceOf(poolAddress);
    const amount = sellBalance.sub(sellFloor);
    const priceFloor = await pool.rebalanceQuote(amount);
    const deficit = buyBalance.lt(buyFloor)
      ? buyFloor.sub(buyBalance)
      : ethers.constants.Zero;
    execution = {
      sellAmount: String(amount),
      minimumBuyAmount: String(priceFloor.gt(deficit) ? priceFloor : deficit),
      outgoingBalance: String(sellBalance),
      incomingBalance: String(buyBalance),
      incomingTargetMet: buyBalance.gte(buyFloor),
      outgoingTargetMet: sellBalance.gte(sellFloor),
      removalCompletionBlockedByOutgoingBalance:
        kind === 2 && !sellBalance.isZero(),
    };
  }
  console.log(
    JSON.stringify(
      {
        version: 2,
        policy: await pool.tokenPolicy(),
        configuration: String(await pool.configuration()),
        kind,
        activeTokens: active,
        liquidityTokens: await pool.getLiquidityTokens(),
        liquidityIdentity: await pool.liquidityIdentity(),
        proposal: Object.fromEntries(
          [
            "id",
            "revision",
            "sellToken",
            "buyToken",
            "sellTarget",
            "buyTarget",
            "supply",
            "sellWeight",
            "buyWeight",
            "deadline",
          ].map((k) => [k, String(proposal[k])])
        ),
        reference: (await pool.rebalanceReference()).map(String),
        execution,
      },
      null,
      2
    )
  );
} else if (command === "sign") {
  if (args.length !== 3)
    throw Error(
      "sign requires <sellAmountRaw> <buyAmountRaw> <validToUnixSeconds>"
    );
  const proposal = await pool.rebalance();
  const order = {
    sellToken: proposal.sellToken,
    buyToken: proposal.buyToken,
    receiver: ethers.constants.AddressZero,
    sellAmount: args[0],
    buyAmount: args[1],
    validTo: Number(args[2]),
    feeAmount: "0",
    kind: ethers.utils.id("sell"),
    sellTokenBalance: ethers.utils.id("erc20"),
    buyTokenBalance: ethers.utils.id("erc20"),
  };
  const { chainId } = await provider.getNetwork();
  console.log(
    JSON.stringify(
      await signRebalanceOrder(
        order,
        pool,
        signer,
        chainId,
        await pool.SOLUTION_SETTLER(),
        await pool.minEpoch()
      ),
      null,
      2
    )
  );
} else {
  let tx;
  if (command === "policy") {
    if (args.length !== 1)
      throw Error(
        "policy requires <immutablePolicyAddressOrZero> before finalization"
      );
    tx = await pool.setTokenPolicy(args[0]);
  } else if (["reweight", "add", "remove"].includes(command)) {
    const required = command === "add" ? 5 : command === "remove" ? 3 : 4;
    if (args.length !== required)
      throw Error(
        command === "add"
          ? "add requires <sellToken> <newToken> <sellWeightRawAfter> <initialBuyTokensPerSellToken> <deadline>"
          : command === "remove"
          ? "remove requires <sellToken> <buyToken> <deadline>"
          : "reweight requires <sellToken> <buyToken> <sellWeightRawAfter> <deadline>"
      );
    let numerator = 0n,
      denominator = 0n;
    if (command === "add") {
      const sell = new ethers.Contract(args[0], TOKEN_ABI, provider);
      const buy = new ethers.Contract(args[1], TOKEN_ABI, provider);
      const [sd, bd] = await Promise.all([sell.decimals(), buy.decimals()]);
      [numerator, denominator] = initialPriceRatio(args[3], sd, bd);
    }
    tx = await pool.proposeRebalance([
      command === "add" ? 1 : command === "remove" ? 2 : 0,
      args[0],
      args[1],
      command === "remove" ? 0 : args[2],
      numerator,
      denominator,
      Number(args.at(-1)),
    ]);
  } else {
    if (args.length) throw Error("finalize/cancel take only the pool address");
    tx = await pool[
      command === "finalize" ? "endRebalance" : "cancelRebalance"
    ]();
  }
  console.log(tx.hash);
  const receipt = await tx.wait();
  if (receipt.status !== 1) throw Error("Rebalance transaction reverted");
}
