// SPDX-License-Identifier: MIT
// Fanbase staking factory: anyone creates a pool as a clone (OpenZeppelin Clones, EIP-1167)
// of one of three templates. The owner (the Timelock) sets the funding fee, nothing else.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/proxy/Clones.sol";
import "./IFanbaseStakingFactory.sol";
import "./FanbaseERC20Pool.sol";
import "./FanbaseERC721Pool.sol";
import "./FanbaseERC1155Pool.sol";

contract FanbaseStakingFactory is IFanbaseStakingFactory, Ownable {
    enum Kind {
        ERC20,
        ERC721,
        ERC1155
    }

    uint256 public constant MAX_FUNDING_FEE = 500; // 5%, per 10000

    // templates; storage, not immutable, so that the deployed code matches the build
    address public erc20Template;
    address public erc721Template;
    address public erc1155Template;

    address internal feeRecipient;
    uint256 internal fundingFee;

    address[] public pools;
    mapping(address => bool) public isPool;

    event PoolCreated(
        address indexed pool,
        Kind kind,
        address indexed creator,
        address indexed stakingToken,
        address rewardToken,
        uint256 rewardsDuration,
        uint256 vestingStart,
        uint256 vestingPeriod,
        string name
    );
    event FundingFeeChanged(address indexed recipient, uint256 fee);

    constructor(
        address admin,
        address erc20Template_,
        address erc721Template_,
        address erc1155Template_,
        address feeRecipient_,
        uint256 fundingFee_
    ) {
        require(
            erc20Template_.code.length > 0 && erc721Template_.code.length > 0 && erc1155Template_.code.length > 0,
            "FSF: template not a contract"
        );
        erc20Template = erc20Template_;
        erc721Template = erc721Template_;
        erc1155Template = erc1155Template_;
        _setFundingFee(feeRecipient_, fundingFee_);
        _transferOwnership(admin);
    }

    /// @param rewardsDuration seconds every funding is spread over, fixed for the pool (1 second to 5 years)
    /// @param vestingStart part of the reward a new stake gets at once, of 1e18 (1e18 = no vesting)
    /// @param vestingPeriod seconds until a stake gets its full reward (0 = no vesting)
    /// @param name pool name shown on the site; kept only in the event
    function createERC20Pool(
        address stakingToken,
        address rewardToken,
        uint256 rewardsDuration,
        uint256 vestingStart,
        uint256 vestingPeriod,
        string calldata name
    ) external returns (address pool) {
        pool = _clone(erc20Template);
        FanbaseERC20Pool(pool).initialize(msg.sender, stakingToken, rewardToken, rewardsDuration, vestingStart, vestingPeriod);
        emit PoolCreated(pool, Kind.ERC20, msg.sender, stakingToken, rewardToken, rewardsDuration, vestingStart, vestingPeriod, name);
    }

    function createERC721Pool(
        address stakingToken,
        address rewardToken,
        uint256 rewardsDuration,
        uint256 vestingStart,
        uint256 vestingPeriod,
        string calldata name
    ) external returns (address pool) {
        pool = _clone(erc721Template);
        FanbaseERC721Pool(pool).initialize(msg.sender, stakingToken, rewardToken, rewardsDuration, vestingStart, vestingPeriod);
        emit PoolCreated(pool, Kind.ERC721, msg.sender, stakingToken, rewardToken, rewardsDuration, vestingStart, vestingPeriod, name);
    }

    /// @param ids ids of equal value that can be staked, at most 100
    function createERC1155Pool(
        address stakingToken,
        uint256[] calldata ids,
        address rewardToken,
        uint256 rewardsDuration,
        uint256 vestingStart,
        uint256 vestingPeriod,
        string calldata name
    ) external returns (address pool) {
        pool = _clone(erc1155Template);
        FanbaseERC1155Pool(pool).initialize(msg.sender, stakingToken, ids, rewardToken, rewardsDuration, vestingStart, vestingPeriod);
        emit PoolCreated(pool, Kind.ERC1155, msg.sender, stakingToken, rewardToken, rewardsDuration, vestingStart, vestingPeriod, name);
    }

    function poolCount() external view returns (uint256) {
        return pools.length;
    }

    /**
     * @notice changes the fee taken from every pool funding, existing pools included
     * @param fee per 10000, at most MAX_FUNDING_FEE
     */
    function setFundingFee(address recipient, uint256 fee) external onlyOwner {
        _setFundingFee(recipient, fee);
    }

    function fundingFeeInfo() external view override returns (address recipient, uint256 fee) {
        return (feeRecipient, fundingFee);
    }

    function _setFundingFee(address recipient, uint256 fee) internal {
        require(fee <= MAX_FUNDING_FEE, "FSF: fee too high");
        require(fee == 0 || recipient != address(0), "FSF: zero recipient");
        feeRecipient = recipient;
        fundingFee = fee;
        emit FundingFeeChanged(recipient, fee);
    }

    function _clone(address template) internal returns (address pool) {
        pool = Clones.clone(template);
        pools.push(pool);
        isPool[pool] = true;
    }
}
