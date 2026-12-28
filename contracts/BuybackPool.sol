// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ContextUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ContextUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PermissionConsumer} from "./PermissionConsumer.sol";
import {Roles} from "./lib/Roles.sol";
import {IPackMachine} from "./interfaces/IPackMachine.sol";
import {IPackMachineFactory} from "./interfaces/IPackMachineFactory.sol";
import {IPackRegistry} from "./interfaces/IPackRegistry.sol";
import {IPromoCodeRegistry} from "./interfaces/IPromoCodeRegistry.sol";
import {IAssetNFT} from "./interfaces/IAssetNFT.sol";
import {IBuybackPool} from "./interfaces/IBuybackPool.sol";

/// @title BuybackPool
/// @author NettyWorth
/// @notice Holds USDC allocations from pack purchases and lets token holders sell cards back
///         at a guaranteed percentage of either (a) the card's on-chain appraised fair-market
///         value (FMV mode) or (b) the amount the buyer actually paid per card at open time
///         (Spend mode).
///
///         FMV mode:   Payout = appraisalValue      × buybackBps / 10000
///         Spend mode: Payout = amountPaidPerCard   × buybackBps / 10000
///
///         Bought-back NFTs return to their source PackMachine clone. With a hold duration
///         set, a card first waits in this pool for that long (the "cool-off"), so it cannot
///         be pulled again right after its sale, and `releaseHeld` then returns it. The hold
///         is skipped whenever it would leave a pack tier short of cards.
///
/// @dev    Buyback rate can be set globally (defaultBuybackBps) or per-PackMachine
///         (packMachineBuybackBps); per-machine override takes precedence.
///         Buyback mode (FMV vs Spend) can be set globally (defaultBuybackMode) or
///         per-PackMachine (packMachineBuybackMode); per-machine override takes precedence.
///         Mode override encoding: 0 = unset (inherit global default), 1 = FMV, 2 = Spend.
///         Promo-code boosts (via PromoCodeRegistry) are supported on top of the base rate.
///
/// @custom:security-contact security@nettyworth.io
contract BuybackPool is
    Initializable,
    UUPSUpgradeable,
    PermissionConsumer,
    ReentrancyGuard,
    PausableUpgradeable
{
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.UintSet;

    // =========================================================================
    // Storage (ERC-7201)
    // =========================================================================

    /// @dev Buyback mode stored as a uint8.
    ///      0 = FMV (payout based on on-chain appraisal value)
    ///      1 = Spend (payout based on amount paid per card at open time)
    enum BuybackMode {
        FMV,
        Spend
    }

    struct TokenBuybackInfo {
        uint8 tier;
        address sourcePackMachine;
        bool isActive;
        /// @dev Amount the buyer actually paid per card (net of discounts), in payment-token
        ///      units. Set to 0 for tokens registered via legacy overloads that predate this
        ///      field. A Spend-mode buyback on a token with amountPaidPerCard == 0 reverts
        ///      BuybackPool__NoPaidAmount.
        uint128 amountPaidPerCard;
        /// @dev Pack the token was won from, stored as packId + 1. 0 = unknown: the token
        ///      was registered through an overload that does not carry the pack, so a
        ///      pack-bound buyback code is checked against the source machine's eligibility
        ///      mask instead. Appended at struct end (fits in the slot shared with
        ///      amountPaidPerCard) to preserve storage layout on upgrade.
        uint32 packIdPlusOne;
    }

    /// @dev Tier minimums of one pack that replace the default ones.
    struct TierMinimumsOverride {
        bool isSet;
        uint16[6] minimums;
    }

    /// @custom:storage-location erc7201:nettyworth.storage.BuybackPool
    struct BuybackPoolStorage {
        address assetNFT;
        address paymentToken;
        address financeWallet;
        address factory;
        /// @dev Default buyback rate (basis points, e.g. 8000 = 80%).
        uint16 defaultBuybackBps;
        mapping(uint256 tokenId => TokenBuybackInfo) tokenInfo;
        mapping(address packMachine => bool) registeredPackMachines;
        uint256 totalReceived;
        /// @dev Renamed from totalPaidOut (was gross). From this upgrade forward accumulates the
        ///      net USDC actually transferred to sellers (payout − fee). Any value inherited from
        ///      the old slot represents historic gross amounts, but the field was never exposed
        ///      on-chain so the semantic shift is safe. See also totalFeesCollected below.
        uint256 totalSellerPaid;
        /// @dev Per-PackMachine buyback rate override (0 = use defaultBuybackBps).
        mapping(address packMachine => uint16) packMachineBuybackBps;
        /// @dev PromoCodeRegistry proxy address for buyback-boost code redemption.
        address promoCodeRegistry;
        /// @dev Global default buyback mode. 0 = FMV, 1 = Spend.
        BuybackMode defaultBuybackMode;
        /// @dev Per-PackMachine mode override using a +1 offset so that 0 means "unset,
        ///      inherit defaultBuybackMode", 1 means FMV, and 2 means Spend.
        ///      Decode: if value == 0 → use defaultBuybackMode; else mode = BuybackMode(value - 1).
        mapping(address packMachine => uint8) packMachineBuybackMode;
        /// @dev Fee deducted from each buyback payout and sent to financeWallet (basis points).
        ///      0 = no fee (default after upgrade). E.g. 500 = 5%.
        uint16 buybackFeeBps;
        /// @dev Cumulative protocol fees routed to financeWallet across all buybacks.
        ///      Appended at struct end to preserve ERC-7201 storage layout on upgrade.
        uint256 totalFeesCollected;
        /// @dev Seconds a bought-back card waits in this pool. 0 = no hold (default after
        ///      upgrade). The fields from here on are appended to preserve the ERC-7201
        ///      storage layout on upgrade.
        uint32 holdDuration;
        /// @dev Cards that must stay behind in each tier for a card to be held. Used for
        ///      every pack without an override.
        uint16[6] defaultTierMinimums;
        mapping(address machine => mapping(uint256 packId => TierMinimumsOverride)) packTierMinimums;
        /// @dev When each held card was bought back. Storing the start rather than the end
        ///      makes a shorter holdDuration apply to cards that are already held.
        mapping(uint256 tokenId => uint64) heldAt;
        EnumerableSet.UintSet heldTokens;
    }

    // keccak256(abi.encode(uint256(keccak256("nettyworth.storage.BuybackPool")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant BUYBACK_POOL_STORAGE_SLOT =
        0xcde91e075f2798ca63d14356a360b0f16575d21d6ecd1d5809e671a133dd7f00;

    function _getStorage() private pure returns (BuybackPoolStorage storage $) {
        assembly {
            $.slot := BUYBACK_POOL_STORAGE_SLOT
        }
    }

    // =========================================================================
    // Events
    // =========================================================================

    event TokenRegistered(
        uint256 indexed tokenId,
        address indexed sourcePackMachine,
        uint8 tier
    );
    /// @notice Emitted with TokenRegistered when the registering machine supplied the pack.
    event TokenPackRecorded(uint256 indexed tokenId, uint256 indexed packId);
    /// @notice Emitted on every successful buyback.
    /// @param payout       Gross payout = basis × buybackBps / BPS (before fee).
    /// @param sellerAmount Net USDC actually transferred to the seller (payout − fee).
    /// @param fee          Protocol fee routed to financeWallet (payout × buybackFeeBps / BPS).
    ///                     Zero when buybackFeeBps == 0.
    /// @param basis        The value the payout was computed against: the on-chain appraisal in
    ///                     FMV mode, or the amount paid per card in Spend mode.
    event BuybackExecuted(
        uint256 indexed tokenId,
        address indexed seller,
        uint256 payout,
        uint256 sellerAmount,
        uint256 fee,
        uint256 basis
    );
    event TokenRedeposited(
        uint256 indexed tokenId,
        address indexed sourcePackMachine,
        uint8 tier
    );
    /// @notice Emitted when a buyback NFT cannot be redeposited because its source
    ///         PackMachine has been deregistered. Admin must call rescueNFT to recover (L003 fix).
    event TokenStuck(uint256 indexed tokenId, address indexed sourceMachine);
    event DefaultBuybackBpsUpdated(uint16 oldBps, uint16 newBps);
    event PackMachineBuybackBpsUpdated(
        address indexed machine,
        uint16 oldBps,
        uint16 newBps
    );
    event DefaultBuybackModeUpdated(BuybackMode oldMode, BuybackMode newMode);
    event PackMachineBuybackModeUpdated(
        address indexed machine,
        BuybackMode oldMode,
        BuybackMode newMode
    );
    event EmergencyWithdrawal(address indexed to, uint256 amount);
    /// @notice Emitted on a partial admin withdrawal to a chosen destination.
    event Withdrawal(address indexed to, uint256 amount);
    event PackMachineRegistered(address indexed packMachine, bool registered);
    /// @notice Emitted when a buyback-boost promo code is applied.
    event BuybackBoosted(
        uint256 indexed tokenId,
        address indexed seller,
        bytes32 indexed codeId,
        uint16 boostedBps
    );
    event PromoCodeRegistryUpdated(
        address indexed oldRegistry,
        address indexed newRegistry
    );
    /// @notice Emitted when the pool is funded by an operator.
    event PoolFunded(address indexed from, uint256 amount);
    /// @notice Emitted when the buyback fee rate is updated.
    event BuybackFeeBpsUpdated(uint16 oldBps, uint16 newBps);
    /// @notice Emitted when a buyback fee is charged and transferred to the financeWallet.
    event BuybackFeeCharged(
        uint256 indexed tokenId,
        address indexed feeWallet,
        uint256 fee
    );

    /// @notice Emitted when a bought-back card starts its hold instead of returning to the
    ///         packs. `TokenRedeposited` marks the end of the hold.
    /// @param releaseAt When the hold ends at the duration in force now. A later change of
    ///                  the duration moves it, and a tier running short ends it early.
    event TokenHeld(
        uint256 indexed tokenId,
        address indexed sourcePackMachine,
        uint256 releaseAt
    );
    /// @notice Emitted when the entry of a held card that had already left the pool is dropped.
    event StaleHoldCleared(uint256 indexed tokenId);
    event HoldDurationUpdated(uint32 oldDuration, uint32 newDuration);
    event DefaultTierMinimumsUpdated(uint16[6] minimums);
    event PackTierMinimumsUpdated(
        address indexed machine,
        uint256 indexed packId,
        uint16[6] minimums
    );
    event PackTierMinimumsCleared(
        address indexed machine,
        uint256 indexed packId
    );

    // =========================================================================
    // Errors
    // =========================================================================

    error BuybackPool__TokenNotRegistered(uint256 tokenId);
    error BuybackPool__TokenNotActive(uint256 tokenId);
    error BuybackPool__NotTokenOwner(uint256 tokenId, address caller);
    error BuybackPool__InsufficientBalance(uint256 available, uint256 required);
    error BuybackPool__UnauthorizedSource(address caller);
    error BuybackPool__InvalidBps(uint16 bps);
    error BuybackPool__ZeroAddress();
    error BuybackPool__ZeroAmount();
    error BuybackPool__NotPaused();
    error BuybackPool__PromoRegistryNotSet();
    /// @notice The token has no on-chain appraisal — buyback cannot be priced.
    error BuybackPool__NoAppraisal(uint256 tokenId);
    /// @notice The token was registered without a paid amount (via a legacy overload) but
    ///         its source machine is configured for Spend mode.
    error BuybackPool__NoPaidAmount(uint256 tokenId);
    /// @notice The supplied mode value is not a valid BuybackMode.
    error BuybackPool__InvalidMode(uint8 mode);
    /// @notice packId does not fit the pack bitmask used for pack-bound buyback codes.
    error BuybackPool__InvalidPackId(uint256 packId);

    error BuybackPool__HoldTooLong(uint32 duration, uint32 max);
    error BuybackPool__UnknownPack(address machine, uint256 packId);
    error BuybackPool__BatchTooLarge(uint256 size, uint256 max);
    error BuybackPool__OnlySelf();
    /// @notice The card is not held, or this pool still owns it.
    error BuybackPool__HoldNotStale(uint256 tokenId);
    /// @dev Never leaves this contract: tells the caller of `redepositUnlessHoldable` that no
    ///      tier needs the card, and undoes the trial deposit.
    error BuybackPool__HoldAllowed();

    uint16 private constant BPS_PRECISION = 10000;
    uint32 private constant MAX_HOLD_DURATION = 1 days;
    uint256 private constant MAX_BATCH = 50;

    // =========================================================================
    // Constructor
    // =========================================================================

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    // =========================================================================
    // Initializer
    // =========================================================================

    function initialize(
        address permissionManager_,
        address assetNFT_,
        address paymentToken_,
        address financeWallet_,
        address factory_
    ) external initializer {
        if (assetNFT_ == address(0)) revert BuybackPool__ZeroAddress();
        if (paymentToken_ == address(0)) revert BuybackPool__ZeroAddress();
        if (financeWallet_ == address(0)) revert BuybackPool__ZeroAddress();
        if (factory_ == address(0)) revert BuybackPool__ZeroAddress();

        __PermissionConsumer_init(permissionManager_);
        __Pausable_init();

        BuybackPoolStorage storage $ = _getStorage();
        $.assetNFT = assetNFT_;
        $.paymentToken = paymentToken_;
        $.financeWallet = financeWallet_;
        $.factory = factory_;
        $.defaultBuybackBps = 8000;
    }

    // =========================================================================
    // Core: register & buyback
    // =========================================================================

    /// @notice Called by PackMachine during fulfillRandomness to record a won token's buyback data.
    ///         Passes `amountPaidPerCard` (net-of-discount USDC the buyer paid per card) for
    ///         use when the machine is in Spend mode.
    /// @dev Only callable by registered PackMachines.
    ///      Registration is intentionally NOT gated by `whenNotPaused`: it is a pure bookkeeping
    ///      write that moves no funds, and blocking it while paused would silently strip buyback
    ///      rights from cards won during the pause window (the user already paid the buyback
    ///      allocation but the VRF callback's try/catch swallows the revert). Redemptions via
    ///      `buyback` remain paused independently to freeze fund flows during incidents.
    ///      If the token already has an active registration (stale flag from a prior win/recycle
    ///      cycle that bypassed buyback), the record is silently overwritten with the current
    ///      tier/source/amount. This prevents a stale `isActive` from permanently bricking a
    ///      pack's VRF fulfillment — an authorized machine re-registering its own token is safe
    ///      because the token physically left the machine before the next win, making any prior
    ///      record obsolete.
    function registerToken(
        uint256 tokenId,
        uint8 tier,
        address sourcePackMachine,
        uint128 amountPaidPerCard
    ) external {
        _registerToken(tokenId, tier, sourcePackMachine, amountPaidPerCard, 0);
    }

    /// @notice Same as the 4-arg overload, plus the pack the token was won from. Pack-bound
    ///         buyback codes are then matched against that exact pack rather than the
    ///         source machine's eligibility mask.
    function registerToken(
        uint256 tokenId,
        uint8 tier,
        address sourcePackMachine,
        uint128 amountPaidPerCard,
        uint256 packId
    ) external {
        if (packId > type(uint8).max) revert BuybackPool__InvalidPackId(packId);
        _registerToken(
            tokenId,
            tier,
            sourcePackMachine,
            amountPaidPerCard,
            uint32(packId + 1)
        );
        emit TokenPackRecorded(tokenId, packId);
    }

    /// @notice Compat overload for PackMachine clones that call the 3-arg selector
    ///         (deployed before the amountPaidPerCard field was added).
    ///         amountPaidPerCard is recorded as 0; these tokens can only be bought back
    ///         in FMV mode.
    function registerToken(
        uint256 tokenId,
        uint8 tier,
        address sourcePackMachine
    ) external {
        _registerToken(tokenId, tier, sourcePackMachine, 0, 0);
    }

    /// @notice Legacy 4-arg overload for already-deployed PackMachine clones that were
    ///         created before the price-based buyback model was removed. `pricePerCard`
    ///         is ignored — payout is now driven by on-chain appraisal (FMV mode) or
    ///         the separately tracked amountPaidPerCard (Spend mode) — but the selector
    ///         must be present so immutable clones can still register won cards.
    function registerToken(
        uint256 tokenId,
        uint128 /* pricePerCard */,
        uint8 tier,
        address sourcePackMachine
    ) external {
        _registerToken(tokenId, tier, sourcePackMachine, 0, 0);
    }

    /// @dev Every overload overwrites the whole record, so a re-won token never keeps the
    ///      pack recorded for a previous win.
    function _registerToken(
        uint256 tokenId,
        uint8 tier,
        address sourcePackMachine,
        uint128 amountPaidPerCard,
        uint32 packIdPlusOne
    ) private {
        BuybackPoolStorage storage $ = _getStorage();
        if (!$.registeredPackMachines[msg.sender])
            revert BuybackPool__UnauthorizedSource(msg.sender);

        $.tokenInfo[tokenId] = TokenBuybackInfo({
            tier: tier,
            sourcePackMachine: sourcePackMachine,
            isActive: true,
            amountPaidPerCard: amountPaidPerCard,
            packIdPlusOne: packIdPlusOne
        });

        emit TokenRegistered(tokenId, sourcePackMachine, tier);
    }

    /// @notice Sell a token back to the pool.
    ///         Payout = on-chain appraisal × buybackBps / 10000.
    /// @dev    Caller must own the token and have approved this contract.
    function buyback(uint256 tokenId) external nonReentrant whenNotPaused {
        _executeBuyback(tokenId, bytes32(0));
    }

    /// @notice Sell a token back applying a buyback-boost promo code.
    /// @dev    The PromoCodeRegistry is queried to validate and consume the code.
    ///         Reverts if the registry is not configured or the code is invalid/expired/exhausted.
    ///         Pass bytes32(0) as codeId to sell back without a boost.
    /// @param codeId keccak256 of the off-chain promo-code string; bytes32(0) means no boost.
    function buyback(
        uint256 tokenId,
        bytes32 codeId
    ) external nonReentrant whenNotPaused {
        _executeBuyback(tokenId, codeId);
    }

    // =========================================================================
    // Core: hold & release
    // =========================================================================

    /// @notice Return held cards to their source PackMachine.
    /// @dev    Open to anyone, and not gated by pause: a card can only go back to the machine
    ///         it came from, and only when its hold is over or a tier needs it.
    ///         Cards that are not held, still in their hold, or whose source is no longer a
    ///         PackMachine are skipped. Any other failure reverts the whole call.
    /// @param tokenIds Up to 50 token IDs.
    /// @return released Per token, whether it went back to its machine.
    function releaseHeld(
        uint256[] calldata tokenIds
    ) external nonReentrant returns (bool[] memory released) {
        uint256 count = tokenIds.length;
        if (count > MAX_BATCH)
            revert BuybackPool__BatchTooLarge(count, MAX_BATCH);

        BuybackPoolStorage storage $ = _getStorage();
        released = new bool[](count);
        for (uint256 i; i < count; ++i) {
            uint256 tokenId = tokenIds[i];
            if (!$.heldTokens.contains(tokenId)) continue;
            if (!_isPackMachine($, $.tokenInfo[tokenId].sourcePackMachine))
                continue;

            if (block.timestamp >= $.heldAt[tokenId] + $.holdDuration) {
                _redeposit($, tokenId);
            } else {
                // A tier may have run short since the card was held. Only the pool's own
                // answer means "not yet": any other failure, running out of gas included,
                // reverts, so a call that succeeds has released every card it could.
                try this.redepositUnlessHoldable(tokenId) {} catch (
                    bytes memory reason
                ) {
                    if (bytes4(reason) != BuybackPool__HoldAllowed.selector) {
                        assembly ("memory-safe") {
                            revert(add(reason, 0x20), mload(reason))
                        }
                    }
                    continue;
                }
            }
            _clearHold($, tokenId);
            released[i] = true;
        }
    }

    /// @notice Internal step of `buyback` and `releaseHeld`: deposits the card, then reverts
    ///         with `BuybackPool__HoldAllowed` if every tier can spare it.
    /// @dev    A PackMachine only reveals a card's tier in each pack while it holds the card,
    ///         and deployed clones cannot be changed. So the card is deposited, the tiers are
    ///         read, and the revert undoes the deposit. External because only an external call
    ///         can be undone; it accepts no caller but this contract.
    function redepositUnlessHoldable(uint256 tokenId) external {
        if (msg.sender != address(this)) revert BuybackPool__OnlySelf();
        BuybackPoolStorage storage $ = _getStorage();
        _redeposit($, tokenId);
        if (!_isNeededInPacks($, tokenId)) revert BuybackPool__HoldAllowed();
    }

    // =========================================================================
    // Admin — funding
    // =========================================================================

    /// @notice Deposit payment token (USDC) into the pool to back future buybacks.
    /// @dev    Caller must have approved this contract for `amount` before calling.
    /// @param amount Amount of payment token to deposit (must be > 0).
    function depositFunds(
        uint256 amount
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) whenNotPaused {
        if (amount == 0) revert BuybackPool__ZeroAmount();
        BuybackPoolStorage storage $ = _getStorage();
        IERC20($.paymentToken).safeTransferFrom(
            msg.sender,
            address(this),
            amount
        );
        $.totalReceived += amount;
        emit PoolFunded(msg.sender, amount);
    }

    // =========================================================================
    // Admin — rate configuration
    // =========================================================================

    function setDefaultBuybackBps(
        uint16 bps
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        // C008 equivalent: disallow 0 so the pool cannot be configured to take NFTs
        // for zero payment. Also cap at 100% (BPS_PRECISION).
        if (bps == 0 || bps > BPS_PRECISION)
            revert BuybackPool__InvalidBps(bps);
        BuybackPoolStorage storage $ = _getStorage();
        emit DefaultBuybackBpsUpdated($.defaultBuybackBps, bps);
        $.defaultBuybackBps = bps;
    }

    /// @notice Set the protocol fee charged on every buyback payout (basis points).
    ///         The fee is deducted from the seller's payout and sent to financeWallet.
    ///         0 disables the fee entirely. Max 100% (BPS_PRECISION).
    ///         Example: 500 = 5% fee.  payout 31.99 → fee 1.60 → seller receives 30.39.
    function setBuybackFeeBps(
        uint16 bps
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (bps > BPS_PRECISION) revert BuybackPool__InvalidBps(bps);
        BuybackPoolStorage storage $ = _getStorage();
        emit BuybackFeeBpsUpdated($.buybackFeeBps, bps);
        $.buybackFeeBps = bps;
    }

    /// @notice Set a per-PackMachine buyback rate override (0 clears the override, falling back to defaultBuybackBps).
    function setPackMachineBuybackBps(
        address machine,
        uint16 bps
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (machine == address(0)) revert BuybackPool__ZeroAddress();
        if (bps > BPS_PRECISION) revert BuybackPool__InvalidBps(bps);
        BuybackPoolStorage storage $ = _getStorage();
        emit PackMachineBuybackBpsUpdated(
            machine,
            $.packMachineBuybackBps[machine],
            bps
        );
        $.packMachineBuybackBps[machine] = bps;
    }

    /// @notice Set the global default buyback mode (FMV or Spend).
    /// @param mode 0 = FMV (payout based on on-chain appraisal), 1 = Spend (payout based on amount paid per card).
    function setDefaultBuybackMode(
        uint8 mode
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (mode > uint8(type(BuybackMode).max))
            revert BuybackPool__InvalidMode(mode);
        BuybackPoolStorage storage $ = _getStorage();
        BuybackMode newMode = BuybackMode(mode);
        emit DefaultBuybackModeUpdated($.defaultBuybackMode, newMode);
        $.defaultBuybackMode = newMode;
    }

    /// @notice Set a per-PackMachine buyback mode override.
    /// @param mode 0 = clear override (inherit global default),
    ///             1 = FMV (appraisal-based),
    ///             2 = Spend (amount-paid-based).
    function setPackMachineBuybackMode(
        address machine,
        uint8 mode
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (machine == address(0)) revert BuybackPool__ZeroAddress();
        // Valid values: 0 (unset), 1 (FMV), 2 (Spend). Max = BuybackMode count + 1.
        if (mode > uint8(type(BuybackMode).max) + 1)
            revert BuybackPool__InvalidMode(mode);
        BuybackPoolStorage storage $ = _getStorage();
        uint8 old = $.packMachineBuybackMode[machine];
        BuybackMode oldDecoded =
            old == 0 ? $.defaultBuybackMode : BuybackMode(old - 1);
        BuybackMode newDecoded =
            mode == 0 ? $.defaultBuybackMode : BuybackMode(mode - 1);
        $.packMachineBuybackMode[machine] = mode;
        emit PackMachineBuybackModeUpdated(machine, oldDecoded, newDecoded);
    }

    /// @notice Set the PromoCodeRegistry proxy address for buyback-boost code redemption.
    function setPromoCodeRegistry(
        address registry
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (registry == address(0)) revert BuybackPool__ZeroAddress();
        BuybackPoolStorage storage $ = _getStorage();
        emit PromoCodeRegistryUpdated($.promoCodeRegistry, registry);
        $.promoCodeRegistry = registry;
    }

    /// @notice Set how long a bought-back card waits before it returns to the packs.
    ///         Applies to cards already held too. 0 turns the hold off. Max 1 day.
    function setHoldDuration(
        uint32 duration
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (duration > MAX_HOLD_DURATION)
            revert BuybackPool__HoldTooLong(duration, MAX_HOLD_DURATION);
        BuybackPoolStorage storage $ = _getStorage();
        emit HoldDurationUpdated($.holdDuration, duration);
        $.holdDuration = duration;
    }

    /// @notice Set the cards that must stay in each tier (index = tier) for a card to be
    ///         held, for every pack without its own minimums. 0 still keeps one card: a hold
    ///         never empties a tier.
    function setDefaultTierMinimums(
        uint16[6] calldata minimums
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        _getStorage().defaultTierMinimums = minimums;
        emit DefaultTierMinimumsUpdated(minimums);
    }

    /// @notice Replace the default tier minimums for one pack.
    function setPackTierMinimums(
        address machine,
        uint256 packId,
        uint16[6] calldata minimums
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        BuybackPoolStorage storage $ = _getStorage();
        if (packId >= _packRegistry($).getPackCount(machine))
            revert BuybackPool__UnknownPack(machine, packId);
        $.packTierMinimums[machine][packId] = TierMinimumsOverride({
            isSet: true,
            minimums: minimums
        });
        emit PackTierMinimumsUpdated(machine, packId, minimums);
    }

    /// @notice Put a pack back on the default tier minimums.
    function clearPackTierMinimums(
        address machine,
        uint256 packId
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        delete _getStorage().packTierMinimums[machine][packId];
        emit PackTierMinimumsCleared(machine, packId);
    }

    /// @notice Register or deregister a PackMachine as an authorized token source.
    function registerPackMachine(
        address machine,
        bool registered
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        if (machine == address(0)) revert BuybackPool__ZeroAddress();
        _getStorage().registeredPackMachines[machine] = registered;
        emit PackMachineRegistered(machine, registered);
    }

    function pause() external onlyProtocolRole(Roles.PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyProtocolRole(Roles.PAUSER_ROLE) {
        _unpause();
    }

    /// @notice Emergency: drain all USDC to financeWallet. Requires paused.
    function emergencyWithdraw()
        external
        onlyProtocolRole(Roles.DEFAULT_ADMIN_ROLE)
    {
        if (!paused()) revert BuybackPool__NotPaused();
        BuybackPoolStorage storage $ = _getStorage();
        IERC20 token = IERC20($.paymentToken);
        uint256 balance = token.balanceOf(address(this));
        token.safeTransfer($.financeWallet, balance);
        emit EmergencyWithdrawal($.financeWallet, balance);
    }

    /// @notice Withdraw a specific amount of the payment token to a chosen destination.
    /// @dev    Admin-only operational withdrawal; callable at any time (not gated by pause).
    ///         For a full drain-to-financeWallet during an incident, use emergencyWithdraw.
    /// @param to     Recipient of the funds (must be non-zero).
    /// @param amount Amount of payment token to withdraw (must be > 0 and <= pool balance).
    function withdraw(
        address to,
        uint256 amount
    ) external onlyProtocolRole(Roles.DEFAULT_ADMIN_ROLE) {
        if (to == address(0)) revert BuybackPool__ZeroAddress();
        if (amount == 0) revert BuybackPool__ZeroAmount();
        BuybackPoolStorage storage $ = _getStorage();
        IERC20 token = IERC20($.paymentToken);
        uint256 balance = token.balanceOf(address(this));
        if (balance < amount)
            revert BuybackPool__InsufficientBalance(balance, amount);
        token.safeTransfer(to, amount);
        emit Withdrawal(to, amount);
    }

    /// @notice Rescue an NFT from the pool: a stuck one (e.g. after a failed re-deposit), or
    ///         one in its hold, which ends with the rescue.
    function rescueNFT(
        uint256 tokenId,
        address to
    ) external onlyProtocolRole(Roles.DEFAULT_ADMIN_ROLE) {
        if (to == address(0)) revert BuybackPool__ZeroAddress();
        BuybackPoolStorage storage $ = _getStorage();
        _clearHold($, tokenId);
        IERC721($.assetNFT).transferFrom(address(this), to, tokenId);
    }

    /// @notice Drop the hold of a card this pool no longer owns: one that was burned, or
    ///         rescued while an implementation without holds was in place. `releaseHeld`
    ///         reverts for such a card.
    function clearStaleHold(
        uint256 tokenId
    ) external onlyProtocolRole(Roles.PACK_OPERATOR_ROLE) {
        BuybackPoolStorage storage $ = _getStorage();
        if (!$.heldTokens.contains(tokenId))
            revert BuybackPool__HoldNotStale(tokenId);
        // ownerOf reverts for a burned card.
        try IERC721($.assetNFT).ownerOf(tokenId) returns (address owner) {
            if (owner == address(this))
                revert BuybackPool__HoldNotStale(tokenId);
        } catch {}
        _clearHold($, tokenId);
        emit StaleHoldCleared(tokenId);
    }

    // =========================================================================
    // Views
    // =========================================================================

    function getTokenInfo(
        uint256 tokenId
    )
        external
        view
        returns (uint8 tier, address sourcePackMachine, bool isActive)
    {
        TokenBuybackInfo storage info = _getStorage().tokenInfo[tokenId];
        return (info.tier, info.sourcePackMachine, info.isActive);
    }

    /// @notice The pack a token was won from, when its machine recorded one at registration.
    /// @return known  False for tokens registered through an overload without the pack.
    /// @return packId The recorded pack; meaningless when `known` is false.
    function getTokenPackId(
        uint256 tokenId
    ) external view returns (bool known, uint256 packId) {
        uint32 packIdPlusOne = _getStorage().tokenInfo[tokenId].packIdPlusOne;
        if (packIdPlusOne == 0) return (false, 0);
        return (true, packIdPlusOne - 1);
    }

    function poolBalance() external view returns (uint256) {
        return IERC20(_getStorage().paymentToken).balanceOf(address(this));
    }

    function isRegisteredPackMachine(
        address machine
    ) external view returns (bool) {
        return _getStorage().registeredPackMachines[machine];
    }

    function getDefaultBuybackBps() external view returns (uint16) {
        return _getStorage().defaultBuybackBps;
    }

    function getPackMachineBuybackBps(
        address machine
    ) external view returns (uint16) {
        return _getStorage().packMachineBuybackBps[machine];
    }

    /// @notice Returns the current buyback fee rate in basis points (0 = no fee).
    function getBuybackFeeBps() external view returns (uint16) {
        return _getStorage().buybackFeeBps;
    }

    /// @notice Cumulative net USDC actually transferred to sellers across all buybacks.
    ///         Does not include protocol fees. Pair with getTotalFeesCollected() for full
    ///         accounting: totalFlowOut = totalSellerPaid + totalFeesCollected.
    function getTotalSellerPaid() external view returns (uint256) {
        return _getStorage().totalSellerPaid;
    }

    /// @notice Cumulative protocol fees routed to financeWallet across all buybacks.
    function getTotalFeesCollected() external view returns (uint256) {
        return _getStorage().totalFeesCollected;
    }

    function getPromoCodeRegistry() external view returns (address) {
        return _getStorage().promoCodeRegistry;
    }

    /// @notice Returns the global default buyback mode (FMV=0, Spend=1).
    function getDefaultBuybackMode() external view returns (BuybackMode) {
        return _getStorage().defaultBuybackMode;
    }

    /// @notice Returns the per-machine mode override encoded with the +1 offset
    ///         (0 = unset/inherit global, 1 = FMV, 2 = Spend).
    function getPackMachineBuybackMode(
        address machine
    ) external view returns (uint8) {
        return _getStorage().packMachineBuybackMode[machine];
    }

    /// @notice Returns the amount paid per card recorded for a token (0 if registered
    ///         via a legacy overload that predates this field).
    function getTokenPaidAmount(
        uint256 tokenId
    ) external view returns (uint128) {
        return _getStorage().tokenInfo[tokenId].amountPaidPerCard;
    }

    /// @notice Seconds a bought-back card waits before it returns to the packs (0 = off).
    function getHoldDuration() external view returns (uint32) {
        return _getStorage().holdDuration;
    }

    /// @notice Every card in its hold, with the time it was bought back.
    function getHeldTokens()
        external
        view
        returns (uint256[] memory tokenIds, uint64[] memory heldAt)
    {
        BuybackPoolStorage storage $ = _getStorage();
        tokenIds = $.heldTokens.values();
        heldAt = new uint64[](tokenIds.length);
        for (uint256 i; i < tokenIds.length; ++i)
            heldAt[i] = $.heldAt[tokenIds[i]];
    }

    /// @notice One card's hold.
    /// @return held      Whether the card is waiting in this pool.
    /// @return releaseAt When its hold ends at the current duration (0 if not held).
    function getHold(
        uint256 tokenId
    ) external view returns (bool held, uint256 releaseAt) {
        BuybackPoolStorage storage $ = _getStorage();
        if (!$.heldTokens.contains(tokenId)) return (false, 0);
        return (true, uint256($.heldAt[tokenId]) + $.holdDuration);
    }

    function getDefaultTierMinimums() external view returns (uint16[6] memory) {
        return _getStorage().defaultTierMinimums;
    }

    /// @notice The tier minimums in force for a pack.
    /// @return minimums   Its own minimums if set, else the default ones.
    /// @return isOverride Whether the pack has its own minimums.
    function getTierMinimums(
        address machine,
        uint256 packId
    ) external view returns (uint16[6] memory minimums, bool isOverride) {
        BuybackPoolStorage storage $ = _getStorage();
        TierMinimumsOverride storage o = $.packTierMinimums[machine][packId];
        if (o.isSet) return (o.minimums, true);
        return ($.defaultTierMinimums, false);
    }

    // =========================================================================
    // UUPS
    // =========================================================================

    function _authorizeUpgrade(
        address
    ) internal override onlyProtocolRole(Roles.UPGRADER_ROLE) {}

    function _msgSender()
        internal
        view
        override(PermissionConsumer, ContextUpgradeable)
        returns (address)
    {
        return msg.sender;
    }

    // =========================================================================
    // Internal helpers
    // =========================================================================

    function _executeBuyback(uint256 tokenId, bytes32 codeId) private {
        BuybackPoolStorage storage $ = _getStorage();
        TokenBuybackInfo storage info = $.tokenInfo[tokenId];

        if (!info.isActive) {
            if (info.sourcePackMachine == address(0)) {
                revert BuybackPool__TokenNotRegistered(tokenId);
            }
            revert BuybackPool__TokenNotActive(tokenId);
        }

        address caller = msg.sender;
        if (IERC721($.assetNFT).ownerOf(tokenId) != caller)
            revert BuybackPool__NotTokenOwner(tokenId, caller);

        // ── Determine buyback rate: per-machine override, fallback to global default ──
        uint16 buybackBps = $.packMachineBuybackBps[info.sourcePackMachine];
        if (buybackBps == 0) buybackBps = $.defaultBuybackBps;

        // ── Apply a buyback promo code if provided ─────────────────────────
        // The code bps replaces the base rate rather than taking max. A pack-bound code
        // (per-pack sell-back rate) only redeems for a token from its own pack: the
        // registry checks it against the pack recorded at win time, or, for tokens
        // registered without one, every pack the source machine lists the token in.
        if (codeId != bytes32(0)) {
            address registry = $.promoCodeRegistry;
            if (registry == address(0))
                revert BuybackPool__PromoRegistryNotSet();
            uint16 boostedBps = IPromoCodeRegistry(registry).redeemBuyback(
                codeId,
                caller,
                info.sourcePackMachine,
                _packMask(info, tokenId)
            );
            buybackBps = boostedBps;
            emit BuybackBoosted(tokenId, caller, codeId, boostedBps);
        }

        // ── Resolve buyback mode: per-machine override (+1 encoded), fallback to global ──
        uint8 modeRaw = $.packMachineBuybackMode[info.sourcePackMachine];
        BuybackMode mode =
            modeRaw == 0 ? $.defaultBuybackMode : BuybackMode(modeRaw - 1);

        // ── Payout basis = appraisal (FMV mode) or amount paid per card (Spend mode) ──
        uint256 basis;
        if (mode == BuybackMode.Spend) {
            basis = info.amountPaidPerCard;
            if (basis == 0) revert BuybackPool__NoPaidAmount(tokenId);
        } else {
            basis = IAssetNFT($.assetNFT).getAppraisalValue(tokenId);
            if (basis == 0) revert BuybackPool__NoAppraisal(tokenId);
        }

        uint256 payout = (basis * buybackBps) / BPS_PRECISION;
        if (payout == 0) revert BuybackPool__ZeroAmount();

        // ── Compute fee deducted from payout and routed to financeWallet ──────
        uint16 feeBps = $.buybackFeeBps;
        uint256 fee = feeBps == 0 ? 0 : (payout * feeBps) / BPS_PRECISION;
        uint256 sellerAmount = payout - fee;

        IERC20 paymentToken = IERC20($.paymentToken);
        uint256 balance = paymentToken.balanceOf(address(this));
        if (balance < payout)
            revert BuybackPool__InsufficientBalance(balance, payout);

        // ── State update before external calls (checks-effects-interactions) ──
        info.isActive = false;
        $.totalSellerPaid += sellerAmount;
        $.totalFeesCollected += fee;

        // Pull NFT from user.
        IERC721($.assetNFT).transferFrom(caller, address(this), tokenId);

        // Pay seller (payout minus fee).
        paymentToken.safeTransfer(caller, sellerAmount);

        // Route fee to financeWallet.
        if (fee > 0) {
            address feeWallet = $.financeWallet;
            paymentToken.safeTransfer(feeWallet, fee);
            emit BuybackFeeCharged(tokenId, feeWallet, fee);
        }

        emit BuybackExecuted(tokenId, caller, payout, sellerAmount, fee, basis);

        _holdOrRedeposit($, tokenId);
    }

    /// @dev Starts the card's hold, or returns it to its source PackMachine right away when
    ///      holds are off or a tier needs it. A hold is never a reason for a sale to fail:
    ///      if the check itself breaks, the card is redeposited as if holds were off.
    function _holdOrRedeposit(
        BuybackPoolStorage storage $,
        uint256 tokenId
    ) private {
        address machine = $.tokenInfo[tokenId].sourcePackMachine;
        if (!_isPackMachine($, machine)) {
            emit TokenStuck(tokenId, machine);
            return;
        }
        uint32 duration = $.holdDuration;
        if (duration == 0) {
            _redeposit($, tokenId);
            return;
        }

        try this.redepositUnlessHoldable(tokenId) {} catch (
            bytes memory reason
        ) {
            if (bytes4(reason) != BuybackPool__HoldAllowed.selector) {
                _redeposit($, tokenId);
                return;
            }
            $.heldAt[tokenId] = uint64(block.timestamp);
            $.heldTokens.add(tokenId);
            emit TokenHeld(tokenId, machine, block.timestamp + duration);
        }
    }

    function _clearHold(BuybackPoolStorage storage $, uint256 tokenId) private {
        if ($.heldTokens.remove(tokenId)) delete $.heldAt[tokenId];
    }

    /// @dev Whether taking this card out would leave one of its tiers short, in any pack that
    ///      is on sale. Only valid while the card is in the machine, so tier sizes include it.
    ///      Uses the tier pool sizes: `getPackAvailable` drifts above the real card count.
    function _isNeededInPacks(
        BuybackPoolStorage storage $,
        uint256 tokenId
    ) private view returns (bool) {
        address machine = $.tokenInfo[tokenId].sourcePackMachine;
        IPackRegistry registry = _packRegistry($);
        uint256 mask = IPackMachine(machine).getTokenEligibility(tokenId);
        for (uint256 packId; mask != 0; (mask >>= 1, ++packId)) {
            if (mask & 1 == 0) continue;
            // Nobody can pull from a pack that is off sale, so its tiers need no cards.
            if (!registry.isPackActive(machine, packId)) continue;
            if (registry.isPackFinished(machine, packId)) continue;

            uint8 tier = IPackMachine(machine).getPackTokenTier(
                tokenId,
                packId
            );
            TierMinimumsOverride storage o = $.packTierMinimums[machine][
                packId
            ];
            uint256 minimum =
                o.isSet ? o.minimums[tier] : $.defaultTierMinimums[tier];
            if (minimum == 0) minimum = 1;
            uint256 size = IPackMachine(machine).getPackTierPoolSize(
                packId,
                tier
            );
            if (size <= minimum) return true;
        }
        return false;
    }

    function _isPackMachine(
        BuybackPoolStorage storage $,
        address machine
    ) private view returns (bool) {
        return IPackMachineFactory($.factory).isPackMachine(machine);
    }

    function _packRegistry(
        BuybackPoolStorage storage $
    ) private view returns (IPackRegistry) {
        return IPackRegistry(IPackMachineFactory($.factory).packRegistry());
    }

    /// @dev The packs a token is attributed to, as a bitmask (bit p = pack p). Exactly the
    ///      recorded pack when the registering machine supplied one; otherwise the source
    ///      machine's eligibility mask, which it keeps after a win. A machine that cannot
    ///      answer yields 0, so a pack-bound code fails closed.
    function _packMask(
        TokenBuybackInfo storage info,
        uint256 tokenId
    ) private view returns (uint256) {
        uint32 packIdPlusOne = info.packIdPlusOne;
        if (packIdPlusOne != 0) return uint256(1) << (packIdPlusOne - 1);
        return _eligibilityMask(info.sourcePackMachine, tokenId);
    }

    /// @dev The packs `machine` lists the token in, which it keeps after a win. 0 if the
    ///      machine cannot answer.
    function _eligibilityMask(
        address machine,
        uint256 tokenId
    ) private view returns (uint256) {
        // try/catch cannot catch the decode failure of a call to an address without code.
        if (machine.code.length == 0) return 0;
        try IPackMachine(machine).getTokenEligibility(tokenId) returns (
            uint256 mask
        ) {
            return mask;
        } catch {
            return 0;
        }
    }

    /// @dev Deposits the card back into its source machine, which must be a PackMachine.
    ///
    ///      The machine remembers the card's tier in each of its packs and only needs a tier
    ///      from here for a card it has no record of. But a deployed clone reads a remembered
    ///      Base tier (0) as "no record" and overwrites it with the tier passed in, so a card
    ///      won as Common in one pack would turn Common in every pack where it is Base. For a
    ///      remembered card the tier passed is therefore 0, which leaves its tiers as they are.
    function _redeposit(BuybackPoolStorage storage $, uint256 tokenId) private {
        TokenBuybackInfo storage info = $.tokenInfo[tokenId];
        address machine = info.sourcePackMachine;
        uint8 tier = info.tier;

        uint256[] memory tokenIds = new uint256[](1);
        tokenIds[0] = tokenId;
        uint8[] memory tiers = new uint8[](1);
        tiers[0] = _eligibilityMask(machine, tokenId) == 0 ? tier : 0;

        IERC721($.assetNFT).approve(machine, tokenId);
        IPackMachine(machine).depositFromPool(tokenIds, tiers, address(this));

        emit TokenRedeposited(tokenId, machine, tier);
    }
}
