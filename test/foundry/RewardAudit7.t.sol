// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/ERC20CompetitiveRewardModule.sol";
import "../../contracts/Configuration.sol";
import "../../contracts/test/TestERC20.sol";

/**
 * Second audit round (2026-12), upstream GYSR reward modules:
 * A3-01 frequent updates dropped the rounding remainder of unlocked rewards in the friendly module;
 * A3-02 a funding whose end does not fit in uint64 froze the pool forever.
 */
contract RewardAudit7Test is Test {
    TestToken token;
    Configuration config;

    uint256 constant USDC_FUND = 10_000e6; // a 6-decimal reward token, 10,000 over 30 days
    uint256 constant STAKED_SHARES = 100_000e18 * 1e6; // 100k 18-decimal tokens in an ERC20 staking module

    function setUp() public {
        vm.warp(1_700_000_000);
        token = new TestToken();
        config = new Configuration();
    }

    function _frm() internal returns (ERC20FriendlyRewardModule m) {
        m = new ERC20FriendlyRewardModule(address(token), 1e18, 0, address(config), address(this));
    }

    function _runDay(bool spamUpdates) internal returns (uint256 paid) {
        ERC20FriendlyRewardModule m = _frm();
        token.approve(address(m), USDC_FUND);
        m.fund(USDC_FUND, 30 days);
        bytes32 acct = bytes32(uint256(1));
        address user = address(0xBEEF);
        m.stake(acct, user, STAKED_SHARES, "");
        uint256 end = block.timestamp + 1 days;
        if (spamUpdates) {
            while (block.timestamp + 12 <= end) {
                vm.warp(block.timestamp + 12);
                m.update(bytes32(0), address(0), ""); // Pool.update is open to anyone
            }
        }
        vm.warp(end);
        uint256 before = token.balanceOf(user);
        m.unstake(acct, user, user, STAKED_SHARES, "");
        paid = token.balanceOf(user) - before;
    }

    function test_A3_01_updateSpamDoesNotBurnRewards() public {
        uint256 paidNormal = _runDay(false);
        uint256 paidSpammed = _runDay(true);
        assertApproxEqRel(paidNormal, USDC_FUND / 30, 1e15); // the last remainder stays in rewardDust for the next staker
        emit log_named_uint("paid, normal", paidNormal);
        emit log_named_uint("paid, update every 12 s", paidSpammed);
        assertApproxEqAbs(paidSpammed, paidNormal, 1);
    }

    function test_A3_02_fundingEndBeyondUint64Rejected() public {
        ERC20FriendlyRewardModule f = _frm();
        ERC20CompetitiveRewardModule c =
            new ERC20CompetitiveRewardModule(address(token), 0, 0, 0, address(config), address(this));
        token.approve(address(f), 1e18);
        token.approve(address(c), 1e18);
        vm.expectRevert(bytes("rm4"));
        f.fund(1e18, type(uint64).max);
        vm.expectRevert(bytes("rm4"));
        c.fund(1e18, type(uint64).max);
        vm.expectRevert(bytes("rm4"));
        f.fund(1e18, uint256(type(uint64).max) + 1); // was silently truncated to 0
        // a very long but valid funding still works, and the pool keeps working
        bytes32 acct = bytes32(uint256(1));
        f.stake(acct, address(1), 1e6, "");
        f.fund(1e18, 1000 * 365 days);
        vm.warp(block.timestamp + 1);
        f.unstake(acct, address(1), address(1), 1e6, "");
    }
}
