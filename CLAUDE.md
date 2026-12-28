# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

NettyWorth Smart Contracts V3 — Solidity contracts for asset tokenization, built on Hardhat 3 (beta) with OpenZeppelin upgradeable contracts. Targets Ethereum mainnet and Base L2 (OP-stack).

## Build & Test Commands

```bash
pnpm compile                        # Compile contracts (also runs contract-sizer)
pnpm test                           # Run TypeScript integration tests (node:test + viem)
npx hardhat test solidity           # Run Foundry-style Solidity tests (.t.sol files)
npx hardhat test                    # Run both TypeScript and Solidity tests
npx hardhat run scripts/<script>.ts --network <network>  # Deploy via TypeScript script
```

### Linting & Formatting

```bash
pnpm lint                                          # solhint on all contracts
npx prettier --write 'contracts/**/*.sol'          # format Solidity files
```

Config: `.solhint.json` (extends `solhint:recommended`), `.prettierrc.json` (plugin: `prettier-plugin-solidity`, parser: `slang`, printWidth: 80, tabWidth: 4).

## Architecture

- **Solidity 0.8.28**, optimizer enabled (200 runs), `viaIR: true`
- **Hardhat 3 beta** — uses `defineConfig`, `configVariable()`, `edr-simulated` network types
- **OpenZeppelin v5.6.1** — both `@openzeppelin/contracts` and `@openzeppelin/contracts-upgradeable` are installed; all new contracts should use the upgradeable variants with UUPS proxy pattern
- **ERC721A Upgradeable v4** (`erc721a-upgradeable`) — use for NFT contracts; gas-efficient batch minting
- **Chainlink VRF v2.5** (`@chainlink/contracts` v1.1.0) — verifiable on-chain randomness for PackMachine; uses `IVRFCoordinatorV2Plus` + `VRFV2PlusClient`
- **EIP-1167 minimal clones** (`Clones.clone()`) — used for PackMachine instances; each clone has its own ERC-7201 namespaced storage; this is an exception to the UUPS-only rule
- **Uniswap Permit2** — gasless USDC transfers via canonical deployment at `0x000000000022D473030F116dDEE9F6B43aC78BA3`; interface defined locally at `contracts/interfaces/ISignatureTransfer.sol`
- **viem** (not ethers.js) for all TypeScript contract interactions
- **ESM project** (`"type": "module"` in package.json)

## Contract Standards

All V3 contracts must implement these patterns consistently:

- **Upgradeability**: inherit `UUPSUpgradeable` (EIP-1822) — logic upgrades without changing proxy address; upgrade authorized by `UPGRADER_ROLE` (or `DEFAULT_ADMIN_ROLE` on PermissionManager itself). Exception: `PackMachine` uses EIP-1167 minimal clones instead of UUPS — it is not upgradeable by design.
- **Access control**: use `PermissionManager` + `PermissionConsumer` — do NOT use per-contract `AccessControl` or `Ownable`; see _Access Control Architecture_ below. Exceptions: `AssetLendingPool` uses `Ownable2StepUpgradeable` (single admin) and interacts with `PermissionManager` only via an external `STATE_MANAGER_ROLE` grant; `P2PTradeEscrow` uses `Ownable2StepUpgradeable` with no `PermissionManager` tie at all.
- **Reentrancy protection**: apply `nonReentrant` (from `ReentrancyGuard`, non-upgradeable variant) on state-changing functions that move assets or funds
- **Initializer pattern**: replace `constructor()` with `initialize()` protected by `initializer`; constructor contains only `_disableInitializers()`
- **Namespaced storage (ERC-7201)**: all mutable state in a `@custom:storage-location erc7201:nettyworth.storage.<ContractName>` struct with a deterministic slot — prevents collision across upgrades
- **OpenZeppelin version**: `@openzeppelin/contracts-upgradeable` v5.x (currently v5.6.1)

## Access Control Architecture

The protocol uses a hub-and-spoke permission model:

1. **PermissionManager** (hub) — single UUPS-upgradeable contract holding all role grants. Inherits `AccessControlEnumerableUpgradeable`. Upgrade auth: `DEFAULT_ADMIN_ROLE`.
2. **PermissionConsumer** (spoke base) — abstract contract storing a reference to the manager. Provides `onlyProtocolRole(bytes32)` modifier that calls `permissionManager.hasProtocolRole(role, _msgSender())`.
3. **AssetNFT** (spoke) — inherits `PermissionConsumer`; overrides `_msgSender()` for ERC-2771 meta-tx sender resolution.
4. **PackMachineFactory** (spoke) — UUPS-upgradeable; inherits `PermissionConsumer`; gates `createPackMachine` and admin setters.
5. **PackVRFRouter** (spoke) — UUPS-upgradeable; inherits `PermissionConsumer`; gates `requestRandomWords` and admin setters.
6. **PackMachine** (clone spoke) — EIP-1167 clone; does not store the manager address itself; delegates role checks to the factory via `IPackMachineFactory.hasProtocolRole(role, caller)`.
7. **BuybackPool** (spoke) — UUPS-upgradeable singleton; inherits `PermissionConsumer`; gates admin functions (`setDefaultBuybackBps`, `registerPackMachine`, etc.) with `PACK_OPERATOR_ROLE`; gates emergency operations with `DEFAULT_ADMIN_ROLE`; token registration authorized via internal `registeredPackMachines` mapping (not a role).
8. **AssetLendingPool** (independent admin) — UUPS-upgradeable singleton; uses `Ownable2StepUpgradeable` (single admin), **NOT** `PermissionConsumer` — the one protocol contract outside the hub-and-spoke model. Its only tie to PermissionManager is external: the deployed pool address must be granted `STATE_MANAGER_ROLE` so it can call `assetNFT.batchSetAssetState()` to move collateral between `Held` and `Loaned`.
9. **FeeController** (spoke) — UUPS-upgradeable singleton; inherits `PermissionConsumer`; all config setters gated by `DEFAULT_ADMIN_ROLE`; upgrade gated by `UPGRADER_ROLE`. Manages two independent fee types (collectible sale fee, redemption/shipment fee) with independent enable flags.
10. **NettyWorthMarketplace** (spoke) — UUPS-upgradeable singleton; inherits `PermissionConsumer`; **not** ERC-2771 (`_msgSender() == msg.sender`). `MARKETPLACE_ROLE` gates force-close/cancel auction operations and is the role the marketplace contract itself must hold so `AssetLendingPool.settleLoanRepaymentOnSale` authorizes its calls. Config setters gated by `DEFAULT_ADMIN_ROLE`; pause by `PAUSER_ROLE`; upgrade by `UPGRADER_ROLE`.
11. **P2PTradeEscrow** (independent admin) — UUPS-upgradeable singleton; uses `Ownable2StepUpgradeable` (single owner), **NOT** `PermissionConsumer` and no `Roles.sol` roles. Fully standalone — no `PermissionManager` tie (treats `AssetNFT` as a generic ERC721). Owner gates `pause`/`unpause`, `setTokenAllowed` and UUPS upgrades; trade actions gated by initiator/counterparty identity (`msg.sender`), not roles.
12. **PackRegistry** (spoke) — UUPS-upgradeable singleton; inherits `PermissionConsumer`; single source of truth for all pack definitions (`Pack[]`) across every PackMachine clone, keyed by `(machine, packId)`; pack-config setters (`addPack`, `setPackPrice`, `setPackTierWeights`, `setPackBuybackAllocation`, `setPackActive`, `setPackStartTime`, `stopPack`) gated by `PACK_OPERATOR_ROLE`; bootstrap `registerMachine` gated by `onlyFactory` (msg.sender == stored factory address); wiring setter `setFactory` gated by `DEFAULT_ADMIN_ROLE`; upgrade gated by `UPGRADER_ROLE`. Clones read a `PackTypes.Pack memory` snapshot from this registry at the top of every `openPack`/`openPackWithPermit2`/`fulfillRandomness` call — machine-wide custody config (`buybackPool`, `authorizedDepositors`, `retentionThresholdBps`) stays on the clone.
13. **PackTierRegistry** (spoke) — UUPS-upgradeable singleton; inherits `PermissionConsumer`; stores per-`(machine, tokenId, packId)` tier assignments for all PackMachine clones (mirrors the `PackRegistry` pattern but keyed by token, not pack). Write functions (`setTier`, `deleteTier`, `deleteAllTiers`) gated by `onlyRegisteredMachine` modifier — requires `IPackMachineFactory(factory).isPackMachine(msg.sender)` — so only real clones can write their own tier data. `getTier(machine, tokenId, packId)` is public-read. Wired bidirectionally: `factory.setPackTierRegistry(address)` (gated `DEFAULT_ADMIN_ROLE`) + `packTierRegistry.setFactory(address)` (gated `DEFAULT_ADMIN_ROLE`); deployed and wired by `deploy-pack-machine.ts`. Clones access it via `IPackMachineFactory(factory).packTierRegistry()`. ERC-7201 storage slot: `erc7201:nettyworth.storage.PackTierRegistry`.

When writing new consumer contracts:

- Inherit `PermissionConsumer`
- Call `__PermissionConsumer_init(permissionManagerAddress)` in `initialize()`
- Gate functions with `onlyProtocolRole(Roles.SOME_ROLE)`
- Role constants live in `contracts/lib/Roles.sol`
- If the contract uses ERC-2771, override `_msgSender()` to use the forwarder-aware version

## Key Patterns

- **Blacklist**: address-level transfer blocking in ERC-7201 storage, checked in `_beforeTokenTransfers`, managed via `BLACKLIST_ROLE`
- **Transfer Validator**: pluggable external `ITransferValidator.validateTransfer()` hook; reverts block the transfer, silent return allows it; set by `DEFAULT_ADMIN_ROLE`
- **Meta-transactions (ERC-2771)**: trusted forwarder is immutable per implementation — changing it requires a UUPS upgrade; `_msgSender()` / `_msgData()` resolved via `ERC2771ContextUpgradeable`
- **Royalties (ERC-2981)**: default + per-token overrides, managed by `DEFAULT_ADMIN_ROLE`
- **Batch size cap**: all batch operations capped at 50 elements to bound gas
- **Chainlink VRF v2.5 shared router**: single `PackVRFRouter` consumer dispatches randomness callbacks to the correct `PackMachine` clone — avoids Chainlink's per-subscription consumer address cap
- **EIP-1167 clones with ERC-7201 storage**: `PackMachine` is cloned, not proxied; each instance has its own namespaced storage slot; cannot be UUPS-upgraded after deployment
- **Permit2 gasless payments**: `openPackWithPermit2` pulls USDC via a pre-signed Permit2 authorization; canonical address is constant across all chains
- **EIP-712 play signatures**: `PACK_OPERATOR_ROLE` signs `OpenPack(address user, uint256 nonce)` off-chain; per-user nonces prevent replay; checked on every `openPack` / `openPackWithPermit2` call
- **Swap-and-pop prize pool**: random card selection in `fulfillRandomness` uses `index = word % poolLen`, swaps selected element with the last, then pops — O(1) removal without preserving order
- **Effective pool size**: `effectivePrizePoolSize` is decremented on VRF request (not fulfillment) to prevent over-committing cards; `resetEffectivePrizePoolSize()` is an admin escape hatch for stuck requests
- **Per-machine buyback rates**: `BuybackPool` stores a per-PackMachine buyback rate override in basis points via `packMachineBuybackBps` mapping (set by `PACK_OPERATOR_ROLE` via `setPackMachineBuybackBps`); a zero value falls through to the global `defaultBuybackBps` (default 80%); this allows different packages to have different rates (e.g. standard rips = 80%, premium rips = 90%)
- **Return to the packs after a buyback**: `BuybackPool` returns a sold-back NFT to its source PackMachine through `depositFromPool`. With `holdDuration` set (`setHoldDuration`, `PACK_OPERATOR_ROLE`, 0 = off, max 1 day) the card first waits in the pool, and `releaseHeld(tokenIds)` (open to anyone, works while paused, called every minute by the API) returns it; it skips a card that may not go back yet and reverts on any other failure, out of gas included, so a call that succeeds released every card it could. The hold is skipped, or ended early by `releaseHeld`, when a tier of any active pack the card belongs to would be left with fewer cards than its minimum (`setDefaultTierMinimums`, `setPackTierMinimums`; always at least 1). A clone only reveals a card's tier while it holds the card, so the check deposits the card, reads the tiers and reverts the deposit if the hold is allowed (`redepositUnlessHoldable`, self-call only). If the source machine is not a PackMachine, the NFT stays in the pool for `rescueNFT`
- **Tier 0 is Base, not "unset"**: PackMachine clones deployed before WOR-3783 overwrite a remembered Base tier with the tier passed to `depositFromPool`. Callers must pass tier 0 for a card that still has an eligibility mask; `BuybackPool` does. `AssetLendingPool.acquireDefaultedAsset` passes on the owner's tier, so pass 0 there too
- **Asset-collateralized lending**: `AssetLendingPool` accepts AssetNFT as collateral; max loan = `LTV × Σ(appraisal values)`; interest fixed upfront (`principal × aprBps × duration / (365d × BPS)`); bundle loans up to 50 NFTs with `tokenIdToActiveLoan` double-collateralization guard; includes atomic marketplace-financing path (`financeMarketplacePurchase`)
- **3-phase default lifecycle**: defaulted loans pass through Acquisition (owner recycles asset into a PackMachine via `depositFromPool`) → public Auction (anyone buys at outstanding value) → perpetual FixedListing; phase computed from timestamps in `getDefaultPhase`; default accounting debits `totalDeposited` at default and re-credits on recovery
- **Synthetix reward-per-share lender interest**: external lender capital earns a configurable share (`lenderShareBps`) of loan interest via `accInterestPerShare` accumulator + per-lender `lenderRewardDebt`; remainder accrues to protocol; lender withdraw and claim are intentionally unpaused so lenders can always exit. The lender portion is always divided by the **live** `totalLenderDeposits` (never the per-loan `lenderDepositsSnapshot`, which is informational only) — dividing by a snapshot while paying on live balances let a post-origination deposit drain the pool on 2026-10-08. `lenderWithdraw` is locked for `LENDER_WITHDRAW_LOCK` (1 day) after a lender's latest deposit so flash-loaned capital cannot capture a distribution and exit in one tx; claims are not locked. Base fork replay of the exploit: `RUN_FORK_TESTS=true npx hardhat test solidity --grep test_Fork_`
- **Split config/logic via abstract base**: `AssetLendingPoolConfig` owns the ERC-7201 storage struct + all admin config setters; `AssetLendingPool` inherits it and contains only business logic — keeps the storage layout in one auditable place
- **Two-fee FeeController with independent toggles**: `FeeController` exposes `getCollectibleFee(amount)` and `getRedemptionFee(baseValue)` (each returns `(fee, enabled)`); collectible sale fee defaults 5% (max 10%), redemption fee defaults 5% (max 100%); each has its own enable flag so one can be paused without affecting the other
- **Hybrid no-escrow marketplace auctions**: `NettyWorthMarketplace` uses off-chain EIP-712 `SignedAuction` + `SignedBid` messages; `commitBid` materialises on-chain `AuctionState` on first valid bid (enforces reserve price, min increment, last-minute time extension); funds pulled from winner only at `settleAuction` — no upfront escrow; three typehashes: `SignedListing`, `SignedAuction`, `SignedBid`
- **Loan-aware atomic sale settlement**: on marketplace sale, if the token is collateralised in `AssetLendingPool`, the minimum price is principal + outstanding interest; the marketplace calls `settleLoanRepaymentOnSale(loanId, marketplace, buyer)` — the pool pulls its debt from the marketplace, releases the NFT to the buyer, and the seller receives only net proceeds; the marketplace must hold `MARKETPLACE_ROLE` for this call to be authorized
- **Safe royalty handling**: `NettyWorthMarketplace` queries ERC-2981 royalties via `try/catch` so a non-compliant collection cannot revert a sale; royalty is capped so `royalty + collectibleFee ≤ gross − loanDebt`
- **Atomic P2P asset swap escrow**: `P2PTradeEscrow` lets an initiator escrow an offered bundle (ERC20/721/1155, ≤50 assets per side) for a named counterparty; `acceptTrade` atomically pulls the requested bundle counterparty→initiator directly and releases the escrowed bundle contract→counterparty — only one side is ever held in escrow; no fees, on-chain offers only, and every action is sent by the party itself — no signature-relayed path (a Coinflow-funded `*For` path existed briefly and was removed before production, so an off-chain signature can never move a user's assets); the counterparty can `rejectTrade` (status `Rejected`) to return the escrow immediately, or `counterTrade` — atomically closes the original as `Countered` (escrow back to its initiator) and opens the counter with roles swapped (`TradeCountered(originalTradeId, newTradeId)`), so the original initiator can accept it in one tx; `deadline = 0` means never expires
- **Recoverable-while-paused escrow**: `P2PTradeEscrow` gates `createTrade`/`acceptTrade`/`counterTrade` with `whenNotPaused` but intentionally omits it on `cancelTrade`/`expireTrade`/`rejectTrade`/`claimRefund` so escrowed assets are always reclaimable even when the contract is paused
- **P2P hardening (2026-11 audit)**: (1) owner-managed token allow-list per `(token, AssetType)` (`setTokenAllowed`, bitmask) checked on every new trade — blocks fee-on-transfer/rebasing pool drains, lying tokens and wrong-type declarations; delisting never blocks closing open trades. (2) `_closeAndRefund` returns each escrowed item to the initiator independently (`trySafeTransfer` / try-catch); a failed item becomes a pending refund (`RefundPending`, `pendingRefundOf`) that anyone can retry via `claimRefund`, always to the recorded recipient — so one undeliverable item (reverting 1155 hook, AssetNFT pause/blacklist) can't freeze the rest of the bundle or block the counterparty's reject/counter. Keep ERC1155 off the allow-list (its hook can still burn gas). (3) `renounceOwnership` reverts; deploy script hands ownership to `OWNER` (Safe) via Ownable2Step after configuring, and refuses the production record (`deployments/base.json`) without it, a zero `OWNER`, or one token on two type lists.
- **Centralized pack config**: pack definitions (`pricePerPack`, `cardsPerPack`, `startTime`, `buybackAllocationBps`, `tierWeights`, `active`, `finished`) live in `PackRegistry` keyed by `(machine, packId)`; `PackMachine` clones hold no `Pack[]` array — they call `IPackRegistry.getPack(address(this), packId)` once per open flow (and once in `fulfillRandomness`) to get a `PackTypes.Pack memory` snapshot. Machine-wide custody config (`buybackPool`, `authorizedDepositors`, `retentionThresholdBps`) stays on the clone. `PackMachineFactory.createPackMachine` calls `PackRegistry.registerMachine` to bootstrap pack 0; the canonical `Pack` struct is defined in `contracts/lib/PackTypes.sol`
- **Per-pack card tiers (6 tiers)**: each card (tokenId) can hold a different tier in each pack — e.g. card A is Rare in pack 0 but Common in pack 1. Tiers: Base(0) / Common(1) / Uncommon(2) / Rare(3) / Ultra Rare(4) / Grail(5). Per-(pack,tier) data lives in `PackTierRegistry` keyed by `(machine, tokenId, packId)`. Clones store `packTierPools[packId][tier]` — the prize pool arrays partitioned by pack and tier.
- **Flat-encoding deposit API**: `deposit(tokenIds, packCounts, packIds, tiers, owner)` — `packCounts[i]` consecutive entries in the flat `packIds`/`tiers` arrays give token `i`'s (pack,tier) assignments. A token can be deposited into multiple packs in a single call (each with a different tier). Duplicate pack for a token reverts `PackMachine__InvalidPackRef`.
- **Per-(pack,tier) FMV bounds required at deposit**: `PackRegistry.setPackTierFmvBounds(machine, packId, minFmv[6], maxFmv[6])` must be set for every (packId, tier) pair before depositing tokens — `deposit` reverts `PackMachine__TierFmvUnset(packId, tier)` if `maxFmv[tier] == 0`, or `PackMachine__FmvOutOfRange` if the token's appraisal is outside bounds. Values in payment-token base units; gated `PACK_OPERATOR_ROLE`.
- **Dormant tier map restores per-pack tiers on re-deposit**: the `packTokenTier[tokenId][packId]` map on each clone survives a win (not deleted). `depositFromPool` (called by BuybackPool / AssetLendingPool) reads this dormant map to restore the correct per-pack tier automatically; the tier parameter is only for a card with no eligibility mask left (see *Tier 0 is Base* above).

## Project Layout

- `contracts/` — Solidity source files
  - `contracts/interfaces/` — Interface definitions (`IPermissionManager`, `ITransferValidator`, `IPackMachine`, `IPackMachineFactory`, `IPackVRFRouter`, `IBuybackPool`, `ISignatureTransfer`, `IAssetLendingPool`, `IAssetNFT`, `IFeeController`, `INettyWorthMarketplace`, `IP2PTradeEscrow`, `IPackRegistry`, `IPackTierRegistry`)
  - `contracts/lib/` — Libraries (`Roles.sol` — protocol role constants; `PackTypes.sol` — shared `Pack` struct used by `PackRegistry` and `PackMachine`)
  - `contracts/test-helpers/` — Mocks for testing (`MockPermit2`, `MockVRFCoordinatorV2Plus`, `MockERC1155`, etc.)
  - `contracts/test/` — Foundry-style `.t.sol` test files
- `test/` — TypeScript integration tests using `node:test` and `viem`
- `scripts/` — TypeScript deployment/upgrade scripts
- `deployments/` — JSON deployment records per network (auto-created by scripts)
- `nettyworth-next/` — frontend repo (Next.js app; separate repo checked out alongside the contracts)
- `nettyworth-api/` — backend repo (API; separate repo checked out alongside the contracts)

## Testing Conventions

Two test layers run side by side:

1. **Solidity tests** (`contracts/*.t.sol`): Inherit `forge-std/Test.sol`, use `setUp()`, `test_*` naming, `testFuzz_*` for fuzz tests, `vm.expectRevert()` for failure cases.
2. **TypeScript tests** (`test/*.ts`): Use `node:test` (`describe`/`it`), `node:assert/strict`, and Hardhat 3's viem integration (`network.create()` → `viem.deployContract()`).

## Network Configuration

| Name | Type | Chain |
| ---- | ---- | ----- |
| `hardhatMainnet` | Local simulated | L1 |
| `hardhatOp` | Local simulated | OP |
| `forkMainnet` | Local fork | L1 |
| `forkBase` | Local fork | OP (Base) |
| `forkSepolia` | Local fork | L1 testnet |
| `sepolia` | HTTP | L1 testnet |
| `mainnet` | HTTP | L1 |
| `base` | HTTP | OP (Base L2) |

Config variables needed for live networks: `SEPOLIA_RPC_URL`, `SEPOLIA_PRIVATE_KEY`, `MAINNET_RPC_URL`, `MAINNET_PRIVATE_KEY`, `BASE_RPC_URL`, `BASE_PRIVATE_KEY`.
