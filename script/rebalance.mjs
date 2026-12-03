import { ethers } from "ethers";
import { POOL_ABI } from "../demo/lib/shared.mjs";
import { signRebalanceOrder } from "./local/curated-order.mjs";

// Amount arguments are raw token units; weights use Balancer's 18-decimal units.
// No transaction is sent for status or sign. Configure the policy before finalize.
const [command, poolAddress, ...args] = process.argv.slice(2);
if (
  !["status", "policy", "propose", "sign", "finalize", "cancel"].includes(
    command
  ) ||
  !ethers.utils.isAddress(poolAddress)
) {
  throw Error(
    "Usage: node script/rebalance.mjs status|policy|propose|sign|finalize|cancel <pool> [arguments]; see docs/pairwise-weight-rebalance.md"
  );
}
if (!process.env.RPC_URL) throw Error("RPC_URL is required");
const provider = new ethers.providers.JsonRpcProvider(process.env.RPC_URL);
const readOnly = command === "status";
if (!readOnly && !process.env.PRIVATE_KEY)
  throw Error("PRIVATE_KEY is required");
const signer = readOnly
  ? provider
  : new ethers.Wallet(process.env.PRIVATE_KEY, provider);
const pool = new ethers.Contract(
  poolAddress,
  [...POOL_ABI, "function SOLUTION_SETTLER() view returns(address)"],
  signer
);
if (command === "status") {
  const proposal = await pool.rebalance();
  console.log(
    JSON.stringify(
      {
        policy: await pool.rebalancePolicy(),
        configuration: String(await pool.configuration()),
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
          ].map((key) => [key, String(proposal[key])])
        ),
        currentTargets: (await pool.rebalanceTargets()).map(String),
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
  const signed = await signRebalanceOrder(
    order,
    pool,
    signer,
    chainId,
    await pool.SOLUTION_SETTLER(),
    await pool.minEpoch()
  );
  console.log(JSON.stringify(signed, null, 2));
} else {
  let tx;
  if (command === "policy") {
    if (args.length !== 1)
      throw Error(
        "policy requires <reviewedPolicyAddress> before pool finalization"
      );
    tx = await pool.setRebalancePolicy(args[0]);
  } else if (command === "propose") {
    if (args.length !== 6)
      throw Error(
        "propose requires <sellToken> <buyToken> <sellTargetRaw> <buyTargetRaw> <sellWeightRaw> <deadlineUnixSeconds>"
      );
    tx = await pool.proposeRebalance(
      args[0],
      args[1],
      [args[2], args[3]],
      args[4],
      Number(args[5])
    );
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
