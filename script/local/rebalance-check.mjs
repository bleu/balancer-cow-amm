import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { ethers } from "ethers";
import { orderTypes, signRebalanceOrder } from "./curated-order.mjs";

// An isolated local chain only. Exercises production pool deployment, JS signing,
// actual settlement and permissionless completion in a separate transaction.
const provider = new ethers.providers.JsonRpcProvider(
  process.env.REBALANCE_TEST_RPC ?? "http://127.0.0.1:18546"
);
const { chainId } = await provider.getNetwork();
if (chainId !== 31339)
  throw Error("Run against an isolated Anvil chain with chain-id 31339");
const creator = provider.getSigner(0),
  trader = provider.getSigner(1),
  finalizer = provider.getSigner(2);
const creatorAddress = await creator.getAddress(),
  traderAddress = await trader.getAddress();
async function artifact(name) {
  const source = ["RebalanceToken", "RebalanceFeed"].includes(name)
    ? "PairwiseRebalance.t"
    : name;
  return JSON.parse(
    await readFile(
      new URL(`../../out/${source}.sol/${name}.json`, import.meta.url)
    )
  );
}
async function deploy(name, args = []) {
  const a = await artifact(name);
  const contract = await new ethers.ContractFactory(
    a.abi,
    a.bytecode.object,
    creator
  ).deploy(...args);
  await contract.deployed();
  return contract;
}
async function sent(promise) {
  return (await promise).wait();
}
const auth = await deploy("GPv2AllowListAuthentication");
await sent(auth.initializeManager(creatorAddress));
await sent(auth.addSolver(creatorAddress));
const settlement = await deploy("GPv2Settlement", [
  auth.address,
  ethers.constants.AddressZero,
]);
const trampoline = await deploy("HooksTrampoline", [settlement.address]);
const factory = await deploy("BCoWFactory", [
  settlement.address,
  trampoline.address,
  creatorAddress,
]);
const receipt = await sent(
  factory["newBPool(string,string,address,uint32,uint16)"](
    "Rebalance check",
    "BPT",
    creatorAddress,
    180,
    100
  )
);
const poolAddress = receipt.events.find(
  (event) => event.event === "LOG_NEW_POOL"
).args.bPool;
const poolArtifact = await artifact("BCoWPool");
const pool = new ethers.Contract(poolAddress, poolArtifact.abi, creator);
assert.ok(
  ethers.utils.arrayify(await provider.getCode(poolAddress)).length <= 24576
);
const eth = await deploy("RebalanceToken", [18]),
  usdc = await deploy("RebalanceToken", [6]);
const ethFeed = await deploy("RebalanceFeed", ["200000000000"]),
  usdcFeed = await deploy("RebalanceFeed", ["100000000"]);
const policy = await deploy("ChainlinkRebalancePolicy", [
  [eth.address, usdc.address],
  [ethFeed.address, usdcFeed.address],
  [3600, 3600],
]);
await sent(pool.setRebalancePolicy(policy.address));
await sent(eth.mint(creatorAddress, ethers.utils.parseEther("1")));
await sent(usdc.mint(creatorAddress, 2000e6));
await sent(eth.approve(pool.address, ethers.constants.MaxUint256));
await sent(usdc.approve(pool.address, ethers.constants.MaxUint256));
await sent(
  pool.bind(
    eth.address,
    ethers.utils.parseEther("1"),
    ethers.utils.parseEther("5")
  )
);
await sent(pool.bind(usdc.address, 2000e6, ethers.utils.parseEther("5")));
await sent(pool.finalize());
const { timestamp } = await provider.getBlock("latest");
await sent(
  pool.proposeRebalance(
    eth.address,
    usdc.address,
    [ethers.utils.parseEther("0.4"), 3200e6],
    ethers.utils.parseEther("2"),
    timestamp + 180
  )
);
const rawOrder = {
  sellToken: eth.address,
  buyToken: usdc.address,
  receiver: ethers.constants.AddressZero,
  sellAmount: ethers.utils.parseEther("0.6"),
  buyAmount: ethers.BigNumber.from(1200e6),
  validTo: timestamp + 120,
  feeAmount: 0,
  kind: ethers.utils.id("sell"),
  sellTokenBalance: ethers.utils.id("erc20"),
  buyTokenBalance: ethers.utils.id("erc20"),
};
const signed = await signRebalanceOrder(
  rawOrder,
  pool,
  creator,
  chainId,
  settlement.address
);
const counter = {
  ...signed.order,
  sellToken: usdc.address,
  buyToken: eth.address,
  sellAmount: rawOrder.buyAmount,
  buyAmount: rawOrder.sellAmount,
  appData: ethers.constants.HashZero,
};
const counterSig = await trader._signTypedData(
  {
    name: "Gnosis Protocol",
    version: "v2",
    chainId,
    verifyingContract: settlement.address,
  },
  orderTypes,
  {
    ...counter,
    kind: "sell",
    sellTokenBalance: "erc20",
    buyTokenBalance: "erc20",
  }
);
await sent(usdc.mint(traderAddress, 1200e6));
await sent(
  usdc.connect(trader).approve(await settlement.vaultRelayer(), 1200e6)
);
const trade = (order, sellTokenIndex, buyTokenIndex, flags, signature) => ({
  sellTokenIndex,
  buyTokenIndex,
  receiver: order.receiver,
  sellAmount: order.sellAmount,
  buyAmount: order.buyAmount,
  validTo: order.validTo,
  appData: order.appData,
  feeAmount: 0,
  flags,
  executedAmount: order.sellAmount,
  signature,
});
// Deliberately omit the post-hook; no transaction can interleave within settle.
await sent(
  settlement.settle(
    [eth.address, usdc.address],
    [1200e6, rawOrder.sellAmount],
    [
      trade(signed.order, 0, 1, 0x40, signed.signature),
      trade(counter, 1, 0, 0, counterSig),
    ],
    [[signed.pre], [], []]
  )
);
assert.ok((await pool.rebalance()).id.gt(0));
assert.equal(
  String(await eth.balanceOf(pool.address)),
  ethers.utils.parseEther("0.4").toString()
);
assert.equal(String(await usdc.balanceOf(pool.address)), "3200000000");
assert.equal(
  String(await pool.getDenormalizedWeight(eth.address)),
  ethers.utils.parseEther("5").toString()
);
await sent(pool.connect(finalizer).endRebalance());
assert.ok((await pool.rebalance()).id.isZero());
assert.equal(
  String(await pool.getDenormalizedWeight(eth.address)),
  ethers.utils.parseEther("2").toString()
);
assert.equal(
  String(await pool.getDenormalizedWeight(usdc.address)),
  ethers.utils.parseEther("8").toString()
);
assert.equal(
  String(await pool.totalSupply()),
  ethers.utils.parseEther("100").toString()
);
await sent(pool.exitPool(ethers.utils.parseEther("10"), [0, 0]));
assert.equal(
  String(await eth.balanceOf(pool.address)),
  ethers.utils.parseEther("0.36").toString()
);
assert.equal(String(await usdc.balanceOf(pool.address)), "2880000000");
console.log(
  "Production deployment, JS rebalance signing, omitted post-hook recovery and BPT accounting passed."
);
