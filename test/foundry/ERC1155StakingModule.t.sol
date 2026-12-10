// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import "@openzeppelin/contracts/token/ERC1155/utils/ERC1155Holder.sol";

import "../../contracts/Configuration.sol";
import "../../contracts/GeyserToken.sol";
import "../../contracts/PoolFactory.sol";
import "../../contracts/Pool.sol";
import "../../contracts/ERC1155StakingModule.sol";
import "../../contracts/ERC1155StakingModuleFactory.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/ERC20FriendlyRewardModuleFactory.sol";
import "../../contracts/ERC20CompetitiveRewardModule.sol";
import "../../contracts/ERC20CompetitiveRewardModuleFactory.sol";
import "../../contracts/test/TestERC20.sol";

contract MultiToken is ERC1155 {
    constructor() ERC1155("") {}

    function mint(address to, uint256 id, uint256 amount) external {
        _mint(to, id, amount, "");
    }
}

/// receives ERC1155 like a smart wallet would
contract Holder is ERC1155Holder {}

/**
 * Tests for the new ERC1155 staking module. Each old finding of the
 * Fanbase ERC1155 module (F-01..F-04) has a test that shows it cannot
 * happen here.
 */
contract ERC1155StakingModuleTest is Test {
    PoolFactory poolFactory;
    ERC1155StakingModuleFactory stakingFactory;
    ERC20FriendlyRewardModuleFactory friendlyFactory;
    ERC20CompetitiveRewardModuleFactory competitiveFactory;
    MultiToken nft;
    TestToken reward;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address attacker = makeAddr("attacker");

    uint256 constant FUNDING = 1000e18;

    function setUp() public {
        vm.warp(1_700_000_000);
        Configuration config = new Configuration();
        GeyserToken gysr = new GeyserToken();
        poolFactory = new PoolFactory(address(gysr), address(config));
        stakingFactory = new ERC1155StakingModuleFactory();
        friendlyFactory = new ERC20FriendlyRewardModuleFactory();
        competitiveFactory = new ERC20CompetitiveRewardModuleFactory();
        poolFactory.setWhitelist(address(stakingFactory), 1);
        poolFactory.setWhitelist(address(friendlyFactory), 2);
        poolFactory.setWhitelist(address(competitiveFactory), 2);

        nft = new MultiToken();
        reward = new TestToken();
        nft.mint(alice, 1, 10);
        nft.mint(alice, 2, 10);
        nft.mint(bob, 1, 10);
    }

    // ---------- helpers ----------

    function _ids3() internal pure returns (uint256[] memory a) {
        a = new uint256[](3);
        (a[0], a[1], a[2]) = (1, 2, 3);
    }

    function _friendlyPool() internal returns (Pool pool, ERC1155StakingModule sm) {
        pool = Pool(
            poolFactory.create(
                address(stakingFactory),
                address(friendlyFactory),
                abi.encode(address(nft), _ids3()),
                abi.encode(address(reward), uint256(1e18), uint256(0))
            )
        );
        sm = ERC1155StakingModule(pool.stakingModule());
        _fund(pool);
    }

    function _competitivePool() internal returns (Pool pool, ERC1155StakingModule sm) {
        pool = Pool(
            poolFactory.create(
                address(stakingFactory),
                address(competitiveFactory),
                abi.encode(address(nft), _ids3()),
                abi.encode(address(reward), uint256(1e18), uint256(1e18), uint256(0))
            )
        );
        sm = ERC1155StakingModule(pool.stakingModule());
        _fund(pool);
    }

    function _fund(Pool pool) internal {
        address rm = pool.rewardModule();
        reward.approve(rm, FUNDING);
        ERC20FriendlyRewardModule(rm).fund(FUNDING, 10 days);
    }

    function _stake(Pool pool, address user, uint256 id, uint256 amount) internal {
        vm.startPrank(user);
        nft.setApprovalForAll(pool.stakingModule(), true);
        pool.stake(amount, abi.encode(id), "");
        vm.stopPrank();
    }

    function _unstake(Pool pool, address user, uint256 id, uint256 amount) internal {
        vm.prank(user);
        pool.unstake(amount, abi.encode(id), "");
    }

    // ---------- F-01: token id is read from stakingdata ----------

    function test_F01_eachIdStakedAndReturnedCorrectly() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        _stake(pool, alice, 1, 4);
        _stake(pool, alice, 2, 7);

        assertEq(sm.staked(alice, 1), 4);
        assertEq(sm.staked(alice, 2), 7);
        assertEq(sm.counts(alice), 11);
        assertEq(nft.balanceOf(address(sm), 1), 4);
        assertEq(nft.balanceOf(address(sm), 2), 7);

        vm.warp(block.timestamp + 1 days);
        _unstake(pool, alice, 2, 7);
        _unstake(pool, alice, 1, 4);

        assertEq(nft.balanceOf(alice, 1), 10);
        assertEq(nft.balanceOf(alice, 2), 10);
        assertEq(sm.counts(alice), 0);
        assertEq(sm.totalStaked(), 0);
    }

    function test_F01_cannotUnstakeIdNotStaked() public {
        (Pool pool, ) = _friendlyPool();
        _stake(pool, alice, 1, 4);
        vm.warp(block.timestamp + 1);
        vm.prank(alice);
        vm.expectRevert(bytes("smo7"));
        pool.unstake(4, abi.encode(uint256(2)), "");
    }

    function test_F01_badStakingdataRejected() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        vm.startPrank(alice);
        nft.setApprovalForAll(address(sm), true);
        vm.expectRevert(bytes("smo3"));
        pool.stake(1, "", "");
        vm.expectRevert(bytes("smo3"));
        pool.stake(1, abi.encode(uint256(1), uint256(2)), "");
        vm.stopPrank();
    }

    // ---------- F-02: no forged deposits, no theft ----------

    function test_F02_directHookCallRejected() public {
        (, ERC1155StakingModule sm) = _friendlyPool();
        vm.prank(attacker);
        vm.expectRevert(bytes("smo10"));
        sm.onERC1155Received(attacker, attacker, 1, 100, "");

        uint256[] memory a = new uint256[](1);
        vm.prank(attacker);
        vm.expectRevert(bytes("smo12"));
        sm.onERC1155BatchReceived(attacker, attacker, a, a, "");
    }

    function test_F02_plainTransferToModuleRejected() public {
        (, ERC1155StakingModule sm) = _friendlyPool();
        vm.prank(alice);
        vm.expectRevert(bytes("smo11"));
        nft.safeTransferFrom(alice, address(sm), 1, 1, "");

        uint256[] memory ids = new uint256[](1);
        uint256[] memory amts = new uint256[](1);
        ids[0] = 1;
        amts[0] = 1;
        vm.prank(alice);
        vm.expectRevert(bytes("smo12"));
        nft.safeBatchTransferFrom(alice, address(sm), ids, amts, "");
    }

    function test_F02_cannotTakeOtherUsersTokens() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        _stake(pool, alice, 1, 10);
        _stake(pool, bob, 1, 10);
        vm.warp(block.timestamp + 1);

        // attacker staked nothing
        vm.prank(attacker);
        vm.expectRevert(bytes("smo7"));
        pool.unstake(1, abi.encode(uint256(1)), "");

        // bob cannot take more than his own 10
        vm.prank(bob);
        vm.expectRevert(bytes("smo7"));
        pool.unstake(11, abi.encode(uint256(1)), "");

        // module calls are owner-only
        vm.prank(attacker);
        vm.expectRevert(bytes("oc1"));
        sm.unstake(alice, 10, abi.encode(uint256(1)));
    }

    // ---------- F-03: real shares, real custody, rewards paid ----------

    function test_F03_stakeWithoutTokensOrApprovalReverts() public {
        (Pool pool, ) = _friendlyPool();
        // no approval
        vm.prank(alice);
        vm.expectRevert(bytes("ERC1155: caller is not token owner or approved"));
        pool.stake(1, abi.encode(uint256(1)), "");
        // approval but no balance
        _approve(pool, attacker);
        vm.prank(attacker);
        vm.expectRevert(bytes("ERC1155: insufficient balance for transfer"));
        pool.stake(1, abi.encode(uint256(1)), "");
    }

    function _approve(Pool pool, address user) internal {
        address module = pool.stakingModule();
        vm.prank(user);
        nft.setApprovalForAll(module, true);
    }

    function test_F03_sharesAndRewardsPaid() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        _stake(pool, alice, 1, 3);
        _stake(pool, bob, 1, 1);
        assertEq(sm.SHARES_PER_TOKEN(), 1e6);

        vm.warp(block.timestamp + 20 days);
        _unstake(pool, alice, 1, 3);
        _unstake(pool, bob, 1, 1);

        // 3:1 split of the whole funding
        assertApproxEqRel(reward.balanceOf(alice), 750e18, 1e12);
        assertApproxEqRel(reward.balanceOf(bob), 250e18, 1e12);
    }

    function test_claimBoundedByOwnStake() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        _stake(pool, alice, 1, 3);
        vm.warp(block.timestamp + 1);
        vm.prank(alice);
        vm.expectRevert(bytes("smo9"));
        pool.claim(4, "", "");
        // the module itself refuses too, whoever owns the pool
        vm.prank(address(pool));
        vm.expectRevert(bytes("smo9"));
        sm.claim(alice, 4, "");
    }

    // ---------- F-04: competitive pool unstakes and claims ----------

    function test_F04_competitivePoolUnstakeAndClaimWork() public {
        (Pool pool, ) = _competitivePool();
        _stake(pool, alice, 1, 5);
        vm.warp(block.timestamp + 5 days);

        vm.prank(alice);
        pool.claim(5, "", "");
        uint256 claimed = reward.balanceOf(alice);
        assertGt(claimed, 0);

        vm.warp(block.timestamp + 10 days);
        _unstake(pool, alice, 1, 5);
        assertEq(nft.balanceOf(alice, 1), 10);
        assertApproxEqRel(reward.balanceOf(alice), FUNDING, 1e12);
    }

    // ---------- receivers, factory ----------

    function test_unstakeToContractWallet() public {
        (Pool pool, ) = _friendlyPool();
        Holder h = new Holder();
        nft.mint(address(h), 1, 2);
        _stake(pool, address(h), 1, 2);
        vm.warp(block.timestamp + 1);
        _unstake(pool, address(h), 1, 2);
        assertEq(nft.balanceOf(address(h), 1), 2);
    }

    function test_factoryRejectsNonERC1155AndBadData() public {
        vm.expectRevert();
        stakingFactory.createModule(address(0), abi.encode(address(reward), _ids3()));
        vm.expectRevert(bytes("smof1"));
        stakingFactory.createModule(address(0), "");
        vm.expectRevert(bytes("smof1"));
        stakingFactory.createModule(address(0), abi.encode(address(nft)));
    }

    // ---------- second audit round: A-01 total cap, A-02 id allowlist ----------

    function test_A02_onlyListedIdsCanBeStaked() public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        assertEq(sm.ids().length, 3);
        assertTrue(sm.allowedIds(2));
        assertFalse(sm.allowedIds(4));
        // a cheap or freshly minted id outside the list cannot enter the pool
        nft.mint(attacker, 4, 1000);
        vm.prank(attacker);
        nft.setApprovalForAll(address(sm), true);
        vm.prank(attacker);
        vm.expectRevert(bytes("smo15"));
        pool.stake(1000, abi.encode(uint256(4)), "");
        // listed ids still work
        _stake(pool, alice, 2, 5);
        assertEq(sm.staked(alice, 2), 5);
    }

    function test_A02_idListValidated() public {
        uint256[] memory none = new uint256[](0);
        vm.expectRevert(bytes("smof1")); // the factory already sees there is no id
        stakingFactory.createModule(address(0), abi.encode(address(nft), none));
        uint256[] memory dup = new uint256[](2);
        (dup[0], dup[1]) = (5, 5);
        vm.expectRevert(bytes("smo14"));
        stakingFactory.createModule(address(0), abi.encode(address(nft), dup));
        uint256[] memory many = new uint256[](101);
        for (uint256 i; i < 101; ++i) many[i] = i;
        vm.expectRevert(bytes("smo13"));
        stakingFactory.createModule(address(0), abi.encode(address(nft), many));
        many = new uint256[](100);
        for (uint256 i; i < 100; ++i) many[i] = i;
        ERC1155StakingModule m = ERC1155StakingModule(
            stakingFactory.createModule(address(0), abi.encode(address(nft), many))
        );
        assertTrue(m.allowedIds(99));
    }

    function test_A01_hugeStakeRejectedAndPoolKeepsWorking() public {
        (Pool pool, ERC1155StakingModule sm) = _competitivePool();
        _stake(pool, alice, 1, 5);
        uint256 cap = sm.MAX_TOTAL_STAKED();
        nft.mint(attacker, 1, 1e70);
        vm.prank(attacker);
        nft.setApprovalForAll(address(sm), true);
        vm.prank(attacker);
        vm.expectRevert(bytes("smo16"));
        pool.stake(cap, abi.encode(uint256(1)), "");
        // the cap itself is fine and the pool keeps working for a long time
        vm.prank(attacker);
        pool.stake(cap - 5, abi.encode(uint256(1)), "");
        vm.warp(block.timestamp + 3650 days);
        _unstake(pool, alice, 1, 5);
        assertEq(nft.balanceOf(alice, 1), 10);
        vm.prank(attacker);
        pool.unstake(cap - 5, abi.encode(uint256(1)), "");
    }

    function test_supportsReceiverInterface() public {
        (, ERC1155StakingModule sm) = _friendlyPool();
        assertTrue(sm.supportsInterface(type(IERC1155Receiver).interfaceId));
        assertTrue(sm.supportsInterface(type(IERC165).interfaceId));
    }

    // ---------- accounting stays consistent ----------

    function testFuzz_accountingMatchesCustody(uint8[16] memory ops) public {
        (Pool pool, ERC1155StakingModule sm) = _friendlyPool();
        nft.mint(bob, 2, 10);
        _approve(pool, alice);
        _approve(pool, bob);

        for (uint256 i; i < ops.length; ++i) {
            address user = ops[i] & 1 == 0 ? alice : bob;
            uint256 id = (ops[i] >> 1) & 1 == 0 ? 1 : 2;
            uint256 amt = ((ops[i] >> 2) % 3) + 1;
            vm.warp(block.timestamp + 1);
            if ((ops[i] >> 4) & 1 == 0) {
                if (nft.balanceOf(user, id) >= amt) {
                    vm.prank(user);
                    pool.stake(amt, abi.encode(id), "");
                }
            } else if (sm.staked(user, id) >= amt) {
                vm.prank(user);
                pool.unstake(amt, abi.encode(id), "");
            }
            assertEq(
                sm.totalStaked(),
                nft.balanceOf(address(sm), 1) + nft.balanceOf(address(sm), 2)
            );
            assertEq(sm.counts(alice), sm.staked(alice, 1) + sm.staked(alice, 2));
            assertEq(sm.counts(bob), sm.staked(bob, 1) + sm.staked(bob, 2));
            assertEq(sm.totalStaked(), sm.counts(alice) + sm.counts(bob));
            assertEq(nft.balanceOf(alice, 1) + sm.staked(alice, 1), 10);
            assertEq(nft.balanceOf(bob, 2) + sm.staked(bob, 2), 10);
        }
    }
}
