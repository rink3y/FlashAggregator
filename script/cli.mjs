#!/usr/bin/env node
// npm run deploy <chain> | prune <chain> | verify <chain>     (see README, "Deploy")
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const forge = path.join(root, "node_modules/@foundry-rs/forge/bin.mjs");
const WALLET_FLAGS = ["--private-key", "--ledger", "--trezor", "--account", "--keystore", "--unlocked", "--mnemonic", "--aws", "--gcp"];

function fail(message) {
  console.error(message);
  process.exit(1);
}

function chains() {
  return readdirSync(path.join(root, "config"))
    .filter((f) => f.endsWith(".json"))
    .map((f) => f.slice(0, -5))
    .sort();
}

// .env, without overriding what the shell already set.
function loadEnv() {
  const file = path.join(root, ".env");
  if (!existsSync(file)) return;
  for (const line of readFileSync(file, "utf8").split(/\r?\n/)) {
    const m = line.match(/^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/);
    if (!m) continue;
    let value = m[2];
    if (/^(".*"|'.*')$/.test(value)) value = value.slice(1, -1);
    if (process.env[m[1]] === undefined) process.env[m[1]] = value;
  }
}

function run(args, env) {
  const result = spawnSync(process.execPath, [forge, ...args], { cwd: root, stdio: "inherit", env });
  return result.status ?? 1;
}

const [command, ...rest] = process.argv.slice(2);
let dry = false;
let chain;
const extra = [];
for (const arg of rest) {
  if (arg === "--dry") dry = true;
  else if (!chain && !arg.startsWith("-")) chain = arg;
  else extra.push(arg);
}

if (!["deploy", "prune", "verify"].includes(command)) fail("usage: npm run deploy|prune|verify <chain>");
if (!chain) fail(`Which chain? npm run ${command} <chain>\nChains in config/: ${chains().join(", ")}`);
const configPath = path.join("config", `${chain}.json`);
if (!existsSync(path.join(root, configPath))) {
  fail(`There is no ${configPath}.\nChains in config/: ${chains().join(", ")}`);
}

loadEnv();
const config = JSON.parse(readFileSync(path.join(root, configPath), "utf8"));
const named = (field) => (config[field] ? process.env[config[field]] : undefined);

let rpc = named("rpc");
const rpcFlag = extra.findIndex((a) => a === "--rpc-url" || a === "--fork-url" || a === "-f");
if (rpcFlag !== -1) rpc = extra.splice(rpcFlag, 2)[1];
if (!rpc) {
  fail(
    config.rpc
      ? `${config.rpc} is not set. Put it in .env:\n  ${config.rpc}=https://...`
      : `${configPath} has no "rpc". Add "rpc": "<NAME_OF_A_VARIABLE_IN_.env>", or pass --rpc-url after --.`
  );
}

const explorerKey = named("explorerKey");
const env = { ...process.env };
if (explorerKey) env.ETHERSCAN_API_KEY = explorerKey;

if (command === "verify") {
  const recordPath = path.join(root, "deployed", `${chain}.json`);
  if (!existsSync(recordPath)) fail(`Nothing is deployed on ${chain} yet: there is no deployed/${chain}.json.`);
  if (!explorerKey) fail(`${config.explorerKey || "The explorer key"} is not set. Put it in .env and name it in "explorerKey".`);
  if (!config.chainId) fail(`${configPath} has no "chainId", which the explorer needs.`);
  const record = JSON.parse(readFileSync(recordPath, "utf8"));
  const targets = [[record.aggregator, "src/FlashAggregator.sol:FlashAggregator", "FlashAggregator"]];
  for (const [label, address] of Object.entries(record.adapters || {})) {
    const kind = config.adapters?.[label]?.contract;
    if (!kind) console.log(`skipping ${label}: it is no longer in ${configPath}`);
    else targets.push([address, `src/adapters/${kind}.sol:${kind}`, label]);
  }
  let failed = 0;
  for (const [address, contract, label] of targets) {
    console.log(`\nverifying ${label} at ${address}`);
    const args = ["verify-contract", address, contract, "--chain", String(config.chainId), "--rpc-url", rpc];
    failed += run([...args, "--guess-constructor-args", "--watch", ...extra], env) === 0 ? 0 : 1;
  }
  if (failed) fail(`\n${failed} of ${targets.length} could not be verified. Run it again later.`);
  console.log(`\nall ${targets.length} verified`);
  process.exit(0);
}

const hasKey = Boolean(named("key"));
const hasWallet = extra.some((a) => WALLET_FLAGS.includes(a));
if (!hasKey && !hasWallet) {
  if (!dry) {
    fail(
      `No key to sign with. Put ${config.key || "a key"} in .env` +
        (config.key ? "" : ` and name it in "key" in ${configPath}`) +
        `, or pass a wallet after -- (for example: npm run ${command} ${chain} -- --ledger).`
    );
  }
  if (!extra.includes("--sender")) {
    fail(`A dry run needs to know who would send. Put ${config.key || "the key"} in .env, or add: -- --sender <YOUR_ADDRESS>`);
  }
}

const args = ["script", "script/Deploy.s.sol", "--rpc-url", rpc];
if (command === "prune") args.push("--sig", "prune()");
if (dry) {
  console.log(`DRY RUN of ${command} on ${chain}: nothing is sent.\n`);
} else {
  args.push("--broadcast");
  if (command === "deploy") {
    if (explorerKey) args.push("--verify");
    else console.log(`Not verifying: ${config.explorerKey || "no explorer key"} is not set.\n`);
  }
}
env.FOUNDRY_PROFILE = "deploy";
env.CONFIG = configPath;
process.exit(run([...args, ...extra], env));
