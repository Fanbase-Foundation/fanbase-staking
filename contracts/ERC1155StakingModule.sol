/*
ERC1155StakingModule

Fanbase addition to GYSR core v3.0.0 (https://github.com/gysr-io/core),
modelled on ERC721StakingModule.

SPDX-License-Identifier: MIT
*/

pragma solidity 0.8.18;

import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import "@openzeppelin/contracts/utils/introspection/ERC165.sol";

import "./interfaces/IStakingModule.sol";
import "./OwnerController.sol";

/**
 * @title ERC1155 staking module
 *
 * @notice this staking module allows users to deposit units of one ERC1155
 * token id per call in exchange for shares credited to their address. Only
 * the ids listed at creation can be staked, and every unit of a listed id
 * earns the same number of shares, so the pool creator should list ids of
 * equal value. When the user unstakes, these shares will be burned and a
 * reward will be distributed.
 *
 * @dev the module pulls tokens itself, so the user must call
 * setApprovalForAll(module, true) on the token first. Tokens sent to the
 * module any other way are rejected by the receiver hooks.
 *
 * stakingdata for stake and unstake is abi.encode(uint256 tokenId)
 */
contract ERC1155StakingModule is
    IStakingModule,
    OwnerController,
    ERC165,
    IERC1155Receiver
{
    // constant
    uint256 public constant SHARES_PER_TOKEN = 1e6;
    // most ids a module can list
    uint256 public constant MAX_IDS = 100;
    // most units the module can hold in total; keeps share math of the reward
    // modules far from overflow even if the token can be minted freely
    uint256 public constant MAX_TOTAL_STAKED = 1e24;

    // members
    IERC1155 private immutable _token;
    address private immutable _factory;

    // total units staked by user, across all ids
    mapping(address => uint256) public counts;
    // units staked by user for one id
    mapping(address => mapping(uint256 => uint256)) public staked;
    // total units staked in the module, across all users and ids
    uint256 public totalStaked;
    // ids that can be staked
    mapping(uint256 => bool) public allowedIds;
    uint256[] private _ids;

    /**
     * @param token_ the ERC1155 token that will be staked
     * @param ids_ the token ids that can be staked, 1 to MAX_IDS, no duplicates
     * @param factory_ address of module factory
     */
    constructor(address token_, uint256[] memory ids_, address factory_) {
        require(IERC165(token_).supportsInterface(0xd9b67a26), "smo1");
        require(ids_.length > 0 && ids_.length <= MAX_IDS, "smo13");
        for (uint256 i = 0; i < ids_.length; ++i) {
            require(!allowedIds[ids_[i]], "smo14");
            allowedIds[ids_[i]] = true;
        }
        _ids = ids_;
        _token = IERC1155(token_);
        _factory = factory_;
    }

    /**
     * @notice the token ids that can be staked
     */
    function ids() external view returns (uint256[] memory) {
        return _ids;
    }

    /**
     * @inheritdoc IStakingModule
     */
    function tokens()
        external
        view
        override
        returns (address[] memory tokens_)
    {
        tokens_ = new address[](1);
        tokens_[0] = address(_token);
    }

    /**
     * @inheritdoc IStakingModule
     */
    function balances(
        address user
    ) external view override returns (uint256[] memory balances_) {
        balances_ = new uint256[](1);
        balances_[0] = counts[user];
    }

    /**
     * @inheritdoc IStakingModule
     */
    function factory() external view override returns (address) {
        return _factory;
    }

    /**
     * @inheritdoc IStakingModule
     */
    function totals()
        external
        view
        override
        returns (uint256[] memory totals_)
    {
        totals_ = new uint256[](1);
        totals_[0] = totalStaked;
    }

    /**
     * @inheritdoc IStakingModule
     */
    function stake(
        address sender,
        uint256 amount,
        bytes calldata data
    ) external override onlyOwner returns (bytes32, uint256) {
        // validate
        require(amount > 0, "smo2");
        require(data.length == 32, "smo3");
        uint256 id = abi.decode(data, (uint256));
        require(allowedIds[id], "smo15");
        require(totalStaked + amount <= MAX_TOTAL_STAKED, "smo16");

        // transfer to module and check what actually arrived
        uint256 before = _token.balanceOf(address(this), id);
        _token.safeTransferFrom(sender, address(this), id, amount, "");
        require(
            _token.balanceOf(address(this), id) - before == amount,
            "smo4"
        );

        // update position
        staked[sender][id] += amount;
        counts[sender] += amount;
        totalStaked += amount;

        // emit
        bytes32 account = bytes32(uint256(uint160(sender)));
        uint256 shares = amount * SHARES_PER_TOKEN;
        emit Staked(account, sender, address(_token), amount, shares);

        return (account, shares);
    }

    /**
     * @inheritdoc IStakingModule
     */
    function unstake(
        address sender,
        uint256 amount,
        bytes calldata data
    ) external override onlyOwner returns (bytes32, address, uint256) {
        // validate
        require(amount > 0, "smo5");
        require(data.length == 32, "smo6");
        uint256 id = abi.decode(data, (uint256));
        require(amount <= staked[sender][id], "smo7");

        // update position
        staked[sender][id] -= amount;
        counts[sender] -= amount;
        totalStaked -= amount;

        // transfer to user
        _token.safeTransferFrom(address(this), sender, id, amount, "");

        // emit
        bytes32 account = bytes32(uint256(uint160(sender)));
        uint256 shares = amount * SHARES_PER_TOKEN;
        emit Unstaked(account, sender, address(_token), amount, shares);

        return (account, sender, shares);
    }

    /**
     * @inheritdoc IStakingModule
     */
    function claim(
        address sender,
        uint256 amount,
        bytes calldata
    ) external override onlyOwner returns (bytes32, address, uint256) {
        // validate
        require(amount > 0, "smo8");
        require(amount <= counts[sender], "smo9");

        bytes32 account = bytes32(uint256(uint160(sender)));
        uint256 shares = amount * SHARES_PER_TOKEN;
        emit Claimed(account, sender, address(_token), amount, shares);
        return (account, sender, shares);
    }

    /**
     * @inheritdoc IStakingModule
     */
    function update(
        address sender,
        bytes calldata
    ) external pure override returns (bytes32) {
        return (bytes32(uint256(uint160(sender))));
    }

    /**
     * @inheritdoc IStakingModule
     */
    function clean(bytes calldata) external override {}

    /**
     * @notice accepts only transfers of the staking token started by this
     * module itself in stake()
     */
    function onERC1155Received(
        address operator,
        address,
        uint256,
        uint256,
        bytes calldata
    ) external view override returns (bytes4) {
        require(msg.sender == address(_token), "smo10");
        require(operator == address(this), "smo11");
        return this.onERC1155Received.selector;
    }

    /**
     * @notice batch transfers are never accepted
     */
    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure override returns (bytes4) {
        revert("smo12");
    }

    /**
     * @inheritdoc ERC165
     */
    function supportsInterface(
        bytes4 interfaceId
    ) public view override(ERC165, IERC165) returns (bool) {
        return
            interfaceId == type(IERC1155Receiver).interfaceId ||
            super.supportsInterface(interfaceId);
    }
}
