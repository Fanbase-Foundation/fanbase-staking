// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/Configuration.sol";
import "../../contracts/test/TestERC20.sol";

/**
 * SC-07: the reward of a stake was computed from its raw shares and bonus,
 * while the pool total holds the rounded-down weighted shares. The payout
 * could exceed what was unlocked, so after the funding had fully unlocked the
 * last unstake reverted and staked NFTs stayed in the module.
 */
contract FriendlyRoundingOverpayTest is Test {
    ERC20FriendlyRewardModule module;
    TestToken token;

    uint256 constant FUNDING = 1000e18;

    function setUp() public {
        vm.warp(1_700_000_000);
        token = new TestToken();
        module = new ERC20FriendlyRewardModule(
            address(token),
            1e18,
            0,
            address(new Configuration()),
            address(this)
        );
        token.approve(address(module), FUNDING);
        module.fund(FUNDING, 10 days);
    }

    function _acct(uint256 i) internal pure returns (bytes32) {
        return bytes32(i + 1);
    }

    function _user(uint256 i) internal pure returns (address) {
        return address(uint160(i + 1));
    }

    function test_nftSizedStakeWithBonusCanLeaveAfterFundingEnds() public {
        // 10 NFTs in an ERC1155/ERC721 module = 1e7 shares
        module.stake(_acct(0), _user(0), 1e7, abi.encode(uint256(10e18)));
        vm.warp(block.timestamp + 20 days);
        module.unstake(_acct(0), _user(0), _user(0), 1e7, "");
        assertLe(token.balanceOf(_user(0)), FUNDING);
        assertApproxEqRel(token.balanceOf(_user(0)), FUNDING, 1e12);
    }

    function testFuzz_everyoneCanLeaveAndPayoutNeverExceedsFunding(
        uint64[3] memory shares,
        uint64[3] memory gysr,
        uint16 splitBps
    ) public {
        for (uint256 i; i < 3; ++i) {
            uint256 s = bound(shares[i], 1e6, 1e12); // 1 to 1e6 NFTs
            module.stake(_acct(i), _user(i), s, abi.encode(uint256(bound(gysr[i], 0, 100e18))));
            shares[i] = uint64(s);
        }
        vm.warp(block.timestamp + 20 days);

        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            uint256 part = (uint256(shares[i]) * bound(splitBps, 0, 9999)) / 10000;
            if (part > 0) module.unstake(_acct(i), _user(i), _user(i), part, "");
            module.unstake(_acct(i), _user(i), _user(i), shares[i] - part, "");
            paid += token.balanceOf(_user(i));
        }
        assertLe(paid, FUNDING, "paid more than funded");
        assertEq(module.totalStakingShares(), 0);
        assertEq(module.totalRawStakingShares(), 0);
    }
}
