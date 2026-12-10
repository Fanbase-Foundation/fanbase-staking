// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/Configuration.sol";
import "../../contracts/test/TestERC20.sol";

/**
 * SC-05: a split unstake with a non-integer GYSR bonus left a "phantom"
 * weighted share in totalStakingShares after every staker had left.
 * Rewards unlocked while the pool was empty then went to nobody and
 * stayed in the module forever.
 */
contract FriendlyPhantomSharesTest is Test {
    ERC20FriendlyRewardModule module;
    TestToken token;

    bytes32 constant ALICE = bytes32(uint256(0xA11CE));
    bytes32 constant BOB = bytes32(uint256(0xB0B));
    address constant alice = address(0xA11CE);
    address constant bob = address(0xB0B);

    uint256 constant FUNDING = 1000e18;
    uint256 constant SHARES = 100e24 + 7;

    function setUp() public {
        vm.warp(1_700_000_000);
        token = new TestToken();
        Configuration config = new Configuration();
        // full vesting from the start: no vesting penalty, rewards depend only on shares
        module = new ERC20FriendlyRewardModule(
            address(token),
            1e18,
            0,
            address(config),
            address(this)
        );
        token.approve(address(module), FUNDING);
        module.fund(FUNDING, 100 days);
    }

    function _splitUnstakeWithGysr(uint256 first) internal {
        module.stake(ALICE, alice, SHARES, abi.encode(uint256(1e18)));
        vm.warp(block.timestamp + 1);
        module.unstake(ALICE, alice, alice, first, "");
        module.unstake(ALICE, alice, alice, SHARES - first, "");
    }

    function test_noPhantomSharesAfterAllStakersLeave() public {
        _splitUnstakeWithGysr(SHARES / 3);
        assertEq(module.totalRawStakingShares(), 0);
        assertEq(module.totalStakingShares(), 0, "phantom weighted shares");
    }

    function testFuzz_noPhantomShares(uint256 first) public {
        first = bound(first, 1, SHARES - 1);
        _splitUnstakeWithGysr(first);
        assertEq(module.totalStakingShares(), 0, "phantom weighted shares");
    }

    function test_idleRewardsGoToNextStaker() public {
        _splitUnstakeWithGysr(SHARES / 3);

        // nobody staked for 48 days
        vm.warp(block.timestamp + 48 days);

        // Bob stakes without GYSR and stays past the end of the funding
        module.stake(BOB, bob, 1e24, "");
        vm.warp(block.timestamp + 60 days);
        module.unstake(BOB, bob, bob, 1e24, "");

        // everything Alice did not earn must reach Bob; nothing stays locked
        uint256 paid = token.balanceOf(alice) + token.balanceOf(bob);
        assertApproxEqAbs(paid, FUNDING, 1e6, "rewards stuck in module");
        assertEq(module.totalLocked(), 0);
    }
}
