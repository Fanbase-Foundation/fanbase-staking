// SPDX-License-Identifier: MIT
// Fanbase staking pool for an ERC-721 collection. Every NFT of the collection is one share.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "./FanbaseStakingPool.sol";

contract FanbaseERC721Pool is FanbaseStakingPool {
    IERC721 public stakingToken;
    mapping(uint256 => address) public stakedBy;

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
        stakingToken = IERC721(stakingToken_);
    }

    function stake(uint256[] calldata tokenIds) external nonReentrant {
        _update();
        for (uint256 i; i < tokenIds.length; ++i) {
            uint256 id = tokenIds[i];
            stakingToken.transferFrom(msg.sender, address(this), id);
            require(stakingToken.ownerOf(id) == address(this), "FSP: not received");
            stakedBy[id] = msg.sender;
        }
        _addShares(msg.sender, tokenIds.length);
    }

    function unstake(uint256[] calldata tokenIds) external nonReentrant {
        _update();
        _removeShares(msg.sender, tokenIds.length);
        for (uint256 i; i < tokenIds.length; ++i) {
            uint256 id = tokenIds[i];
            require(stakedBy[id] == msg.sender, "FSP: not your token");
            delete stakedBy[id];
            stakingToken.transferFrom(address(this), msg.sender, id);
        }
    }
}
