// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";

import "../../contracts/Configuration.sol";
import "../../contracts/PoolFactory.sol";
import "../../contracts/Pool.sol";
import "../../contracts/ERC1155StakingModule.sol";
import "../../contracts/ERC1155StakingModuleFactory.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/ERC20FriendlyRewardModuleFactory.sol";
import "../../contracts/test/TestERC20.sol";

contract InvNft is ERC1155 {
    constructor() ERC1155("") {}

    function mint(address to, uint256 id, uint256 amount) external {
        _mint(to, id, amount, "");
    }
}

/// random stake / unstake / claim with and without the WFNB bonus, by three users on three ids
contract StakingHandler is Test {
    Pool public pool;
    ERC1155StakingModule public sm;
    ERC20FriendlyRewardModule public rm;
    InvNft public nft;
    TestToken public wfnb;
    address[3] public users;

    constructor(Pool pool_, InvNft nft_, TestToken wfnb_) {
        pool = pool_;
        sm = ERC1155StakingModule(pool.stakingModule());
        rm = ERC20FriendlyRewardModule(pool.rewardModule());
        nft = nft_;
        wfnb = wfnb_;
        users = [makeAddr("s0"), makeAddr("s1"), makeAddr("s2")];
    }

    function setUpUsers() external {
        for (uint256 i; i < 3; ++i) {
            for (uint256 id = 1; id <= 3; ++id) nft.mint(users[i], id, 50);
            vm.startPrank(users[i]);
            nft.setApprovalForAll(address(sm), true);
            wfnb.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function stake(uint256 u, uint256 id, uint256 n, uint256 bonus) external {
        address who = users[u % 3];
        id = (id % 3) + 1;
        n = bound(n, 1, 10);
        if (nft.balanceOf(who, id) < n) return;
        bonus = bound(bonus, 0, 5e18);
        if (wfnb.balanceOf(who) < bonus) bonus = 0;
        vm.prank(who);
        pool.stake(n, abi.encode(id), bonus > 0 ? abi.encode(bonus) : bytes(""));
    }

    function unstake(uint256 u, uint256 id, uint256 n) external {
        address who = users[u % 3];
        id = (id % 3) + 1;
        uint256 s = sm.staked(who, id);
        if (s == 0) return;
        n = bound(n, 1, s);
        vm.prank(who);
        pool.unstake(n, abi.encode(id), "");
    }

    function claim(uint256 u, uint256 n) external {
        address who = users[u % 3];
        uint256 c = sm.counts(who);
        if (c == 0) return;
        n = bound(n, 1, c);
        vm.prank(who);
        pool.claim(n, "", "");
    }

    function warp(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1, 2 days));
    }

    /// every user leaves completely
    function exitAll() external {
        for (uint256 i; i < 3; ++i) {
            for (uint256 id = 1; id <= 3; ++id) {
                uint256 s = sm.staked(users[i], id);
                if (s > 0) {
                    vm.prank(users[i]);
                    pool.unstake(s, abi.encode(id), "");
                }
            }
        }
    }
}

/**
 * ERC1155 pool with friendly rewards (the Fanbase NFT staking set-up):
 * - the module holds exactly the staked tokens and its books add up;
 * - reward shares match staked units;
 * - rewards paid never exceed the funding;
 * - after any history every staker can leave, also after the funding has ended.
 */
contract StakingInvariantsTest is Test {
    function _ids3() internal pure returns (uint256[] memory a) {
        a = new uint256[](3);
        (a[0], a[1], a[2]) = (1, 2, 3);
    }

    uint256 constant FUNDING = 10_000e18;

    StakingHandler handler;
    Pool pool;
    ERC1155StakingModule sm;
    ERC20FriendlyRewardModule rm;
    InvNft nft;
    TestToken wfnb;
    address treasury = makeAddr("treasury");

    function setUp() external {
        vm.warp(1_700_000_000);
        Configuration config = new Configuration();
        wfnb = new TestToken();
        config.setAddressUint96(keccak256("gysr.core.pool.spend.fee"), treasury, 0.2e18);
        PoolFactory pf = new PoolFactory(address(wfnb), address(config));
        ERC1155StakingModuleFactory sf = new ERC1155StakingModuleFactory();
        ERC20FriendlyRewardModuleFactory rf = new ERC20FriendlyRewardModuleFactory();
        pf.setWhitelist(address(sf), 1);
        pf.setWhitelist(address(rf), 2);

        nft = new InvNft();
        pool = Pool(
            pf.create(
                address(sf),
                address(rf),
                abi.encode(address(nft), _ids3()),
                // vesting: 20% at start, full after 7 days
                abi.encode(address(wfnb), uint256(0.2e18), uint256(7 days))
            )
        );
        sm = ERC1155StakingModule(pool.stakingModule());
        rm = ERC20FriendlyRewardModule(pool.rewardModule());
        wfnb.approve(address(rm), FUNDING);
        rm.fund(FUNDING, 30 days);

        handler = new StakingHandler(pool, nft, wfnb);
        handler.setUpUsers();
        for (uint256 i; i < 3; ++i) wfnb.transfer(handler.users(i), 100e18);
        targetContract(address(handler));
        bytes4[] memory sel = new bytes4[](4);
        sel[0] = StakingHandler.stake.selector;
        sel[1] = StakingHandler.unstake.selector;
        sel[2] = StakingHandler.claim.selector;
        sel[3] = StakingHandler.warp.selector;
        targetSelector(FuzzSelector(address(handler), sel));
    }

    function _paid() internal view returns (uint256 paid) {
        // users started with 100 WFNB each; anything above came from rewards (minus bonus spent)
        uint256 inUsers;
        for (uint256 i; i < 3; ++i) inUsers += wfnb.balanceOf(handler.users(i));
        uint256 bonusHeld = wfnb.balanceOf(address(pool)) + wfnb.balanceOf(treasury);
        paid = inUsers + bonusHeld - 300e18;
    }

    function invariant_custodyAndBooks() external {
        uint256 held;
        uint256 counted;
        for (uint256 id = 1; id <= 3; ++id) held += nft.balanceOf(address(sm), id);
        for (uint256 i; i < 3; ++i) {
            address u = handler.users(i);
            uint256 perUser;
            for (uint256 id = 1; id <= 3; ++id) perUser += sm.staked(u, id);
            assertEq(sm.counts(u), perUser);
            counted += perUser;
        }
        assertEq(held, sm.totalStaked());
        assertEq(counted, sm.totalStaked());
        assertEq(rm.totalRawStakingShares(), sm.totalStaked() * sm.SHARES_PER_TOKEN());
    }

    function invariant_rewardsNeverExceedFunding() external {
        assertLe(_paid(), FUNDING);
        assertEq(wfnb.balanceOf(address(rm)) + _paid(), FUNDING);
    }

    function afterInvariant() external {
        vm.warp(block.timestamp + 60 days);
        handler.exitAll();
        assertEq(sm.totalStaked(), 0);
        assertEq(rm.totalStakingShares(), 0);
        assertLe(_paid(), FUNDING);
    }
}
