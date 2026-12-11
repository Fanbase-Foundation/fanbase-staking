/*
FanbaseTimelock

Fanbase addition. Admin of all Fanbase contracts: the client Safe proposes a
change, waits the delay (2 days at deploy), then executes it; the Safe can
cancel while it waits. The delay and the roles change only through the
Timelock itself. OpenZeppelin TimelockController 4.8.3 with no changes,
only the Fanbase name.

SPDX-License-Identifier: MIT
*/

pragma solidity 0.8.18;

import "@openzeppelin/contracts/governance/TimelockController.sol";

contract FanbaseTimelock is TimelockController {
    constructor(
        uint256 minDelay,
        address[] memory proposers,
        address[] memory executors,
        address admin
    ) TimelockController(minDelay, proposers, executors, admin) {}
}
