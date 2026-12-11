// SPDX-License-Identifier: MIT
// Fanbase staking pool for an ERC-20 token (WFNB, an LP token or any other).
// One staked unit is one share. The stake is counted by what the pool really received.
pragma solidity 0.8.18;

import "./FanbaseStakingPool.sol";

contract FanbaseERC20Pool is FanbaseStakingPool {
    using SafeERC20 for IERC20;

    IERC20 public stakingToken;

    function initialize(
        address owner_,
        address stakingToken_,
        address rewardToken_,
        uint256 rewardsDuration_,
        uint256 vestingStart_,
        uint256 vestingPeriod_
    ) external initializer {
        require(stakingToken_.code.length > 0, "FSP: stake not a contract");
        _initPool(owner_, rewardToken_, rewardsDuration_, vestingStart_, vestingPeriod_);
        stakingToken = IERC20(stakingToken_);
    }

    function stake(uint256 amount) external nonReentrant {
        _update();
        uint256 before = stakingToken.balanceOf(address(this));
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        _addShares(msg.sender, stakingToken.balanceOf(address(this)) - before);
    }

    function unstake(uint256 amount) external nonReentrant {
        _update();
        _removeShares(msg.sender, amount);
        stakingToken.safeTransfer(msg.sender, amount);
    }
}
