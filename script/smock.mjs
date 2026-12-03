import { writeFile } from "node:fs/promises";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import smock from "@defi-wonderland/smock-foundry/dist/utils.js";

// Only these three base mocks are tracked and consumed by the unit tests.
// The upstream CLI also mocks every imported abstract contract; its constructor
// synthesis cannot handle the rebalance extension. Select the tracked contracts
// before rendering, using the pinned generator's existing templates/helpers.
process.chdir(fileURLToPath(new URL("..", import.meta.url)));
const root = ".";
const names = new Set(["BFactory", "BPool", "BToken"]);
const remappings = await smock.getRemappings(root);
const testImport = smock.getTestImport(remappings);
const template = smock.getContractTemplate();
const units = await smock.getSourceUnits(
  root,
  ["src/contracts"],
  [],
  remappings
);
const generated = [];
for (const unit of units) {
  for (const contract of unit.vContracts) {
    if (!names.has(contract.name)) continue;
    let importsContent = "",
      content = "";
    for (const directive of unit.vImportDirectives)
      importsContent += await smock.renderNodeMock(directive);
    const sharedState =
      contract.name === "BPool"
        ? units
            .flatMap((source) => source.vContracts)
            .find((item) => item.name === "BPoolState")
        : null;
    const nodes = [
      ...(sharedState?.vStateVariables ?? []),
      ...contract.children,
    ];
    for (const node of nodes) {
      if (smock.smockableNode(node))
        content += await smock.renderNodeMock(node);
    }
    const output = path.join(root, "test/smock", `Mock${contract.name}.sol`);
    await writeFile(
      output,
      template({
        content,
        importsContent,
        contractName: contract.name,
        sourceContractRelativePath: path.relative(
          path.dirname(output),
          path.resolve(root, unit.absolutePath)
        ),
        exportedSymbols: Array.from(contract.vScope.exportedSymbols.keys()),
        license: unit.license,
        testImport,
      })
    );
    generated.push(output);
  }
}
if (generated.length !== names.size)
  throw Error("Expected all three tracked base mocks");
execFileSync("forge", ["fmt", ...generated], { cwd: root, stdio: "inherit" });
await smock.compileSolidityFilesFoundry(root, "test/smock", remappings);
console.log("Regenerated and compiled the three tracked base mocks.");
