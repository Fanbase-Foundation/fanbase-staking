/*
ERC1155StakingModuleFactory

Fanbase addition to GYSR core v3.0.0 (https://github.com/gysr-io/core),
modelled on ERC721StakingModuleFactory.

SPDX-License-Identifier: MIT
*/

pragma solidity 0.8.18;

import "./interfaces/IModuleFactory.sol";
import "./ERC1155StakingModule.sol";

/**
 * @title ERC1155 staking module factory
 *
 * @notice this factory contract handles deployment for the
 * ERC1155StakingModule contract
 *
 * @dev it is called by the parent PoolFactory and is responsible
 * for parsing constructor arguments before creating a new contract.
 * data is abi.encode(address token)
 */
contract ERC1155StakingModuleFactory is IModuleFactory {
    /**
     * @inheritdoc IModuleFactory
     */
    function createModule(
        address,
        bytes calldata data
    ) external override returns (address) {
        // validate
        require(data.length == 32, "smof1");

        // parse staking token
        address token = abi.decode(data, (address));

        // create module
        ERC1155StakingModule module = new ERC1155StakingModule(
            token,
            address(this)
        );
        module.transferOwnership(msg.sender);

        // output
        emit ModuleCreated(msg.sender, address(module));
        return address(module);
    }
}
