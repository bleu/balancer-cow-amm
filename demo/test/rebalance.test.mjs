import { test } from "node:test";
import assert from "node:assert/strict";
import { ethers } from "ethers";
import {
  signCuratedOrder,
  signRebalanceOrder,
  orderTuple,
  hashOrder,
} from "../../script/local/curated-order.mjs";
import { POOL_ABI } from "../lib/shared.mjs";

const signer = new ethers.Wallet("0x" + "11".repeat(32));
const address = "0x0000000000000000000000000000000000000022";
const settlement = "0x0000000000000000000000000000000000000033";
const sellToken = "0x0000000000000000000000000000000000000044";
const buyToken = "0x0000000000000000000000000000000000000055";
const order = {
  sellToken,
  buyToken,
  receiver: ethers.constants.AddressZero,
  sellAmount: "600000000000000000",
  buyAmount: "1200000000",
  validTo: 10000,
  feeAmount: 0,
  kind: ethers.utils.id("sell"),
  sellTokenBalance: ethers.utils.id("erc20"),
  buyTokenBalance: ethers.utils.id("erc20"),
};
const domain = {
  name: "Bleu CoW AMM",
  version: "1",
  chainId: 1,
  verifyingContract: address,
};

test("Ordinary signatures bind the current configuration and reject a different revision", async () => {
  const pool = {
    address,
    hooksTrampoline: async () => address,
    configuration: async () => ethers.BigNumber.from(4),
  };
  const result = await signCuratedOrder(order, pool, signer, 1, settlement, 7);
  const [, , signature] = ethers.utils.defaultAbiCoder.decode(
    [orderTuple, "uint256", "bytes"],
    "0x" + result.signature.slice(42)
  );
  const types = {
    CuratedOrder: [
      { name: "orderHash", type: "bytes32" },
      { name: "epoch", type: "uint256" },
      { name: "configuration", type: "uint256" },
    ],
  };
  const message = { orderHash: result.orderHash, epoch: 7, configuration: 4 };
  assert.equal(
    ethers.utils.verifyTypedData(domain, types, message, signature),
    signer.address
  );
  assert.notEqual(
    ethers.utils.verifyTypedData(
      domain,
      types,
      { ...message, configuration: 5 },
      signature
    ),
    signer.address
  );
});

test("Rebalance signing binds h0, proposal, liquidity revision and canonical on-chain appData", async () => {
  const document = JSON.stringify({
    version: "1.6.0",
    appCode: "Bleu CoW AMM",
    metadata: {
      hooks: {
        pre: [{ target: address, callData: "0x1234", gasLimit: "1000000" }],
        post: [{ target: address, callData: "0x5678", gasLimit: "200000" }],
      },
    },
  });
  let observed;
  const pool = {
    address,
    configuration: async () => ethers.BigNumber.from(4),
    hooksTrampoline: async () => address,
    rebalance: async () => ({
      id: ethers.BigNumber.from(2),
      revision: ethers.BigNumber.from(3),
    }),
    rebalanceAppData: async (...args) => {
      observed = args;
      return ethers.utils.hexlify(ethers.utils.toUtf8Bytes(document));
    },
  };
  const result = await signRebalanceOrder(
    order,
    pool,
    signer,
    1,
    settlement,
    7
  );
  const h0 = hashOrder(
    { ...order, partiallyFillable: false, appData: ethers.constants.HashZero },
    1,
    settlement
  );
  const types = {
    RebalanceOrder: [
      ["h0", "bytes32"],
      ["proposalId", "uint256"],
      ["revision", "uint256"],
      ["epoch", "uint256"],
      ["configuration", "uint256"],
    ].map(([name, type]) => ({ name, type })),
  };
  const message = {
    h0,
    proposalId: 2,
    revision: 3,
    epoch: 7,
    configuration: 4,
  };
  assert.equal(
    ethers.utils.verifyTypedData(domain, types, message, observed[4]),
    signer.address
  );
  assert.notEqual(
    ethers.utils.verifyTypedData(
      domain,
      types,
      { ...message, revision: 4 },
      observed[4]
    ),
    signer.address
  );
  assert.equal(result.fullAppData, document);
  assert.equal(
    result.order.appData,
    ethers.utils.keccak256(ethers.utils.toUtf8Bytes(document))
  );
  assert.equal(result.orderHash, hashOrder(result.order, 1, settlement));
  assert.equal(observed[0].appData, ethers.constants.HashZero);
  // Exercise ABI parsing used by both ethers operator tooling and the frontend.
  const abi = new ethers.utils.Interface(POOL_ABI);
  assert.ok(abi.encodeFunctionData("endRebalance", []));
});
