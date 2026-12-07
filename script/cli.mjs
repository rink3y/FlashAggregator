#!/usr/bin/env node
// npm run deploy <chain> | prune <chain> | verify <chain>     (see README, "Deploy")
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const forgeWrapper = path.join(root, "node_modules/@foundry-rs/forge/bin.mjs");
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

// The forge binary itself. The npm wrapper around it exits 0 even when forge fails.
function forgeBinary() {
  const arch = process.arch === "x64" ? "amd64" : process.arch;
  const name = process.platform === "win32" ? "forge.exe" : "forge";
  const file = path.join(root, "node_modules/@foundry-rs", `forge-${process.platform}-${arch}`, "bin", name);
  return existsSync(file) ? file : undefined;
}

function run(args, env) {
  const binary = forgeBinary();
  const result = binary
    ? spawnSync(binary, args, { cwd: root, stdio: "inherit", env })
    : spawnSync(process.execPath, [forgeWrapper, ...args], { cwd: root, stdio: "inherit", env });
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

// "rpc" is the URL itself, or the name of a variable in .env that holds it.
const rpcIsUrl = /^(https?|wss?):\/\//.test(config.rpc || "");
let rpc = rpcIsUrl ? config.rpc : named("rpc");
const rpcFlag = extra.findIndex((a) => a === "--rpc-url" || a === "--fork-url" || a === "-f");
if (rpcFlag !== -1) rpc = extra.splice(rpcFlag, 2)[1];
if (!rpc) {
  fail(
    config.rpc
      ? `${config.rpc} is not set. Put it in .env:\n  ${config.rpc}=https://...`
      : `${configPath} has no "rpc". Add "rpc": "https://...", or pass --rpc-url after --.`
  );
}

const explorerKey = named("explorerKey");
const blockscout = config.blockscout;
const env = { ...process.env };
if (explorerKey) env.ETHERSCAN_API_KEY = explorerKey;
const recordPath = path.join(root, "deployed", `${chain}.json`);

// Every contract in deployed/<chain>.json, as [address, path:Name, label].
function recorded() {
  if (!existsSync(recordPath)) return [];
  const record = JSON.parse(readFileSync(recordPath, "utf8"));
  const targets = [[record.aggregator, "src/FlashAggregator.sol:FlashAggregator", "FlashAggregator"]];
  for (const [label, address] of Object.entries(record.adapters || {})) {
    const kind = config.adapters?.[label]?.contract;
    if (kind) targets.push([address, `src/adapters/${kind}.sol:${kind}`, label]);
  }
  return targets;
}

// Submits `targets` to one explorer. Returns how many it could not verify.
function verifyOn(explorer, targets) {
  const where = [];
  const verifyEnv = { ...env };
  if (explorer === "Blockscout") {
    where.push("--verifier", "blockscout", "--verifier-url", blockscout);
    // Blockscout needs no key. It never gets the Etherscan one.
    delete verifyEnv.ETHERSCAN_API_KEY;
    if (process.env.BLOCKSCOUT_API_KEY) verifyEnv.VERIFIER_API_KEY = process.env.BLOCKSCOUT_API_KEY;
  }
  let failed = 0;
  for (const [address, contract, label] of targets) {
    console.log(`\nverifying ${label} at ${address} on ${explorer}`);
    const args = ["verify-contract", address, contract, "--chain", String(config.chainId), "--rpc-url", rpc];
    const how = ["--compilation-profile", "default", "--guess-constructor-args", "--watch"];
    failed += run([...args, ...where, ...how, ...extra], verifyEnv) === 0 ? 0 : 1;
  }
  return failed;
}

if (command === "verify") {
  if (!existsSync(recordPath)) fail(`Nothing is deployed on ${chain} yet: there is no deployed/${chain}.json.`);
  if (!explorerKey && !blockscout) {
    fail(`Nowhere to verify. Put ${config.explorerKey || "an explorer key"} in .env, or add "blockscout": "<URL>" to ${configPath}.`);
  }
  if (!config.chainId) fail(`${configPath} has no "chainId", which the explorer needs.`);
  const targets = recorded();
  let failed = 0;
  let tried = 0;
  if (explorerKey) {
    failed += verifyOn("Etherscan", targets);
    tried += targets.length;
  } else {
    console.log(`Skipping Etherscan: ${config.explorerKey || "no explorer key"} is not set.`);
  }
  if (blockscout) {
    failed += verifyOn("Blockscout", targets);
    tried += targets.length;
  }
  if (failed) fail(`\n${failed} of ${tried} could not be verified. Run it again later.`);
  console.log(`\nall ${tried} verified`);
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
    else console.log(`Not verifying on Etherscan: ${config.explorerKey || "no explorer key"} is not set.\n`);
  }
}
const before = new Set(recorded().map((t) => t[0]));
let status = run([...args, ...extra], { ...env, FOUNDRY_PROFILE: "deploy", CONFIG: configPath });

// What this run deployed also goes to Blockscout, where the chain has one.
if (status === 0 && command === "deploy" && !dry && blockscout) {
  const fresh = recorded().filter((t) => !before.has(t[0]));
  if (fresh.length && verifyOn("Blockscout", fresh)) {
    console.log(`\nBlockscout did not take everything. Run: npm run verify ${chain}`);
    status = 1;
  }
}
process.exit(status);
