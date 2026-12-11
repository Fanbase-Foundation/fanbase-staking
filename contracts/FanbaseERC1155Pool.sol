// SPDX-License-Identifier: MIT
// Fanbase staking pool for chosen ids of an ERC-1155 collection. The creator lists the ids
// at creation, ids of equal value; every unit of a listed id is one share.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import "./FanbaseStakingPool.sol";

contract FanbaseERC1155Pool is FanbaseStakingPool, IERC1155Receiver {
    uint256 public constant MAX_IDS = 100;

    IERC1155 public stakingToken;
    uint256[] internal allowedIds;
    mapping(uint256 => bool) public isAllowedId;
    mapping(address => mapping(uint256 => uint256)) public staked;

    function initialize(
        address owner_,
        address stakingToken_,
        uint256[] calldata ids,
        address rewardToken_,
        uint256 rewardsDuration_,
        uint256 vestingStart_,
        uint256 vestingPeriod_
    ) external initializer {
        require(stakingToken_.code.length > 0, "FSP: stake not a contract");
        require(ids.length > 0 && ids.length <= MAX_IDS, "FSP: bad id list");
        _initPool(owner_, rewardToken_, rewardsDuration_, vestingStart_, vestingPeriod_);
        stakingToken = IERC1155(stakingToken_);
        for (uint256 i; i < ids.length; ++i) {
            require(!isAllowedId[ids[i]], "FSP: duplicate id");
            isAllowedId[ids[i]] = true;
            allowedIds.push(ids[i]);
        }
    }

    function getAllowedIds() external view returns (uint256[] memory) {
        return allowedIds;
    }

    function stake(uint256[] calldata ids, uint256[] calldata amounts) external nonReentrant {
        require(ids.length == amounts.length, "FSP: length mismatch");
        _update();
        uint256 total;
        for (uint256 i; i < ids.length; ++i) {
            (uint256 id, uint256 amount) = (ids[i], amounts[i]);
            require(isAllowedId[id], "FSP: id not allowed");
            uint256 before = stakingToken.balanceOf(address(this), id);
            stakingToken.safeTransferFrom(msg.sender, address(this), id, amount, "");
            require(stakingToken.balanceOf(address(this), id) - before == amount, "FSP: not received");
            staked[msg.sender][id] += amount;
            total += amount;
        }
        _addShares(msg.sender, total);
    }

    function unstake(uint256[] calldata ids, uint256[] calldata amounts) external nonReentrant {
        require(ids.length == amounts.length, "FSP: length mismatch");
        _update();
        uint256 total;
        for (uint256 i; i < ids.length; ++i) {
            require(staked[msg.sender][ids[i]] >= amounts[i], "FSP: more than staked");
            staked[msg.sender][ids[i]] -= amounts[i];
            total += amounts[i];
        }
        _removeShares(msg.sender, total);
        for (uint256 i; i < ids.length; ++i) {
            stakingToken.safeTransferFrom(address(this), msg.sender, ids[i], amounts[i], "");
        }
    }

    /// @dev accepts only transfers the pool started itself in stake()
    function onERC1155Received(address operator, address, uint256, uint256, bytes calldata)
        external
        view
        returns (bytes4)
    {
        require(msg.sender == address(stakingToken) && operator == address(this), "FSP: direct transfer");
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert("FSP: direct transfer");
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}
