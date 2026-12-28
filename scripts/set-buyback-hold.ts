/**
 * set-buyback-hold.ts
 *
 * Set how long BuybackPool keeps a sold-back card before it returns to the packs
 * (setHoldDuration), and how many cards must stay in each tier for a card to be held
 * (setDefaultTierMinimums). Per-pack minimums are set in the admin UI.
 *
 * Caller must hold PACK_OPERATOR_ROLE in the PermissionManager.
 *
 * Usage
 * -----
 * # Turn the hold on: 5 minutes, at least 20 cards left in Base and Common:
 * TIER_MINIMUMS=20,20,0,0,0,0 HOLD_SECONDS=300 \
 *   npx hardhat run scripts/set-buyback-hold.ts --network base
 *
 * # Turn the hold off. Cards already held can go back at once:
 * HOLD_SECONDS=0 npx hardhat run scripts/set-buyback-hold.ts --network base
 *
 * Environment variables (at least one of the first two)
 * ---------------------
 * HOLD_SECONDS         hold time in seconds (0 to 86400; 0 = off)
 * TIER_MINIMUMS        six comma-separated counts: Base, Common, Uncommon, Rare, Ultra Rare,
 *                      Grail. 0 still keeps one card in the tier.
 * BUYBACK_POOL_PROXY   (optional) override BuybackPool proxy; falls back to deployments/<network>.json
 */

import { network } from "hardhat";
import { getAddress, keccak256, toHex } from "viem";
import { createInterface } from "node:readline/promises";
import { readDeployments, saveDeployment } from "./lib/deployments.js";

const MAX_HOLD_SECONDS = 86_400;
const MAX_UINT16 = 65_535;
const TIERS = ["Base", "Common", "Uncommon", "Rare", "Ultra Rare", "Grail"];
const PACK_OPERATOR_ROLE = keccak256(toHex("PACK_OPERATOR_ROLE"));

type Minimums = readonly [number, number, number, number, number, number];

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

function parseCount(raw: string, max: number, label: string): number {
  if (!/^\d+$/.test(raw.trim()) || Number(raw) > max)
    fail(`${label} must be a whole number from 0 to ${max}. Got: "${raw}"`);
  return Number(raw);
}

const describe = (m: readonly number[]) =>
  m.map((n, i) => `${TIERS[i]} ${n}`).join(", ");

// ─── Parse input ──────────────────────────────────────────────────────────────

const { HOLD_SECONDS, TIER_MINIMUMS } = process.env;
if (HOLD_SECONDS === undefined && TIER_MINIMUMS === undefined)
  fail(
    "Set HOLD_SECONDS, TIER_MINIMUMS or both.\n" +
      "Example: TIER_MINIMUMS=20,20,0,0,0,0 HOLD_SECONDS=300",
  );

const newHold =
  HOLD_SECONDS === undefined
    ? undefined
    : parseCount(HOLD_SECONDS, MAX_HOLD_SECONDS, "HOLD_SECONDS");

let newMinimums: Minimums | undefined;
if (TIER_MINIMUMS !== undefined) {
  const parts = TIER_MINIMUMS.split(",");
  if (parts.length !== TIERS.length)
    fail(`TIER_MINIMUMS needs ${TIERS.length} values: ${TIERS.join(", ")}`);
  const [a, b, c, d, e, f] = parts.map((p, i) =>
    parseCount(p, MAX_UINT16, `TIER_MINIMUMS (${TIERS[i]})`),
  );
  newMinimums = [a, b, c, d, e, f];
}

// ─── Connect and check ────────────────────────────────────────────────────────

const connection = await network.create();
const { viem } = connection;
const publicClient = await viem.getPublicClient();
const [callerClient] = await viem.getWalletClients();
const caller = callerClient.account.address;
const isLive = connection.networkConfig.type === "http";
const networkName = connection.networkName;

const deployments = await readDeployments(networkName);
const entry = (deployments["BuybackPool"] ?? {}) as Record<string, unknown>;
const proxy = process.env.BUYBACK_POOL_PROXY ?? entry.proxy;
if (typeof proxy !== "string")
  fail(
    `BuybackPool proxy not found in deployments/${networkName}.json. Set BUYBACK_POOL_PROXY.`,
  );
const pool = await viem.getContractAt("BuybackPool", getAddress(proxy));

let currentHold: number;
try {
  currentHold = await pool.read.getHoldDuration();
} catch (error) {
  console.error(error instanceof Error ? error.message : error);
  fail(
    `Could not read the hold time from ${pool.address}. Is the pool upgraded to the version with holds?`,
  );
}
const currentMinimums = await pool.read.getDefaultTierMinimums();

const pm = await viem.getContractAt(
  "PermissionManager",
  await pool.read.getPermissionManager(),
);
if (!(await pm.read.hasProtocolRole([PACK_OPERATOR_ROLE, caller])))
  fail(`${caller} does not have PACK_OPERATOR_ROLE.`);

console.log("\n=== Buyback hold ===");
console.log(`Network:   ${networkName}`);
console.log(`Caller:    ${caller}`);
console.log(`Pool:      ${pool.address}`);
console.log(
  `Hold:      ${currentHold}s${newHold === undefined ? " (unchanged)" : ` -> ${newHold}s${newHold === 0 ? " (off)" : ""}`}`,
);
console.log(`Minimums:  ${describe(currentMinimums)}`);
if (newMinimums) console.log(`        -> ${describe(newMinimums)}`);
console.log("====================\n");

if (isLive) {
  const rl = createInterface({ input: process.stdin, output: process.stdout });
  const answer = await rl.question("Proceed? (yes/no): ");
  rl.close();
  if (answer.toLowerCase() !== "yes") {
    console.log("Cancelled.");
    process.exit(0);
  }
}

// ─── Write ────────────────────────────────────────────────────────────────────

async function confirm(label: string, hash: `0x${string}`) {
  const receipt = await publicClient.waitForTransactionReceipt({
    hash,
    confirmations: isLive ? 2 : 1,
  });
  if (receipt.status !== "success") fail(`${label} reverted. Hash: ${hash}`);
  console.log(`${label}: ${hash} (block ${receipt.blockNumber})`);
}

// Minimums first, so a hold never runs without them.
if (newMinimums)
  await confirm(
    "setDefaultTierMinimums",
    await pool.write.setDefaultTierMinimums([newMinimums]),
  );
if (newHold !== undefined)
  await confirm("setHoldDuration", await pool.write.setHoldDuration([newHold]));

// ─── Verify and record ────────────────────────────────────────────────────────

const hold = await pool.read.getHoldDuration();
const minimums = await pool.read.getDefaultTierMinimums();
if (newHold !== undefined && hold !== newHold)
  fail(`Verification failed: hold is ${hold}s, expected ${newHold}s.`);
if (newMinimums && minimums.join() !== newMinimums.join())
  fail(`Verification failed: minimums are ${describe(minimums)}.`);
console.log(`\nVerified. Hold ${hold}s, minimums: ${describe(minimums)}`);

if (isLive) {
  await saveDeployment(networkName, "BuybackPool", {
    ...entry,
    holdDuration: hold,
    defaultTierMinimums: [...minimums],
    holdUpdatedAt: new Date().toISOString(),
  });
  console.log(`Recorded in deployments/${networkName}.json`);
}
