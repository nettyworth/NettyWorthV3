// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PackMachine} from "../PackMachine.sol";
import {PackMachineFactory} from "../PackMachineFactory.sol";
import {PackVRFRouter} from "../PackVRFRouter.sol";
import {PackRegistry} from "../PackRegistry.sol";
import {PackTierRegistry} from "../PackTierRegistry.sol";
import {BuybackPool} from "../BuybackPool.sol";
import {PermissionManager} from "../PermissionManager.sol";
import {MockERC20} from "../test-helpers/MockERC20.sol";
import {AssetNFT} from "../AssetNFT.sol";
import {MockVRFCoordinatorV2Plus} from "../test-helpers/MockVRFCoordinatorV2Plus.sol";
import {MockPermit2} from "../test-helpers/MockPermit2.sol";
import {MockAssetLendingPool} from "../test-helpers/MockAssetLendingPool.sol";

/// @notice Buyback cool-off (WOR-3783) on the real stack: a sold-back card waits in the pool
///         before it can be pulled again, unless a pack tier it belongs to would run short.
///         Also the regression for the tier overwrite: a card that is Base in one pack and
///         Common in another must come back Base in the first.
contract BuybackHoldTest is Test {
    PackMachine internal packMachine;
    PackMachineFactory internal factory;
    PackVRFRouter internal vrfRouter;
    PackRegistry internal packRegistry;
    BuybackPool internal pool;
    PermissionManager internal pm;
    MockERC20 internal usdc;
    AssetNFT internal assetNFT;
    MockVRFCoordinatorV2Plus internal coordinator;
    MockAssetLendingPool internal appraisals;

    address internal admin = makeAddr("admin");
    address internal pauser = makeAddr("pauser");
    address internal forwarder = makeAddr("forwarder");
    address internal financeWallet = makeAddr("financeWallet");
    address internal ripper = makeAddr("ripper");

    uint256 internal operatorPk;
    address internal operator;

    address internal constant PERMIT2_ADDRESS =
        0x000000000022D473030F116dDEE9F6B43aC78BA3;
    bytes32 internal constant OPEN_PACK_TYPEHASH = keccak256(
        "OpenPack(address user,uint256 packId,uint256 nonce,bytes32 codeId)"
    );
    bytes32 internal constant EIP712_DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );

    uint256 internal constant CORE = 0;
    uint256 internal constant ELITE = 1;
    uint128 internal constant PRICE = 50e6;
    uint256 internal constant FMV = 50e6;

    uint16 internal constant DEFAULT_BPS = 8000;

    uint256 internal nextRequestId = 1;

    function setUp() public {
        (operator, operatorPk) = makeAddrAndKey("operator");

        PermissionManager pmImpl = new PermissionManager();
        pm = PermissionManager(
            address(
                new ERC1967Proxy(
                    address(pmImpl),
                    abi.encodeCall(PermissionManager.initialize, (admin))
                )
            )
        );
        vm.startPrank(admin);
        pm.grantRole(pm.PACK_OPERATOR_ROLE(), operator);
        pm.grantRole(pm.PAUSER_ROLE(), pauser);
        pm.grantRole(pm.MINTER_ROLE(), operator);
        vm.stopPrank();

        usdc = new MockERC20();
        coordinator = new MockVRFCoordinatorV2Plus();
        vm.etch(PERMIT2_ADDRESS, address(new MockPermit2()).code);

        AssetNFT assetNFTImpl = new AssetNFT(forwarder);
        assetNFT = AssetNFT(
            address(
                new ERC1967Proxy(
                    address(assetNFTImpl),
                    abi.encodeCall(
                        AssetNFT.initialize,
                        (
                            address(pm),
                            "NettyWorth Assets",
                            "NWA",
                            "ipfs://contract",
                            makeAddr("royalty"),
                            250
                        )
                    )
                )
            )
        );
        appraisals = new MockAssetLendingPool();
        vm.prank(admin);
        assetNFT.setLendingPool(address(appraisals));

        PackVRFRouter routerImpl = new PackVRFRouter();
        vrfRouter = PackVRFRouter(
            address(
                new ERC1967Proxy(
                    address(routerImpl),
                    abi.encodeCall(
                        PackVRFRouter.initialize,
                        (
                            address(pm),
                            address(coordinator),
                            1,
                            keccak256("key"),
                            700_000,
                            3
                        )
                    )
                )
            )
        );

        PackMachineFactory factoryImpl = new PackMachineFactory(forwarder);
        factory = PackMachineFactory(
            address(
                new ERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        PackMachineFactory.initialize,
                        (
                            address(pm),
                            address(assetNFT),
                            address(usdc),
                            financeWallet
                        )
                    )
                )
            )
        );
        PackRegistry packRegistryImpl = new PackRegistry();
        packRegistry = PackRegistry(
            address(
                new ERC1967Proxy(
                    address(packRegistryImpl),
                    abi.encodeCall(PackRegistry.initialize, (address(pm)))
                )
            )
        );
        PackTierRegistry tierRegistryImpl = new PackTierRegistry();
        PackTierRegistry tierRegistry = PackTierRegistry(
            address(
                new ERC1967Proxy(
                    address(tierRegistryImpl),
                    abi.encodeCall(PackTierRegistry.initialize, (address(pm)))
                )
            )
        );
        vm.startPrank(admin);
        factory.setImplementation(address(new PackMachine(forwarder)));
        factory.setPackVRFRouter(address(vrfRouter));
        factory.setPackRegistry(address(packRegistry));
        packRegistry.setFactory(address(factory));
        factory.setPackTierRegistry(address(tierRegistry));
        tierRegistry.setFactory(address(factory));
        vm.stopPrank();

        packMachine = PackMachine(_createMachine());

        // Pack 1 (Elite) next to the bootstrap pack 0 (Core), same tier weights.
        uint32[6] memory weights = packRegistry
            .getPack(address(packMachine), CORE)
            .tierWeights;
        uint128[6] memory minFmv;
        uint128[6] memory maxFmv;
        for (uint256 t; t < 6; ++t) maxFmv[t] = type(uint128).max;
        vm.startPrank(operator);
        packRegistry.addPack(
            address(packMachine),
            PRICE,
            1,
            uint40(block.timestamp),
            2000,
            weights
        );
        packRegistry.setPackTierFmvBounds(
            address(packMachine),
            ELITE,
            minFmv,
            maxFmv
        );
        vm.stopPrank();

        BuybackPool poolImpl = new BuybackPool();
        pool = BuybackPool(
            address(
                new ERC1967Proxy(
                    address(poolImpl),
                    abi.encodeCall(
                        BuybackPool.initialize,
                        (
                            address(pm),
                            address(assetNFT),
                            address(usdc),
                            financeWallet,
                            address(factory)
                        )
                    )
                )
            )
        );
        vm.prank(pauser);
        packMachine.pause();
        vm.prank(operator);
        packMachine.setBuybackPool(address(pool));
        vm.prank(pauser);
        packMachine.unpause();
        vm.startPrank(operator);
        packRegistry.setPackBuybackAllocation(address(packMachine), CORE, 2000);
        pool.registerPackMachine(address(packMachine), true);
        vm.stopPrank();

        usdc.mint(address(pool), 1_000e6);
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    function _createMachine() internal returns (address machine) {
        vm.prank(operator);
        machine = factory.createPackMachine(PRICE, 1, uint40(block.timestamp));
        vm.prank(operator);
        vrfRouter.setAuthorizedPackMachine(machine, true);

        uint128[6] memory minFmv;
        uint128[6] memory maxFmv;
        for (uint256 t; t < 6; ++t) maxFmv[t] = type(uint128).max;
        vm.prank(operator);
        packRegistry.setPackTierFmvBounds(machine, CORE, minFmv, maxFmv);
    }

    /// @dev Mint one card and deposit it into `packIds[i]` at `tiers[i]`.
    function _depositCard(
        uint256[] memory packIds,
        uint8[] memory tiers
    ) internal returns (uint256 tokenId) {
        tokenId = assetNFT.totalSupply() + 1;
        address[] memory recipients = new address[](1);
        recipients[0] = operator;
        string[] memory uris = new string[](1);
        vm.prank(operator);
        assetNFT.batchMint(recipients, uris);
        appraisals.setAppraisalValue(tokenId, FMV);

        uint256[] memory packCounts = new uint256[](1);
        packCounts[0] = packIds.length;
        vm.startPrank(operator);
        assetNFT.setApprovalForAll(address(packMachine), true);
        packMachine.deposit(
            _ids(tokenId),
            packCounts,
            packIds,
            tiers,
            operator
        );
        vm.stopPrank();
    }

    /// @dev `count` cards in Core only, all at `tier`.
    function _stockCore(uint8 tier, uint256 count) internal {
        for (uint256 i; i < count; ++i)
            _depositCard(_packs(CORE), _tiers(tier));
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = a;
    }

    function _tiers(uint8 a) internal pure returns (uint8[] memory t) {
        t = new uint8[](1);
        t[0] = a;
    }

    function _tiers(uint8 a, uint8 b) internal pure returns (uint8[] memory t) {
        t = new uint8[](2);
        t[0] = a;
        t[1] = b;
    }

    function _packs(uint256 a) internal pure returns (uint256[] memory p) {
        p = new uint256[](1);
        p[0] = a;
    }

    function _packs(
        uint256 a,
        uint256 b
    ) internal pure returns (uint256[] memory p) {
        p = new uint256[](2);
        p[0] = a;
        p[1] = b;
    }

    /// @dev Open `packId` as the ripper and fulfil VRF. Call it while the pack holds a
    ///      single card to know which card is won.
    function _rip(uint256 packId) internal {
        uint256 nonce = packMachine.getUserInfo(ripper).openNonce;
        bytes32 structHash = keccak256(
            abi.encode(OPEN_PACK_TYPEHASH, ripper, packId, nonce, bytes32(0))
        );
        bytes32 domainSeparator = keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH,
                keccak256("PackMachine"),
                keccak256("1"),
                block.chainid,
                address(packMachine)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            operatorPk,
            keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash))
        );

        usdc.mint(ripper, PRICE);
        vm.startPrank(ripper);
        usdc.approve(address(packMachine), PRICE);
        packMachine.openPack(ripper, packId, abi.encodePacked(r, s, v));
        vm.stopPrank();

        uint256[] memory words = new uint256[](1);
        words[0] = uint256(keccak256(abi.encodePacked(nextRequestId)));
        coordinator.fulfillRandomWords(
            address(vrfRouter),
            nextRequestId++,
            words
        );
    }

    function _approvePool() internal {
        vm.prank(ripper);
        assetNFT.setApprovalForAll(address(pool), true);
    }

    function _sell(uint256 tokenId) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(ripper);
        vm.prank(ripper);
        pool.buyback(tokenId);
        paid = usdc.balanceOf(ripper) - before;
    }

    function _coreSize(uint8 tier) internal view returns (uint256) {
        return packMachine.getPackTierPoolSize(CORE, tier);
    }

    function _eliteSize(uint8 tier) internal view returns (uint256) {
        return packMachine.getPackTierPoolSize(ELITE, tier);
    }

    // =========================================================================
    // Tier overwrite
    // =========================================================================

    /// @notice Base tx 0xbaa27907...8767a: a card that is Base in the pricier pack and
    ///         Common in the cheap one came back Common in both after a sell-back.
    function test_Hold_tierOverwrite_baseTierSurvivesBuyback() public {
        uint256 tokenId = _depositCard(_packs(CORE, ELITE), _tiers(1, 0));
        _rip(CORE);
        assertEq(assetNFT.ownerOf(tokenId), ripper);
        _approvePool();
        // Machines deployed before the fix in PackMachine write any tier above 0 over a
        // remembered Base tier, so the pool must pass 0 for a card the machine remembers.
        vm.expectCall(
            address(packMachine),
            abi.encodeCall(
                packMachine.depositFromPool,
                (_ids(tokenId), _tiers(0), address(pool))
            )
        );
        _sell(tokenId);

        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertEq(packMachine.getPackTokenTier(tokenId, CORE), 1);
        assertEq(packMachine.getPackTokenTier(tokenId, ELITE), 0);
        assertEq(_eliteSize(0), 1);
        assertEq(_eliteSize(1), 0);
    }

    /// @notice The same bug at its root: whatever tier a depositor passes, the machine keeps
    ///         the tiers it remembers. AssetLendingPool deposits through this path too.
    function test_Hold_tierOverwrite_machineKeepsRememberedTiers() public {
        uint256 tokenId = _depositCard(_packs(CORE, ELITE), _tiers(1, 0));
        _rip(CORE);
        vm.prank(ripper);
        assetNFT.transferFrom(ripper, address(pool), tokenId);

        vm.startPrank(address(pool));
        assetNFT.approve(address(packMachine), tokenId);
        packMachine.depositFromPool(_ids(tokenId), _tiers(3), address(pool));
        vm.stopPrank();

        assertEq(packMachine.getPackTokenTier(tokenId, CORE), 1);
        assertEq(packMachine.getPackTokenTier(tokenId, ELITE), 0);
    }

    // =========================================================================
    // Hold and release
    // =========================================================================

    uint32 internal constant HOLD = 5 minutes;

    event TokenHeld(
        uint256 indexed tokenId,
        address indexed sourcePackMachine,
        uint256 releaseAt
    );
    event TokenRedeposited(
        uint256 indexed tokenId,
        address indexed sourcePackMachine,
        uint8 tier
    );

    function _setHold(uint32 duration) internal {
        vm.prank(operator);
        pool.setHoldDuration(duration);
    }

    function _setMinimum(uint8 tier, uint16 minimum) internal {
        uint16[6] memory minimums;
        minimums[tier] = minimum;
        vm.prank(operator);
        pool.setDefaultTierMinimums(minimums);
    }

    function _release(uint256 tokenId) internal returns (bool) {
        return pool.releaseHeld(_ids(tokenId))[0];
    }

    function _isHeld(uint256 tokenId) internal view returns (bool held) {
        (held, ) = pool.getHold(tokenId);
    }

    /// @dev Win a card that sits in the given packs, then fill the packs up behind it, so
    ///      each tier has `others` cards while the ripper holds this one.
    function _winThenStock(
        uint256[] memory packIds,
        uint8[] memory tiers,
        uint256 others
    ) internal returns (uint256 tokenId) {
        tokenId = _depositCard(packIds, tiers);
        _rip(packIds[0]);
        assertEq(assetNFT.ownerOf(tokenId), ripper);
        for (uint256 i; i < others; ++i) _depositCard(packIds, tiers);
        _approvePool();
    }

    function test_Hold_sellerPaidAtOnceAndCardInNoPack() public {
        uint256 tokenId = _winThenStock(_packs(CORE, ELITE), _tiers(1, 0), 2);
        _setHold(HOLD);

        vm.expectEmit(address(pool));
        emit TokenHeld(tokenId, address(packMachine), block.timestamp + HOLD);
        uint256 paid = _sell(tokenId);

        assertEq(paid, (FMV * DEFAULT_BPS) / 10_000);
        assertEq(assetNFT.ownerOf(tokenId), address(pool));
        assertFalse(packMachine.isInCustody(tokenId));
        assertEq(_coreSize(1), 2);
        assertEq(_eliteSize(0), 2);
        assertEq(packMachine.getPackAvailable(CORE), 2);
        assertEq(packMachine.getPackAvailable(ELITE), 2);

        (bool held, uint256 releaseAt) = pool.getHold(tokenId);
        assertTrue(held);
        assertEq(releaseAt, block.timestamp + HOLD);
        (uint256[] memory ids, uint64[] memory heldAt) = pool.getHeldTokens();
        assertEq(ids.length, 1);
        assertEq(ids[0], tokenId);
        assertEq(heldAt[0], block.timestamp);
    }

    function test_Hold_releasedAtFiveMinutesAndNotBefore() public {
        uint256 tokenId = _winThenStock(_packs(CORE, ELITE), _tiers(1, 0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        uint256 soldAt = block.timestamp;

        vm.warp(soldAt + HOLD - 1);
        assertFalse(_release(tokenId));
        assertEq(assetNFT.ownerOf(tokenId), address(pool));

        vm.warp(soldAt + HOLD);
        vm.expectEmit(address(pool));
        emit TokenRedeposited(tokenId, address(packMachine), 1);
        vm.prank(makeAddr("anyone"));
        assertTrue(_release(tokenId));

        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertEq(packMachine.getPackTokenTier(tokenId, CORE), 1);
        assertEq(packMachine.getPackTokenTier(tokenId, ELITE), 0);
        assertEq(_coreSize(1), 3);
        assertEq(_eliteSize(0), 3);
        assertFalse(_isHeld(tokenId));
        (uint256[] memory ids, ) = pool.getHeldTokens();
        assertEq(ids.length, 0);

        assertFalse(_release(tokenId)); // a second release is a no-op
    }

    function test_Hold_releasedCardCanBeWonAndSoldAgain() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 0);
        uint256 other = _depositCard(_packs(CORE), _tiers(0));
        _setHold(HOLD);
        _sell(tokenId);
        vm.warp(block.timestamp + HOLD);
        _release(tokenId);

        _rip(CORE);
        _rip(CORE);
        assertEq(assetNFT.ownerOf(tokenId), ripper);
        assertEq(assetNFT.ownerOf(other), ripper);
        _depositCard(_packs(CORE), _tiers(0));
        _sell(tokenId);
        (, uint256 releaseAt) = pool.getHold(tokenId);
        assertEq(releaseAt, block.timestamp + HOLD);
    }

    /// @notice Batch and Rip Battle sell-backs send one buyback per card.
    function test_Hold_severalSellBacksInARow() public {
        uint256[] memory won = new uint256[](3);
        for (uint256 i; i < 3; ++i) {
            won[i] = _depositCard(_packs(CORE), _tiers(0));
            _rip(CORE);
        }
        _stockCore(0, 2);
        _approvePool();
        _setHold(HOLD);
        _setMinimum(0, 2);

        for (uint256 i; i < 3; ++i) _sell(won[i]);
        for (uint256 i; i < 3; ++i) assertTrue(_isHeld(won[i]));

        vm.warp(block.timestamp + HOLD);
        bool[] memory released = pool.releaseHeld(won);
        for (uint256 i; i < 3; ++i) assertTrue(released[i]);
        assertEq(_coreSize(0), 5);
    }

    function test_Hold_offByDefault() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 3);
        _sell(tokenId);
        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertFalse(_isHeld(tokenId));
    }

    // =========================================================================
    // Minimums
    // =========================================================================

    function test_Hold_skippedBelowMinimum() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _setMinimum(0, 3);
        _sell(tokenId);
        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertEq(_coreSize(0), 3);
        assertFalse(_isHeld(tokenId));
    }

    function test_Hold_appliesAtAndAboveMinimum() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 3);
        _setHold(HOLD);
        _setMinimum(0, 3);
        _sell(tokenId);
        assertTrue(_isHeld(tokenId));
    }

    function test_Hold_neverEmptiesATierWithoutAMinimum() public {
        for (uint8 tier; tier < 6; ++tier) {
            uint256 tokenId = _winThenStock(_packs(CORE), _tiers(tier), 0);
            _setHold(HOLD);
            _sell(tokenId);
            assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
            assertEq(_coreSize(tier), 1);
            _rip(CORE); // empty the pack again for the next tier
        }
    }

    function test_Hold_skippedWhenOnlyOneSharedPackIsShort() public {
        uint256 tokenId = _winThenStock(_packs(CORE, ELITE), _tiers(0, 3), 1);
        _stockCore(0, 5);
        _setHold(HOLD);
        uint16[6] memory minimums;
        minimums[3] = 2;
        vm.prank(operator);
        pool.setPackTierMinimums(address(packMachine), ELITE, minimums);

        _sell(tokenId);
        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertEq(_eliteSize(3), 2);
    }

    function test_Hold_ignoresPacksOffSale() public {
        uint256 tokenId = _winThenStock(_packs(CORE, ELITE), _tiers(0, 3), 0);
        _stockCore(0, 2);
        _setHold(HOLD);

        vm.prank(operator);
        packRegistry.setPackActive(address(packMachine), ELITE, false);
        _sell(tokenId);
        assertTrue(_isHeld(tokenId));

        // Back on sale with an empty tier: the card is needed there now.
        vm.prank(operator);
        packRegistry.setPackActive(address(packMachine), ELITE, true);
        assertTrue(_release(tokenId));
        assertEq(_eliteSize(3), 1);
    }

    function test_Hold_ignoresStoppedPacks() public {
        uint256 tokenId = _winThenStock(_packs(CORE, ELITE), _tiers(0, 3), 0);
        _stockCore(0, 2);
        _setHold(HOLD);
        vm.prank(operator);
        packRegistry.stopPack(address(packMachine), ELITE);
        _sell(tokenId);
        assertTrue(_isHeld(tokenId));
    }

    function test_Hold_releasedEarlyWhenTierRunsShort() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 1);
        _setHold(HOLD);
        _sell(tokenId);
        assertFalse(_release(tokenId));

        _rip(CORE);
        assertEq(_coreSize(0), 0);
        assertTrue(_release(tokenId));
        assertEq(_coreSize(0), 1);
        assertFalse(_isHeld(tokenId));
    }

    // =========================================================================
    // Settings
    // =========================================================================

    function test_Hold_turningItOffFreesHeldCards() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        assertFalse(_release(tokenId));
        _setHold(0);
        assertTrue(_release(tokenId));
    }

    function test_Hold_packMinimumsOverrideAndClear() public {
        uint16[6] memory defaults = [uint16(20), 20, 0, 0, 0, 0];
        uint16[6] memory own = [uint16(5), 0, 0, 0, 0, 1];
        address machine = address(packMachine);
        vm.startPrank(operator);
        pool.setDefaultTierMinimums(defaults);
        pool.setPackTierMinimums(machine, ELITE, own);
        vm.stopPrank();

        (uint16[6] memory got, bool isOverride) = pool.getTierMinimums(
            machine,
            ELITE
        );
        assertTrue(isOverride);
        for (uint256 i; i < 6; ++i) assertEq(got[i], own[i]);
        (got, isOverride) = pool.getTierMinimums(machine, CORE);
        assertFalse(isOverride);
        for (uint256 i; i < 6; ++i) assertEq(got[i], defaults[i]);

        vm.prank(operator);
        pool.clearPackTierMinimums(machine, ELITE);
        (got, isOverride) = pool.getTierMinimums(machine, ELITE);
        assertFalse(isOverride);
        for (uint256 i; i < 6; ++i) assertEq(got[i], defaults[i]);
        got = pool.getDefaultTierMinimums();
        for (uint256 i; i < 6; ++i) assertEq(got[i], defaults[i]);
    }

    function test_Hold_settersNeedOperatorRole() public {
        uint16[6] memory minimums;
        address machine = address(packMachine);
        vm.startPrank(ripper);
        vm.expectRevert();
        pool.setHoldDuration(HOLD);
        vm.expectRevert();
        pool.setDefaultTierMinimums(minimums);
        vm.expectRevert();
        pool.setPackTierMinimums(machine, CORE, minimums);
        vm.expectRevert();
        pool.clearPackTierMinimums(machine, CORE);
        vm.stopPrank();
    }

    function test_Hold_settersRejectBadValues() public {
        uint16[6] memory minimums;
        vm.startPrank(operator);
        pool.setHoldDuration(1 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                BuybackPool.BuybackPool__HoldTooLong.selector,
                uint32(1 days) + 1,
                uint32(1 days)
            )
        );
        pool.setHoldDuration(uint32(1 days) + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                BuybackPool.BuybackPool__UnknownPack.selector,
                address(packMachine),
                2
            )
        );
        pool.setPackTierMinimums(address(packMachine), 2, minimums);
        vm.stopPrank();
    }

    function test_Hold_releaseBatchIsCapped() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                BuybackPool.BuybackPool__BatchTooLarge.selector,
                51,
                50
            )
        );
        pool.releaseHeld(new uint256[](51));
    }

    // =========================================================================
    // Incidents
    // =========================================================================

    function test_Hold_trialDepositIsInternalOnly() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.expectRevert(BuybackPool.BuybackPool__OnlySelf.selector);
        vm.prank(admin);
        pool.redepositUnlessHoldable(tokenId);
    }

    function test_Hold_releaseWorksWhilePaused() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.prank(admin);
        pool.pause();
        vm.warp(block.timestamp + HOLD);
        assertTrue(_release(tokenId));
    }

    function test_Hold_rescueEndsTheHold() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.prank(admin);
        pool.rescueNFT(tokenId, admin);
        assertEq(assetNFT.ownerOf(tokenId), admin);
        assertFalse(_isHeld(tokenId));
        vm.warp(block.timestamp + HOLD);
        assertFalse(_release(tokenId));
    }

    /// @notice If the check cannot run, the sale still goes through and the card goes
    ///         straight back, as with holds off.
    function test_Hold_brokenCheckNeverBlocksASale() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        vm.mockCallRevert(
            address(packRegistry),
            abi.encodeWithSelector(packRegistry.isPackActive.selector),
            "down"
        );
        assertGt(_sell(tokenId), 0);
        assertEq(assetNFT.ownerOf(tokenId), address(packMachine));
        assertFalse(_isHeld(tokenId));
    }

    /// @notice One card that cannot go back must be visible as a failure, and stay held.
    function test_Hold_failingDepositRevertsAndKeepsTheHold() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.warp(block.timestamp + HOLD);
        vm.mockCallRevert(
            address(packMachine),
            abi.encodeWithSelector(packMachine.depositFromPool.selector),
            "down"
        );
        vm.expectRevert(bytes("down"));
        pool.releaseHeld(_ids(tokenId));
        assertTrue(_isHeld(tokenId));
    }

    /// @notice Too little gas must fail the release, never report success without it: an
    ///         `eth_estimateGas` settles on the lowest gas at which the call succeeds.
    function test_Hold_earlyReleaseNeverSucceedsWithoutReleasing() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 1);
        _setHold(HOLD);
        _sell(tokenId);
        _rip(CORE); // the tier is empty now, so the held card is needed

        uint256 state = vm.snapshotState();
        uint256 succeeded;
        for (
            uint256 gasLimit = 50_000;
            gasLimit <= 1_500_000;
            gasLimit += 5_000
        ) {
            try pool.releaseHeld{gas: gasLimit}(_ids(tokenId)) returns (
                bool[] memory released
            ) {
                assertTrue(released[0], "succeeded without releasing");
                ++succeeded;
            } catch {}
            vm.revertToState(state);
        }
        assertGt(succeeded, 0);
    }

    /// @notice A check that breaks during an early release is a visible failure, and the
    ///         card stays held. Once its hold is over it goes back without the check.
    function test_Hold_brokenCheckFailsAnEarlyRelease() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.mockCallRevert(
            address(packRegistry),
            abi.encodeWithSelector(packRegistry.isPackActive.selector),
            "down"
        );
        vm.expectRevert(bytes("down"));
        pool.releaseHeld(_ids(tokenId));
        assertTrue(_isHeld(tokenId));

        vm.warp(block.timestamp + HOLD);
        assertTrue(_release(tokenId));
    }

    /// @notice A card that left the pool without its hold ending (a rollback to an older
    ///         implementation and a rescue there) leaves an entry an operator can clear.
    function test_Hold_staleHoldCanBeCleared() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);

        vm.expectRevert(
            abi.encodeWithSelector(
                BuybackPool.BuybackPool__HoldNotStale.selector,
                tokenId
            )
        );
        vm.prank(operator);
        pool.clearStaleHold(tokenId);

        vm.prank(address(pool));
        assetNFT.transferFrom(address(pool), admin, tokenId);
        assertTrue(_isHeld(tokenId));

        vm.expectRevert();
        vm.prank(ripper);
        pool.clearStaleHold(tokenId);

        vm.prank(operator);
        pool.clearStaleHold(tokenId);
        assertFalse(_isHeld(tokenId));
        vm.warp(block.timestamp + HOLD);
        assertFalse(_release(tokenId));
        assertEq(assetNFT.ownerOf(tokenId), admin);
    }

    function test_Hold_staleHoldOfABurnedCardCanBeCleared() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(0), 2);
        _setHold(HOLD);
        _sell(tokenId);
        vm.mockCallRevert(
            address(assetNFT),
            abi.encodeCall(assetNFT.ownerOf, (tokenId)),
            abi.encodeWithSignature("OwnerQueryForNonexistentToken()")
        );
        vm.prank(operator);
        pool.clearStaleHold(tokenId);
        assertFalse(_isHeld(tokenId));
    }

    function test_Hold_clearStaleHoldNeedsAHeldCard() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                BuybackPool.BuybackPool__HoldNotStale.selector,
                1
            )
        );
        vm.prank(operator);
        pool.clearStaleHold(1);
    }

    // =========================================================================
    // Tiers with no record on the machine
    // =========================================================================

    /// @notice A card taken out of every pack while it was with a user has no tier left on
    ///         the machine, so it goes into pack 0 at the tier it was won at.
    function test_Hold_cardWithoutEligibilityUsesTheRecordedTier() public {
        uint256 tokenId = _winThenStock(_packs(CORE), _tiers(4), 1);
        vm.mockCall(
            address(packMachine),
            abi.encodeWithSelector(
                packMachine.getTokenEligibility.selector,
                tokenId
            ),
            abi.encode(uint256(0))
        );
        vm.expectCall(
            address(packMachine),
            abi.encodeCall(
                packMachine.depositFromPool,
                (_ids(tokenId), _tiers(4), address(pool))
            )
        );
        _sell(tokenId);
    }

    // =========================================================================
    // Random sequences
    // =========================================================================

    uint256 internal constant CARDS = 8;
    uint256 internal constant PAYOUT = (FMV * DEFAULT_BPS) / 10_000;

    /// @notice Any order of rips, sales, releases, waits and setting changes keeps every
    ///         card in exactly one place, at its own tiers, and pays every seller in full.
    function testFuzz_Hold_randomSequences(uint256 seed) public {
        // Cards 1 to 8: all in Core at Base or Common, the even ones also in Elite.
        for (uint256 i = 1; i <= CARDS; ++i) {
            if (i % 2 == 0)
                _depositCard(_packs(CORE, ELITE), _tiers(_coreTier(i), 0));
            else _depositCard(_packs(CORE), _tiers(_coreTier(i)));
        }
        _approvePool();
        _setHold(HOLD);

        for (uint256 step; step < 24; ++step) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 action = seed % 8;
            uint256 pick = ((seed >> 8) % CARDS) + 1;
            if (action < 2) {
                if (_coreSize(0) + _coreSize(1) > 0) _rip(CORE);
            } else if (action < 4) {
                _sellFrom(pick);
            } else if (action < 6) {
                _releaseAll((seed >> 32) % 3_000_000);
            } else if (action == 6) {
                vm.warp(block.timestamp + ((seed >> 32) % (2 * HOLD)));
            } else {
                _setHold(uint32((seed >> 32) % 3) * HOLD);
                _setMinimum(uint8((seed >> 40) % 2), uint16((seed >> 48) % 4));
            }
            _checkCards();
        }

        // Nothing is ever stuck: once every hold is over, all held cards go back.
        vm.warp(block.timestamp + 1 days);
        _releaseAll(type(uint256).max);
        (uint256[] memory left, ) = pool.getHeldTokens();
        assertEq(left.length, 0);
        _checkCards();
    }

    function _coreTier(uint256 tokenId) internal pure returns (uint8) {
        return tokenId % 4 < 2 ? 0 : 1;
    }

    /// @dev Sell the first card the ripper owns, counting up from `start`.
    function _sellFrom(uint256 start) internal {
        for (uint256 i; i < CARDS; ++i) {
            uint256 tokenId = ((start - 1 + i) % CARDS) + 1;
            if (assetNFT.ownerOf(tokenId) != ripper) continue;
            usdc.mint(address(pool), PAYOUT);
            uint256 poolBefore = usdc.balanceOf(address(pool));
            assertEq(_sell(tokenId), PAYOUT);
            assertEq(poolBefore - usdc.balanceOf(address(pool)), PAYOUT);
            return;
        }
    }

    /// @dev Release every held card. If the call succeeds with `gasLimit`, it must have
    ///      released the same cards as it does with plenty of gas.
    function _releaseAll(uint256 gasLimit) internal {
        (uint256[] memory held, ) = pool.getHeldTokens();
        uint256 state = vm.snapshotState();
        bool[] memory expected = pool.releaseHeld(held);
        if (gasLimit == type(uint256).max) return;
        vm.revertToState(state);
        try pool.releaseHeld{gas: gasLimit}(held) returns (
            bool[] memory released
        ) {
            for (uint256 i; i < held.length; ++i)
                assertEq(released[i], expected[i]);
        } catch {}
    }

    function _checkCards() internal view {
        uint256 inCore;
        uint256 inElite;
        for (uint256 id = 1; id <= CARDS; ++id) {
            address owner = assetNFT.ownerOf(id);
            assertEq(_isHeld(id), owner == address(pool));
            if (owner != address(packMachine)) {
                assertTrue(owner == address(pool) || owner == ripper);
                continue;
            }
            ++inCore;
            assertEq(packMachine.getPackTokenTier(id, CORE), _coreTier(id));
            if (id % 2 == 0) {
                ++inElite;
                assertEq(packMachine.getPackTokenTier(id, ELITE), 0);
            }
        }
        assertEq(_coreSize(0) + _coreSize(1), inCore);
        assertEq(_eliteSize(0), inElite);
    }
}
