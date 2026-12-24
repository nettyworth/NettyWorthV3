/**
 * propose-safe-upgrade-buyback-hold.ts
 *
 * Upgrades BuybackPool to the version with the buyback hold and the tier overwrite fix
 * (WOR-3783). UPGRADER_ROLE is held by the Safe multisig, so the upgrade cannot be sent
 * directly. This script:
 *   1. deploys a new BuybackPool implementation (any funded EOA; it holds no authority),
 *   2. writes a Safe Transaction Builder batch with the upgradeToAndCall,
 *   3. on a fork, runs the batch as the Safe and sells back real cards on it.
 *
 * The hold is off after the upgrade. Turn it on with scripts/set-buyback-hold.ts.
 *
 * Usage
 * -----
 * # Rehearse on a Base fork (nothing is broadcast):
 * npx hardhat run scripts/upgrade/propose-safe-upgrade-buyback-hold.ts --network forkBase
 *
 * # Mainnet: deploys the implementation from BASE_PRIVATE_KEY and writes the Safe JSON.
 * # It does NOT upgrade anything. Import the JSON in app.safe.global > Transaction Builder.
 * npx hardhat run scripts/upgrade/propose-safe-upgrade-buyback-hold.ts --network base
 *
 * Optional env vars:
 *   UPGRADE_OUT   output path for the Safe JSON
 */

import { network } from "hardhat";
import {
  encodeAbiParameters,
  encodeFunctionData,
  getAddress,
  keccak256,
  parseEther,
  toHex,
  zeroAddress,
} from "viem";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const SAFE = getAddress("0xfe78E8aa8f4B9f616e05a94604aB86A7B192f456");
const MULTICALL3 = getAddress("0xcA11bde05977b3631167028862bE2a173976CA11");
const ERC1967_IMPL_SLOT =
  "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc" as const;
const POOL_SLOT =
  0xcde91e075f2798ca63d14356a360b0f16575d21d6ecd1d5809e671a133dd7f00n;
/** Slots of BuybackPoolStorage before this upgrade, and the ones it appends. */
const OLD_SLOTS = 13n;
const NEW_SLOTS = 6n;
const MACHINE_SLOT =
  0xf65d8338bde3e030621995e09419bd24a6a0ace7a2660416b0681f35fe771000n;
const PACK_TOKEN_TIER_OFFSET = 17n;

const HOLD = 300;
const MINIMUMS = [20, 20, 0, 0, 0, 0] as const;

const here = dirname(fileURLToPath(import.meta.url));
const connection = await network.create();
const { viem } = connection;
const publicClient = await viem.getPublicClient();
const chainId = await publicClient.getChainId();
const isFork = connection.networkConfig.type === "edr-simulated";

// Fork runs read prod addresses; the fork network has no JSON of its own.
const deployments = JSON.parse(
  await readFile(join(here, "../../deployments/base.json"), "utf8"),
);
const poolProxy = getAddress(deployments.BuybackPool.proxy);

async function slot(address: `0x${string}`, index: bigint) {
  return (
    (await publicClient.getStorageAt({ address, slot: toHex(index) })) ?? "0x0"
  );
}

async function implementation() {
  const value = await slot(poolProxy, BigInt(ERC1967_IMPL_SLOT));
  return getAddress(`0x${value.slice(26)}`);
}

const oldImpl = await implementation();
if (
  oldImpl.toLowerCase() !==
  String(deployments.BuybackPool.implementation).toLowerCase()
)
  console.warn(
    `WARN live impl ${oldImpl} differs from deployments/base.json. Using live.`,
  );
console.log(`Chain ${chainId} (${isFork ? "fork" : "LIVE"})`);
console.log(`Pool proxy ${poolProxy}  impl ${oldImpl}`);

console.log("\n[1/3] Deploying the new implementation...");
const newImpl = await viem.deployContract("BuybackPool");
console.log(`  ${newImpl.address}`);
const upgradeData = encodeFunctionData({
  abi: newImpl.abi,
  functionName: "upgradeToAndCall",
  args: [newImpl.address, "0x"],
});

console.log("\n[2/3] Writing the Safe Transaction Builder batch...");
// A rehearsal's implementation exists only on the fork, so its file must not be mistaken
// for the one to sign.
const outPath =
  process.env.UPGRADE_OUT ??
  join(
    here,
    "../ops/safe",
    `upgrade-buyback-pool-hold-${isFork ? "FORK-DO-NOT-SIGN" : "base"}.json`,
  );
await mkdir(dirname(outPath), { recursive: true });
await writeFile(
  outPath,
  JSON.stringify(
    {
      version: "1.0",
      chainId: "8453",
      createdAt: Date.now(),
      meta: {
        name: "Upgrade BuybackPool (WOR-3783, buyback hold and tier fix)",
        description: `pool ${poolProxy}: ${oldImpl} -> ${newImpl.address}. The hold stays off until setHoldDuration.`,
        txBuilderVersion: "1.16.5",
        createdFromSafeAddress: SAFE,
        createdFromOwnerAddress: "",
      },
      transactions: [
        {
          to: poolProxy,
          value: "0",
          data: upgradeData,
          contractMethod: null,
          contractInputsValues: null,
        },
      ],
    },
    null,
    2,
  ) + "\n",
);
console.log(`  ${outPath}`);

if (!isFork) {
  console.log("\n[3/3] Live run: nothing upgraded. Next:");
  console.log("  1. Verify the implementation on Basescan.");
  console.log(
    "  2. Import the JSON in app.safe.global > Transaction Builder, simulate, sign (2 of 3).",
  );
  process.exit(0);
}

// ─── Fork rehearsal ───────────────────────────────────────────────────────────

console.log("\n[3/3] Fork rehearsal");
const testClient = await viem.getTestClient();
const [deployer] = await viem.getWalletClients();
const pool = await viem.getContractAt("BuybackPool", poolProxy);
const nft = await viem.getContractAt(
  "AssetNFT",
  getAddress(deployments.AssetNFT.proxy),
);

let failed = false;
function check(label: string, ok: boolean) {
  console.log(`  ${ok ? "PASS" : "FAIL"}  ${label}`);
  if (!ok) failed = true;
}

async function sendAs(
  from: `0x${string}`,
  to: `0x${string}`,
  data: `0x${string}`,
) {
  await testClient.impersonateAccount({ address: from });
  await testClient.setBalance({ address: from, value: parseEther("1") });
  const hash = await deployer.sendTransaction({ account: from, to, data });
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${hash} reverted`);
  return receipt;
}

const slots = (from: bigint, count: bigint) =>
  Promise.all(
    Array.from({ length: Number(count) }, (_, i) =>
      slot(poolProxy, POOL_SLOT + from + BigInt(i)),
    ),
  );

/** The tiers a machine remembers for a card, readable even while a user holds the card. */
async function rememberedTiers(machine: `0x${string}`, tokenId: bigint) {
  const pm = await viem.getContractAt("PackMachine", machine);
  const mask = await pm.read.getTokenEligibility([tokenId]);
  const uints = [{ type: "uint256" }, { type: "uint256" }] as const;
  const outer = keccak256(
    encodeAbiParameters(uints, [
      tokenId,
      MACHINE_SLOT + PACK_TOKEN_TIER_OFFSET,
    ]),
  );
  const tiers: Record<string, number> = {};
  for (let p = 0n; p < 256n; p++) {
    if (((mask >> p) & 1n) === 0n) continue;
    const at = keccak256(encodeAbiParameters(uints, [p, BigInt(outer)]));
    tiers[p.toString()] = Number(await slot(machine, BigInt(at)));
  }
  return tiers;
}

// Cards users hold that can be sold back.
const supply = await nft.read.totalSupply();
const ids = Array.from({ length: Number(supply) }, (_, i) => BigInt(i + 1));
const infos = await publicClient.multicall({
  multicallAddress: MULTICALL3,
  contracts: ids.map((id) => ({
    address: poolProxy,
    abi: pool.abi,
    functionName: "getTokenInfo" as const,
    args: [id] as const,
  })),
});
const active = ids.flatMap((id, i) => {
  const r = infos[i];
  return r.status === "success" && r.result[2]
    ? [{ id, tier: r.result[0], machine: r.result[1] }]
    : [];
});
const owners = await publicClient.multicall({
  multicallAddress: MULTICALL3,
  contracts: active.map((c) => ({
    address: nft.address,
    abi: nft.abi,
    functionName: "ownerOf" as const,
    args: [c.id] as const,
  })),
});

type Card = (typeof active)[number] & { owner: `0x${string}` };
const candidates: Card[] = [];
for (const [i, c] of active.entries()) {
  const r = owners[i];
  if (r.status !== "success") continue;
  const owner = r.result;
  if (owner === zeroAddress || owner.toLowerCase() === c.machine.toLowerCase())
    continue;
  candidates.push({ ...c, owner });
}
console.log(`  ${candidates.length} cards could be sold back now`);

async function sell(card: Card) {
  await sendAs(
    card.owner,
    nft.address,
    encodeFunctionData({
      abi: nft.abi,
      functionName: "approve",
      args: [poolProxy, card.id],
    }),
  );
  return sendAs(
    card.owner,
    poolProxy,
    encodeFunctionData({
      abi: pool.abi,
      functionName: "buyback",
      args: [card.id],
    }),
  );
}

// A card the live contract damages: Base in one pack, won at a higher tier in another.
let sample: Card | undefined;
let tiersBefore: Record<string, number> = {};
for (const card of candidates) {
  if (card.tier === 0) continue;
  const tiers = await rememberedTiers(card.machine, card.id);
  if (!Object.values(tiers).includes(0)) continue;
  // The seller must be able to sell on the live contract too.
  const snapshot = await testClient.snapshot();
  try {
    const receipt = await sell(card);
    const after = await rememberedTiers(card.machine, card.id);
    if (JSON.stringify(after) === JSON.stringify(tiers)) continue;
    sample = card;
    tiersBefore = tiers;
    console.log(
      `  Live contract, card #${card.id} (won at tier ${card.tier}): tiers ${JSON.stringify(tiers)} -> ${JSON.stringify(after)}, gas ${receipt.gasUsed}`,
    );
    break;
  } catch (error) {
    console.log(
      `  Card #${card.id} cannot be sold: ${error instanceof Error ? error.message.split("\n")[0] : error}`,
    );
  } finally {
    await testClient.revert({ id: snapshot });
  }
}
if (!sample) throw new Error("No card on this fork shows the tier overwrite");

const storageBefore = await slots(0n, OLD_SLOTS);
const infosBefore = JSON.stringify(infos, (_, v) =>
  typeof v === "bigint" ? v.toString() : v,
);
check(
  "appended slots are empty before the upgrade",
  (await slots(OLD_SLOTS, NEW_SLOTS)).every((v) => BigInt(v) === 0n),
);

await sendAs(SAFE, poolProxy, upgradeData);
check(
  "implementation swapped",
  (await implementation()) === getAddress(newImpl.address),
);
check(
  "settings and totals kept (13 raw slots)",
  (await slots(0n, OLD_SLOTS)).join() === storageBefore.join(),
);
const infosAfter = await publicClient.multicall({
  multicallAddress: MULTICALL3,
  contracts: ids.map((id) => ({
    address: poolProxy,
    abi: pool.abi,
    functionName: "getTokenInfo" as const,
    args: [id] as const,
  })),
});
check(
  `token records kept (${ids.length})`,
  JSON.stringify(infosAfter, (_, v) =>
    typeof v === "bigint" ? v.toString() : v,
  ) === infosBefore,
);
check("hold is off", (await pool.read.getHoldDuration()) === 0);

const tiersKept = async (card: Card, before: Record<string, number>) =>
  JSON.stringify(await rememberedTiers(card.machine, card.id)) ===
  JSON.stringify(before);
const ownerOf = async (id: bigint) => getAddress(await nft.read.ownerOf([id]));

// Hold off: straight back, tiers intact.
{
  const snapshot = await testClient.snapshot();
  const receipt = await sell(sample);
  check(
    "hold off: card is back in the machine",
    (await ownerOf(sample.id)) === getAddress(sample.machine),
  );
  check("hold off: tiers unchanged", await tiersKept(sample, tiersBefore));
  console.log(`        gas, hold off: ${receipt.gasUsed}`);
  await testClient.revert({ id: snapshot });
}

// The Safe also holds PACK_OPERATOR_ROLE.
await sendAs(
  SAFE,
  poolProxy,
  encodeFunctionData({
    abi: pool.abi,
    functionName: "setDefaultTierMinimums",
    args: [MINIMUMS],
  }),
);
await sendAs(
  SAFE,
  poolProxy,
  encodeFunctionData({
    abi: pool.abi,
    functionName: "setHoldDuration",
    args: [HOLD],
  }),
);

// Skipped: a minimum no tier can meet.
{
  const snapshot = await testClient.snapshot();
  await sendAs(
    SAFE,
    poolProxy,
    encodeFunctionData({
      abi: pool.abi,
      functionName: "setDefaultTierMinimums",
      args: [[65535, 65535, 65535, 65535, 65535, 65535]],
    }),
  );
  const receipt = await sell(sample);
  check(
    "tier short: card is back in the machine, tiers unchanged",
    (await ownerOf(sample.id)) === getAddress(sample.machine) &&
      (await tiersKept(sample, tiersBefore)),
  );
  console.log(`        gas, hold skipped: ${receipt.gasUsed}`);
  await testClient.revert({ id: snapshot });
}

// Held with the launch settings, then released.
{
  let held: Card | undefined;
  for (const card of [sample, ...candidates]) {
    const snapshot = await testClient.snapshot();
    const tiers = await rememberedTiers(card.machine, card.id);
    let receipt;
    try {
      receipt = await sell(card);
    } catch {
      await testClient.revert({ id: snapshot });
      continue; // not sellable on the live contract either
    }
    const [isHeld, releaseAt] = await pool.read.getHold([card.id]);
    if (!isHeld) {
      await testClient.revert({ id: snapshot });
      continue;
    }
    held = card;
    console.log(`  Card #${card.id} is held, tiers ${JSON.stringify(tiers)}`);
    console.log(`        gas, held: ${receipt.gasUsed}`);
    const { timestamp } = await publicClient.getBlock({
      blockNumber: receipt.blockNumber,
    });
    check("hold ends 5 minutes after the sale", releaseAt === timestamp + 300n);
    check(
      "card is in the pool and in no pack",
      (await ownerOf(card.id)) === poolProxy,
    );

    const release = encodeFunctionData({
      abi: pool.abi,
      functionName: "releaseHeld",
      args: [[card.id]],
    });
    await testClient.setNextBlockTimestamp({ timestamp: releaseAt - 1n });
    await sendAs(card.owner, poolProxy, release);
    check("4:59: still held", (await ownerOf(card.id)) === poolProxy);
    await testClient.setNextBlockTimestamp({ timestamp: releaseAt });
    const released = await sendAs(card.owner, poolProxy, release);
    check(
      "5:00: back in the machine",
      (await ownerOf(card.id)) === getAddress(card.machine),
    );
    check("tiers unchanged after the hold", await tiersKept(card, tiers));
    console.log(`        gas, release: ${released.gasUsed}`);
    break;
  }
  check("a real card was held with the launch settings", held !== undefined);
}

if (failed) {
  console.error("\nFork rehearsal FAILED. Do not sign the Safe batch.");
  process.exit(1);
}
console.log("\nFork rehearsal passed.");
process.exit(0);
