// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import "../../contracts/FanbaseStakingFactory.sol";

contract Token is ERC20 {
    uint8 internal dec;

    constructor(uint8 d) ERC20("T", "T") {
        dec = d;
    }

    function decimals() public view override returns (uint8) {
        return dec;
    }

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }
}

/// takes 10% of every transfer
contract FeeToken is Token(18) {
    function _transfer(address from, address to, uint256 v) internal override {
        uint256 fee = v / 10;
        super._transfer(from, address(0xdead), fee);
        super._transfer(from, to, v - fee);
    }
}

/// can be paused by anyone, like a reward token whose issuer froze transfers
contract PausableToken is Token(18) {
    bool public paused;

    function pause() external {
        paused = true;
    }

    function _beforeTokenTransfer(address, address, uint256) internal view override {
        require(!paused, "paused");
    }
}

contract Nft721 is ERC721("N", "N") {
    function mint(address to, uint256 id) external {
        _mint(to, id);
    }
}

/// a broken collection: transferFrom does nothing
contract FakeNft721 is Nft721 {
    function transferFrom(address, address, uint256) public pure override {}
}

contract Nft1155 is ERC1155("") {
    function mint(address to, uint256 id, uint256 v) external {
        _mint(to, id, v, "");
    }
}

abstract contract StakingBase is Test {
    uint256 constant FEE = 300; // 3%
    address immutable ADMIN = makeAddr("ADMIN");
    address immutable TREASURY = makeAddr("TREASURY");
    address immutable CREATOR = makeAddr("CREATOR");
    address immutable ALICE = makeAddr("ALICE");
    address immutable BOB = makeAddr("BOB");

    FanbaseStakingFactory factory;

    function _factory() internal {
        factory = new FanbaseStakingFactory(
            ADMIN,
            address(new FanbaseERC20Pool()),
            address(new FanbaseERC721Pool()),
            address(new FanbaseERC1155Pool()),
            TREASURY,
            FEE
        );
    }

    function _fund(FanbaseStakingPool pool, Token reward, uint256 amount, uint256 duration) internal {
        reward.mint(CREATOR, amount);
        vm.startPrank(CREATOR);
        reward.approve(address(pool), amount);
        assertEq(duration, pool.rewardsDuration()); // fixed at creation, as in Synthetix
        pool.fund(amount);
        vm.stopPrank();
    }

    function _claim(FanbaseStakingPool pool, address who) internal {
        vm.prank(who);
        pool.claim();
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = a;
        r[1] = b;
    }
}

contract FanbaseStakingFactoryTest is StakingBase {
    Token stake;
    Token reward;

    function setUp() external {
        _factory();
        stake = new Token(18);
        reward = new Token(18);
    }

    function test_createPools() external {
        vm.startPrank(CREATOR);
        address p20 = factory.createERC20Pool(address(stake), address(reward), 30 days, 0, 0, "WFNB pool");
        address p721 = factory.createERC721Pool(address(new Nft721()), address(reward), 30 days, 0.5e18, 7 days, "Cards");
        address p1155 = factory.createERC1155Pool(address(new Nft1155()), _ids(1, 2), address(reward), 30 days, 0, 0, "Tickets");
        vm.stopPrank();

        assertEq(factory.poolCount(), 3);
        assertTrue(factory.isPool(p20) && factory.isPool(p721) && factory.isPool(p1155));
        assertEq(FanbaseStakingPool(p20).owner(), CREATOR);
        assertEq(FanbaseStakingPool(p20).factory(), address(factory));
        assertEq(FanbaseStakingPool(p721).vestingPeriod(), 7 days);
        assertEq(FanbaseERC1155Pool(p1155).getAllowedIds().length, 2);
        assertEq(factory.owner(), ADMIN);
    }

    function test_createdEventCarriesName() external {
        vm.recordLogs();
        vm.prank(CREATOR);
        factory.createERC20Pool(address(stake), address(reward), 30 days, 0, 0, "Fan club");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, , , , , string memory name) = abi.decode(
            logs[logs.length - 1].data,
            (uint8, address, uint256, uint256, uint256, string)
        );
        assertEq(name, "Fan club");
    }

    function test_templatesAndPoolsCannotBeInitializedAgain() external {
        FanbaseERC20Pool t = FanbaseERC20Pool(factory.erc20Template());
        vm.expectRevert("Initializable: contract is already initialized");
        t.initialize(ALICE, address(stake), address(reward), 1 days, 0, 0);

        address p = factory.createERC20Pool(address(stake), address(reward), 1 days, 0, 0, "");
        vm.expectRevert("Initializable: contract is already initialized");
        FanbaseERC20Pool(p).initialize(ALICE, address(stake), address(reward), 1 days, 0, 0);
    }

    function test_createChecks() external {
        vm.expectRevert("FSP: stake not a contract");
        factory.createERC20Pool(ALICE, address(reward), 1 days, 0, 0, "");
        vm.expectRevert("FSP: reward not a contract");
        factory.createERC20Pool(address(stake), ALICE, 1 days, 0, 0, "");
        vm.expectRevert("FSP: vesting too long");
        factory.createERC20Pool(address(stake), address(reward), 1 days, 0, 365 days + 1, "");
        factory.createERC20Pool(address(stake), address(reward), 1 days, 0, 365 days, "");

        address nft = address(new Nft1155());
        vm.expectRevert("FSP: bad id list");
        factory.createERC1155Pool(nft, new uint256[](0), address(reward), 1 days, 0, 0, "");
        vm.expectRevert("FSP: bad id list");
        factory.createERC1155Pool(nft, new uint256[](101), address(reward), 1 days, 0, 0, "");
        vm.expectRevert("FSP: duplicate id");
        factory.createERC1155Pool(nft, _ids(3, 3), address(reward), 1 days, 0, 0, "");
    }

    function test_fundingFee() external {
        (address r, uint256 f) = factory.fundingFeeInfo();
        assertEq(r, TREASURY);
        assertEq(f, FEE);

        vm.prank(CREATOR);
        vm.expectRevert("Ownable: caller is not the owner");
        factory.setFundingFee(CREATOR, 0);

        vm.startPrank(ADMIN);
        vm.expectRevert("FSF: fee too high");
        factory.setFundingFee(TREASURY, 501);
        vm.expectRevert("FSF: zero recipient");
        factory.setFundingFee(address(0), 100);
        factory.setFundingFee(TREASURY, 500);
        factory.setFundingFee(address(0), 0);
        vm.stopPrank();
        (r, f) = factory.fundingFeeInfo();
        assertEq(r, address(0));
        assertEq(f, 0);
    }

    function test_constructorChecks() external {
        address t = address(new FanbaseERC20Pool());
        vm.expectRevert("FSF: template not a contract");
        new FanbaseStakingFactory(ADMIN, t, ALICE, t, TREASURY, FEE);
        vm.expectRevert("FSF: fee too high");
        new FanbaseStakingFactory(ADMIN, t, t, t, TREASURY, 501);
    }
}

contract FanbaseERC20PoolTest is StakingBase {
    Token stake;
    Token reward;
    FanbaseERC20Pool pool;

    function setUp() external {
        _factory();
        stake = new Token(18);
        reward = new Token(18);
        pool = _pool(address(stake), address(reward), 10 days, 0, 0);
    }

    function _pool(address s, address r, uint256 duration, uint256 vestStart, uint256 vestPeriod)
        internal
        returns (FanbaseERC20Pool p)
    {
        vm.prank(CREATOR);
        p = FanbaseERC20Pool(factory.createERC20Pool(s, r, duration, vestStart, vestPeriod, ""));
    }

    function _stake(FanbaseERC20Pool p, address who, uint256 amount) internal {
        Token t = Token(address(p.stakingToken()));
        t.mint(who, amount);
        vm.startPrank(who);
        t.approve(address(p), amount);
        p.stake(amount);
        vm.stopPrank();
    }

    function _unstake(FanbaseERC20Pool p, address who, uint256 amount) internal {
        vm.prank(who);
        p.unstake(amount);
    }

    // ---------- Synthetix reward math ----------

    function test_fundTakesFee() external {
        _fund(pool, reward, 1000e18, 10 days);
        assertEq(reward.balanceOf(TREASURY), 30e18);
        assertEq(reward.balanceOf(address(pool)), 970e18);
        assertEq(pool.rewardRate(), 970e18 / uint256(10 days));
        assertEq(pool.periodFinish(), block.timestamp + 10 days);
    }

    function test_singleStakerGetsEverything() external {
        _stake(pool, ALICE, 100e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(10 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 970e18, 10 days); // the rate is rounded down per second
        skip(1); // claim restaked the shares in this block
        _unstake(pool, ALICE, 100e18);
        assertEq(stake.balanceOf(ALICE), 100e18);
    }

    function test_rewardsSplitByShareAndTime() external {
        _stake(pool, ALICE, 100e18);
        _stake(pool, BOB, 300e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(5 days);
        _unstake(pool, BOB, 300e18); // alice is alone for the second half
        skip(5 days);
        _claim(pool, ALICE);
        _claim(pool, BOB);
        // first half 485 split 1:3, second half 485 to alice
        assertApproxEqAbs(reward.balanceOf(ALICE), 121.25e18 + 485e18, 10 days);
        assertApproxEqAbs(reward.balanceOf(BOB), 363.75e18, 10 days);
    }

    /// as in Synthetix: reward for time with nobody staked stays in the pool
    function test_emptyPoolRewardStaysInPool() external {
        _fund(pool, reward, 1000e18, 10 days);
        skip(4 days); // nobody staked
        _stake(pool, ALICE, 1e18);
        skip(6 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 582e18, 10 days);
        assertApproxEqAbs(reward.balanceOf(address(pool)), 388e18, 10 days);
    }

    function test_refundAddsLeftover() external {
        _stake(pool, ALICE, 1e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(5 days);
        _fund(pool, reward, 1000e18, 10 days); // 485 left + 970 new over 10 days
        skip(10 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 1940e18, 20 days);
    }

    function test_noRewardAfterPeriod() external {
        _stake(pool, ALICE, 1e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(30 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 970e18, 10 days);
        _stake(pool, BOB, 1e18);
        skip(30 days);
        assertEq(pool.earned(BOB), 0);
    }

    /// as in GYSR (frm3): a stake cannot be unstaked or claimed in the block it was made
    function test_sameBlockRedeemRefused() external {
        _stake(pool, ALICE, 1e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(1 days);
        _stake(pool, BOB, 1000e18);
        assertEq(pool.earned(BOB), 0);
        vm.prank(BOB);
        vm.expectRevert("FSP: same block");
        pool.unstake(1000e18);
        vm.prank(BOB);
        vm.expectRevert("FSP: same block");
        pool.claim();
        skip(1);
        _unstake(pool, BOB, 1000e18);
        assertEq(stake.balanceOf(BOB), 1000e18);
    }

    /// as in Synthetix: a new funding spreads the leftover over the same duration fixed at creation,
    /// so the owner cannot squeeze the unpaid reward into a moment when only the owner is staked
    function test_ownerCannotSqueezeSchedule() external {
        _stake(pool, ALICE, 1e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(5 days);
        _stake(pool, CREATOR, 1000e18);
        _fund(pool, reward, 1, 10 days);
        assertEq(pool.periodFinish(), block.timestamp + 10 days);
        skip(1);
        _unstake(pool, CREATOR, 1000e18);
        skip(10 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 970e18, 1e18); // the creator took about 0.05 of it
    }

    function test_earnedMatchesClaim() external {
        _stake(pool, ALICE, 3e18);
        _stake(pool, BOB, 7e18);
        _fund(pool, reward, 1000e18, 10 days);
        skip(3 days);
        uint256 e = pool.earned(ALICE);
        _claim(pool, ALICE);
        assertEq(reward.balanceOf(ALICE), e);
    }

    function test_unstakeWorksWhenRewardTokenIsFrozen() external {
        PausableToken frozen = new PausableToken();
        FanbaseERC20Pool p = _pool(address(stake), address(frozen), 1 days, 0, 0);
        _stake(p, ALICE, 5e18);
        _fund(p, frozen, 100e18, 1 days);
        skip(1 hours);
        frozen.pause();
        vm.prank(ALICE);
        vm.expectRevert("paused");
        p.claim();
        _unstake(p, ALICE, 5e18);
        assertEq(stake.balanceOf(ALICE), 5e18);
        assertGt(p.rewards(ALICE), 0); // kept until the token works again
    }

    function test_cannotUnstakeMoreThanOwnStake() external {
        _stake(pool, ALICE, 10e18);
        _stake(pool, BOB, 10e18);
        vm.prank(ALICE);
        vm.expectRevert("FSP: more than staked");
        pool.unstake(11e18);
        vm.prank(ALICE);
        vm.expectRevert("FSP: zero unstake");
        pool.unstake(0);
        vm.prank(ALICE);
        vm.expectRevert("FSP: zero stake");
        pool.stake(0);
    }

    function test_feeOnTransferStakeCountsReceived() external {
        FeeToken ft = new FeeToken();
        FanbaseERC20Pool p = _pool(address(ft), address(reward), 1 days, 0, 0);
        _stake(p, ALICE, 100e18);
        assertEq(p.shares(ALICE), 90e18);
        skip(1);
        _unstake(p, ALICE, 90e18);
        assertEq(p.totalShares(), 0);
    }

    function test_feeOnTransferRewardCountsReceived() external {
        FeeToken ft = new FeeToken();
        FanbaseERC20Pool p = _pool(address(stake), address(ft), 1 days, 0, 0);
        _stake(p, ALICE, 1e18);
        ft.mint(CREATOR, 1000e18);
        vm.startPrank(CREATOR);
        ft.approve(address(p), 1000e18);
        p.fund(1000e18);
        vm.stopPrank();
        // 900 received, 3% fee = 27 sent out, 2.7 burned by the token on the way
        assertEq(ft.balanceOf(address(p)), 900e18 - 27e18);
        skip(1 days);
        _claim(p, ALICE);
        assertLe(ft.balanceOf(address(p)), 1 days);
    }

    function test_sameTokenStakeAndReward() external {
        FanbaseERC20Pool p = _pool(address(stake), address(stake), 3 days, 0, 0);
        _stake(p, ALICE, 100e18);
        _stake(p, BOB, 50e18);
        _fund(p, stake, 300e18, 3 days);
        skip(1 days);
        _unstake(p, BOB, 50e18);
        skip(3 days);
        _claim(p, ALICE);
        _claim(p, BOB);
        skip(1);
        _unstake(p, ALICE, 100e18);
        assertApproxEqAbs(stake.balanceOf(ALICE) + stake.balanceOf(BOB), 150e18 + 291e18, 3 days);
        assertLe(stake.balanceOf(address(p)), 3 days);
    }

    /// as in Synthetix: the rate is whole units per second, so a reward smaller than the duration pays nothing
    function test_tinyRewardRoundsToZero() external {
        Token whole = new Token(0);
        FanbaseERC20Pool p = _pool(address(stake), address(whole), 30 days, 0, 0);
        _stake(p, ALICE, 1e18);
        _fund(p, whole, 1000, 30 days); // 970 over 2,592,000 seconds
        assertEq(p.rewardRate(), 0);
        skip(30 days);
        assertEq(p.earned(ALICE), 0);
    }

    /// as in Synthetix: reward per share is rounded down at every update; with a 6-decimal reward,
    /// a large stake and a claim every day, 970 USDC pays out 900
    function test_sixDecimalReward() external {
        Token usdc = new Token(6);
        FanbaseERC20Pool p = _pool(address(stake), address(usdc), 100 days, 0, 0);
        _stake(p, ALICE, 1_000_000e18);
        _fund(p, usdc, 1000e6, 100 days);
        for (uint256 i; i < 100; ++i) {
            skip(1 days);
            _claim(p, ALICE);
        }
        // 112 USDC units a second, 9 per share unit a day after rounding: 9e6 a day for 100 days
        assertEq(usdc.balanceOf(ALICE), 900e6);
    }

    function test_onlyOwner() external {
        vm.startPrank(ALICE);
        vm.expectRevert("FSP: not owner");
        pool.fund(1);
        vm.expectRevert("FSP: not owner");
        pool.transferOwnership(ALICE);
        vm.stopPrank();

        vm.prank(CREATOR);
        pool.transferOwnership(ALICE);
        assertEq(pool.owner(), ALICE);
        vm.prank(ALICE);
        vm.expectRevert("FSP: zero owner");
        pool.transferOwnership(address(0));
    }

    function test_fundChecks() external {
        vm.expectRevert("FSP: bad duration");
        _pool(address(stake), address(reward), 0, 0, 0);
        vm.expectRevert("FSP: bad duration");
        _pool(address(stake), address(reward), 5 * 365 days + 1, 0, 0);
        _pool(address(stake), address(reward), 5 * 365 days, 0, 0);
        vm.prank(CREATOR);
        vm.expectRevert("FSP: nothing funded");
        pool.fund(0);
    }

    function test_feeChangeAppliesToExistingPools() external {
        vm.prank(ADMIN);
        factory.setFundingFee(address(0), 0);
        _fund(pool, reward, 1000e18, 10 days);
        assertEq(reward.balanceOf(address(pool)), 1000e18);
    }

    // ---------- GYSR vesting ----------

    /// a stake gets vestingStart at once, growing linearly to 100% over vestingPeriod;
    /// the unvested part goes back to the stakers and a claim restarts the time
    function test_vestingCoefficientGrowsLinearly() external {
        FanbaseERC20Pool p = _pool(address(stake), address(reward), 1 days, 0.25e18, 10 days);
        uint256 t = block.timestamp;
        assertEq(p.vestingCoefficient(t), 0.25e18);
        skip(4 days);
        assertEq(p.vestingCoefficient(t), 0.55e18);
        skip(6 days);
        assertEq(p.vestingCoefficient(t), 1e18);
        skip(1 days);
        assertEq(p.vestingCoefficient(t), 1e18);
    }

    function test_earlyClaimPaysPartAndRestOnlyLater() external {
        FanbaseERC20Pool p = _pool(address(stake), address(reward), 1 days, 0.25e18, 10 days);
        _stake(p, ALICE, 1e18);
        _fund(p, reward, 1000e18, 1 days);
        skip(1 days);
        _claim(p, ALICE); // 32.5% of 970
        assertApproxEqAbs(reward.balanceOf(ALICE), 315.25e18, 1 days);
        assertApproxEqAbs(p.rewardDust(), 654.75e18, 1 days);
        skip(10 days); // the dust goes back to alice, the only staker, at her next claim
        _claim(p, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 970e18, 1 days);
    }

    function test_unvestedGoesToOtherStakers() external {
        FanbaseERC20Pool p = _pool(address(stake), address(reward), 1 days, 0, 10 days);
        _stake(p, ALICE, 1e18);
        _stake(p, BOB, 1e18);
        _fund(p, reward, 1000e18, 1 days);
        skip(1 days);
        _unstake(p, BOB, 1e18); // bob earned 485, 10% vested
        _claim(p, BOB);
        assertApproxEqAbs(reward.balanceOf(BOB), 48.5e18, 1 days);
        skip(10 days);
        _claim(p, ALICE); // her 485 plus bob's unvested 436.5
        assertApproxEqAbs(reward.balanceOf(ALICE), 921.5e18, 1 days);
    }

    function test_unstakeTakesLastStakeFirst() external {
        FanbaseERC20Pool p = _pool(address(stake), address(reward), 1 days, 0, 10 days);
        _stake(p, ALICE, 2e18);
        skip(5 days);
        _stake(p, ALICE, 1e18);
        skip(1);
        _unstake(p, ALICE, 1e18);
        assertEq(p.stakeCount(ALICE), 1);
        FanbaseStakingPool.Stake memory s = p.stakeAt(ALICE, 0);
        assertEq(s.shares, 2e18);
        assertEq(s.timestamp, block.timestamp - 5 days - 1);
        _unstake(p, ALICE, 1e18); // partial
        assertEq(p.stakeAt(ALICE, 0).shares, 1e18);
    }

    function test_claimJoinsStakes() external {
        FanbaseERC20Pool p = _pool(address(stake), address(reward), 1 days, 0, 10 days);
        _stake(p, ALICE, 1e18);
        skip(1 days);
        _stake(p, ALICE, 2e18);
        skip(1);
        _claim(p, ALICE);
        assertEq(p.stakeCount(ALICE), 1);
        assertEq(p.stakeAt(ALICE, 0).shares, 3e18);
        assertEq(p.stakeAt(ALICE, 0).timestamp, block.timestamp);
    }

    function test_vestingChecks() external {
        vm.expectRevert("FSP: bad vesting start");
        _pool(address(stake), address(reward), 1 days, 1e18 + 1, 10 days);
        vm.expectRevert("FSP: vesting too long");
        _pool(address(stake), address(reward), 1 days, 0, 365 days + 1);
        _pool(address(stake), address(reward), 1 days, 1e18, 365 days);
    }
}

contract FanbaseERC721PoolTest is StakingBase {
    Nft721 nft;
    Token reward;
    FanbaseERC721Pool pool;

    function setUp() external {
        _factory();
        nft = new Nft721();
        reward = new Token(18);
        vm.prank(CREATOR);
        pool = FanbaseERC721Pool(factory.createERC721Pool(address(nft), address(reward), 1 days, 0, 0, ""));
        for (uint256 i = 1; i <= 3; ++i) nft.mint(ALICE, i);
        nft.mint(BOB, 4);
        vm.prank(ALICE);
        nft.setApprovalForAll(address(pool), true);
        vm.prank(BOB);
        nft.setApprovalForAll(address(pool), true);
    }

    function test_stakeAndUnstake() external {
        vm.prank(ALICE);
        pool.stake(_ids(1, 2));
        vm.prank(BOB);
        pool.stake(_ids(4));
        assertEq(pool.shares(ALICE), 2);
        assertEq(pool.totalShares(), 3);
        assertEq(pool.stakedBy(1), ALICE);
        assertEq(nft.ownerOf(1), address(pool));

        _fund(pool, reward, 300e18, 1 days);
        skip(1 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 194e18, 2 days); // the rate is rounded down per second

        skip(1); // claim restaked the shares in this block
        vm.prank(ALICE);
        pool.unstake(_ids(2));
        assertEq(nft.ownerOf(2), ALICE);
        assertEq(pool.shares(ALICE), 1);
    }

    function test_cannotUnstakeOthersToken() external {
        vm.prank(ALICE);
        pool.stake(_ids(1, 2));
        vm.prank(BOB);
        pool.stake(_ids(4));
        skip(1);
        vm.prank(BOB);
        vm.expectRevert("FSP: not your token");
        pool.unstake(_ids(1));
        vm.prank(ALICE);
        vm.expectRevert("FSP: not your token");
        pool.unstake(_ids(1, 1));
    }

    function test_cannotStakeOthersToken() external {
        vm.prank(BOB);
        vm.expectRevert("ERC721: transfer from incorrect owner");
        pool.stake(_ids(1));
    }

    function test_brokenCollectionRejected() external {
        FakeNft721 fake = new FakeNft721();
        fake.mint(ALICE, 1);
        vm.prank(CREATOR);
        FanbaseERC721Pool p = FanbaseERC721Pool(factory.createERC721Pool(address(fake), address(reward), 1 days, 0, 0, ""));
        vm.prank(ALICE);
        vm.expectRevert("FSP: not received");
        p.stake(_ids(1));
    }

    function test_emptyListReverts() external {
        vm.prank(ALICE);
        vm.expectRevert("FSP: zero stake");
        pool.stake(new uint256[](0));
    }
}

contract FanbaseERC1155PoolTest is StakingBase {
    Nft1155 nft;
    Token reward;
    FanbaseERC1155Pool pool;

    function setUp() external {
        _factory();
        nft = new Nft1155();
        reward = new Token(18);
        vm.prank(CREATOR);
        pool = FanbaseERC1155Pool(factory.createERC1155Pool(address(nft), _ids(1, 2), address(reward), 1 days, 0, 0, ""));
        nft.mint(ALICE, 1, 10);
        nft.mint(ALICE, 2, 10);
        nft.mint(ALICE, 3, 10);
        vm.prank(ALICE);
        nft.setApprovalForAll(address(pool), true);
    }

    function test_stakeAndUnstake() external {
        vm.prank(ALICE);
        pool.stake(_ids(1, 2), _ids(3, 5));
        assertEq(pool.shares(ALICE), 8);
        assertEq(pool.staked(ALICE, 2), 5);
        assertEq(nft.balanceOf(address(pool), 1), 3);

        skip(1);
        vm.prank(ALICE);
        pool.unstake(_ids(2), _ids(5));
        assertEq(nft.balanceOf(ALICE, 2), 10);
        assertEq(pool.shares(ALICE), 3);
    }

    function test_onlyListedIds() external {
        vm.prank(ALICE);
        vm.expectRevert("FSP: id not allowed");
        pool.stake(_ids(3), _ids(1));
    }

    function test_directTransfersRejected() external {
        vm.startPrank(ALICE);
        vm.expectRevert("FSP: direct transfer");
        nft.safeTransferFrom(ALICE, address(pool), 1, 1, "");
        vm.expectRevert("FSP: direct transfer");
        nft.safeBatchTransferFrom(ALICE, address(pool), _ids(1), _ids(1), "");
        vm.stopPrank();
    }

    function test_unstakeLimits() external {
        vm.prank(ALICE);
        pool.stake(_ids(1), _ids(3));
        vm.prank(ALICE);
        vm.expectRevert("FSP: more than staked");
        pool.unstake(_ids(1), _ids(4));
        vm.prank(ALICE);
        vm.expectRevert("FSP: length mismatch");
        pool.unstake(_ids(1), _ids(1, 1));
        vm.prank(BOB);
        vm.expectRevert("FSP: more than staked");
        pool.unstake(_ids(1), _ids(1));
    }

    function test_rewards() external {
        vm.prank(ALICE);
        pool.stake(_ids(1), _ids(4));
        _fund(pool, reward, 100e18, 1 days);
        skip(1 days);
        _claim(pool, ALICE);
        assertApproxEqAbs(reward.balanceOf(ALICE), 97e18, 1 days); // the rate is rounded down per second
    }
}

/// random stake, unstake, claim, fund and time on a pool where the stake and the reward are the same token
contract PoolHandler is Test {
    FanbaseERC20Pool public pool;
    Token public token;
    address public creator;
    address[3] public users;

    constructor(FanbaseERC20Pool pool_, Token token_, address creator_) {
        pool = pool_;
        token = token_;
        creator = creator_;
        users = [makeAddr("u0"), makeAddr("u1"), makeAddr("u2")];
        for (uint256 i; i < 3; ++i) {
            vm.prank(users[i]);
            token.approve(address(pool), type(uint256).max);
        }
        vm.prank(creator);
        token.approve(address(pool), type(uint256).max);
    }

    function stake(uint256 u, uint256 amount) external {
        address who = users[u % 3];
        amount = bound(amount, 1, 1e27);
        token.mint(who, amount);
        vm.prank(who);
        pool.stake(amount);
    }

    function unstake(uint256 u, uint256 amount) external {
        address who = users[u % 3];
        uint256 s = pool.shares(who);
        if (s == 0) return;
        skip(1); // a stake cannot be redeemed in its own block
        vm.prank(who);
        pool.unstake(bound(amount, 1, s));
    }

    function claim(uint256 u) external {
        skip(1); // a stake cannot be redeemed in its own block
        vm.prank(users[u % 3]);
        pool.claim();
    }

    function fund(uint256 amount) external {
        amount = bound(amount, 1e6, 1e27);
        token.mint(creator, amount);
        vm.prank(creator);
        pool.fund(amount);
    }

    function warp(uint256 s) external {
        skip(bound(s, 1, 10 days));
    }
}

/**
 * S1, S2, S9: the pool always holds every stake plus every reward it owes or still has to hand out.
 */
contract FanbaseStakingInvariantsTest is StakingBase {
    PoolHandler handler;
    FanbaseERC20Pool pool;
    Token token;

    function setUp() external {
        _factory();
        token = new Token(18);
        vm.prank(CREATOR);
        pool = FanbaseERC20Pool(factory.createERC20Pool(address(token), address(token), 3 days, 0.2e18, 3 days, ""));
        handler = new PoolHandler(pool, token, CREATOR);
        targetContract(address(handler));
    }

    /// the pool holds every stake plus everything it owes: kept rewards, the full (not yet vested)
    /// reward of every stake, unvested reward waiting for a staker, and the rest of the period
    function invariant_solvent() external view {
        uint256 rps = pool.rewardPerShare();
        uint256 owed;
        for (uint256 i; i < 3; ++i) {
            address u = handler.users(i);
            owed += pool.rewards(u);
            for (uint256 j; j < pool.stakeCount(u); ++j) {
                FanbaseStakingPool.Stake memory st = pool.stakeAt(u, j);
                owed += ((rps - st.rewardTally) * st.shares) / 1e18;
            }
        }
        if (pool.totalShares() == 0) owed += pool.rewardDust();
        if (block.timestamp < pool.periodFinish()) {
            owed += (pool.periodFinish() - block.timestamp) * pool.rewardRate();
        }
        assertGe(token.balanceOf(address(pool)), pool.totalShares() + owed);
    }

    /// every user's shares are exactly the sum of their stakes
    function invariant_stakesAddUp() external view {
        for (uint256 i; i < 3; ++i) {
            address u = handler.users(i);
            uint256 sum;
            for (uint256 j; j < pool.stakeCount(u); ++j) sum += pool.stakeAt(u, j).shares;
            assertEq(sum, pool.shares(u));
        }
    }

    function invariant_sharesAddUp() external view {
        uint256 sum;
        for (uint256 i; i < 3; ++i) sum += pool.shares(handler.users(i));
        assertEq(sum, pool.totalShares());
    }
}
