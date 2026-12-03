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
  const source = ["RebalanceToken"].includes(name)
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
const module = await deploy("BCoWRebalanceModule", []);
const factory = await deploy("BCoWFactory", [
  settlement.address,
  trampoline.address,
  creatorAddress,
  module.address,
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
  pool.proposeRebalance([
    0,
    eth.address,
    usdc.address,
    ethers.utils.parseEther("2"),
    0,
    0,
    timestamp + 180,
  ])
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

async function settlePair(sellToken, buyToken, sellAmount, buyAmount) {
  const block = await provider.getBlock("latest");
  const raw = {
    ...rawOrder,
    sellToken: sellToken.address,
    buyToken: buyToken.address,
    sellAmount,
    buyAmount,
    validTo: block.timestamp + 120,
  };
  const authorized = await signRebalanceOrder(
    raw,
    pool,
    creator,
    chainId,
    settlement.address
  );
  const counterOrder = {
    ...authorized.order,
    sellToken: buyToken.address,
    buyToken: sellToken.address,
    sellAmount: buyAmount,
    buyAmount: sellAmount,
    appData: ethers.constants.HashZero,
  };
  const signature = await trader._signTypedData(
    {
      name: "Gnosis Protocol",
      version: "v2",
      chainId,
      verifyingContract: settlement.address,
    },
    orderTypes,
    {
      ...counterOrder,
      kind: "sell",
      sellTokenBalance: "erc20",
      buyTokenBalance: "erc20",
    }
  );
  await sent(buyToken.mint(traderAddress, buyAmount));
  await sent(
    buyToken.connect(trader).approve(await settlement.vaultRelayer(), buyAmount)
  );
  await sent(
    settlement.settle(
      [sellToken.address, buyToken.address],
      [buyAmount, sellAmount],
      [
        trade(authorized.order, 0, 1, 0x40, authorized.signature),
        trade(counterOrder, 1, 0, 0, signature),
      ],
      [[authorized.pre], [], []]
    )
  );
}
const sol = await deploy("RebalanceToken", [18]);
await provider.send("evm_increaseTime", [86401]);
await provider.send("evm_mine", []);
let block = await provider.getBlock("latest");
await sent(
  pool.proposeRebalance([
    1,
    eth.address,
    sol.address,
    ethers.utils.parseEther("1"),
    20,
    1,
    block.timestamp + 180,
  ])
);
assert.equal(await pool.isBound(sol.address), false);
await settlePair(
  eth,
  sol,
  ethers.utils.parseEther("0.18"),
  ethers.utils.parseEther("3.6")
);
assert.equal(await pool.isBound(sol.address), false);
const oldIdentity = await pool.liquidityIdentity();
await sent(
  pool.exitPoolWithIdentity(
    ethers.utils.parseEther("9"),
    [0, 0, 0],
    oldIdentity
  )
);
assert.equal(
  String(await sol.balanceOf(creatorAddress)),
  ethers.utils.parseEther("0.36").toString()
);
await assert.rejects(
  pool.callStatic.exitPoolWithIdentity(1, [0, 0, 0], oldIdentity)
);
await sent(pool.connect(finalizer).endRebalance());
assert.equal(await pool.isBound(sol.address), true);
assert.equal(
  String(await sol.balanceOf(pool.address)),
  ethers.utils.parseEther("3.24").toString()
);
await provider.send("evm_increaseTime", [86401]);
await provider.send("evm_mine", []);
block = await provider.getBlock("latest");
await sent(
  pool.proposeRebalance([
    2,
    sol.address,
    eth.address,
    0,
    0,
    0,
    block.timestamp + 180,
  ])
);
await settlePair(
  sol,
  eth,
  ethers.utils.parseEther("3.24"),
  ethers.utils.parseEther("0.162")
);
await sent(pool.connect(finalizer).endRebalance());
assert.equal(await pool.isBound(sol.address), false);
assert.equal(
  String(await sol.allowance(pool.address, await settlement.vaultRelayer())),
  "0"
);
assert.equal(
  String(await eth.balanceOf(pool.address)),
  ethers.utils.parseEther("0.324").toString()
);
assert.equal(String(await usdc.balanceOf(pool.address)), "2592000000");
assert.equal(
  String(await pool.totalSupply()),
  ethers.utils.parseEther("81").toString()
);
assert.equal(
  String(await pool.getDenormalizedWeight(eth.address)),
  ethers.utils.parseEther("2").toString()
);
console.log(
  "Production addition/removal, pending incoming-token withdrawals, identity checks and approval revocation passed."
);
