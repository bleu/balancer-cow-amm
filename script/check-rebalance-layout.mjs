import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import solc from "solc";

// Request compiler inputs only: storage checking needs no bytecode generation
// and does not change Foundry's cached build settings/artifacts.
const poolSource = "src/contracts/BCoWPool.sol";
const moduleSource = "src/contracts/BCoWRebalanceModule.sol";
const input = (source, name) =>
  JSON.parse(
    execFileSync("forge", ["inspect", `${source}:${name}`, "standardJson"], {
      encoding: "utf8",
    })
  );
const poolInput = input(poolSource, "BCoWPool");
const moduleInput = input(moduleSource, "BCoWRebalanceModule");
assert.ok(
  solc.version().startsWith("0.8.25+"),
  "Storage check must use the pool's solc version"
);
poolInput.sources = { ...poolInput.sources, ...moduleInput.sources };
poolInput.settings.outputSelection = {
  [poolSource]: { BCoWPool: ["storageLayout"] },
  [moduleSource]: { BCoWRebalanceModule: ["storageLayout"] },
};
const output = JSON.parse(solc.compile(JSON.stringify(poolInput)));
assert.deepEqual(
  (output.errors ?? []).filter((e) => e.severity === "error"),
  []
);
const pool = output.contracts[poolSource].BCoWPool.storageLayout;
const module = output.contracts[moduleSource].BCoWRebalanceModule.storageLayout;
function shape(layout, id) {
  const t = layout.types[id];
  return {
    label: t.label,
    encoding: t.encoding,
    bytes: t.numberOfBytes,
    key: t.key && shape(layout, t.key),
    value: t.value && shape(layout, t.value),
    base: t.base && shape(layout, t.base),
    members: t.members?.map((m) => ({
      label: m.label,
      slot: m.slot,
      offset: m.offset,
      type: shape(layout, m.type),
    })),
  };
}
const fields = (layout) =>
  layout.storage.map((f) => ({
    label: f.label,
    slot: f.slot,
    offset: f.offset,
    type: shape(layout, f.type),
  }));
assert.deepEqual(
  fields(pool).slice(0, module.storage.length),
  fields(module),
  "Pool and delegate module storage layouts differ"
);
console.log(
  `Verified identical pool/module storage prefix: ${module.storage.length} fields, including nested structs and mappings.`
);
