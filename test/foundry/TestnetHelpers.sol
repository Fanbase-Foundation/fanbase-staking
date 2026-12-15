// SPDX-License-Identifier: MIT
// Contracts used by testnet/staking.cjs.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// a token that calls the sender and the receiver of every transfer, like ERC-777
contract HookToken is ERC20("H", "H") {
    mapping(address => bool) internal hooked;

    function hookMe() external {
        hooked[msg.sender] = true;
    }

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }

    function _afterTokenTransfer(address from, address to, uint256) internal override {
        if (hooked[from]) Actor(from).onToken();
        if (hooked[to]) Actor(to).onToken();
    }
}

/// a user that is a contract: makes several calls in one transaction, or calls again from inside a transfer
contract Actor {
    address internal target;
    bytes internal again;
    bool internal armed;
    bool public tried;
    bool public entered;
    string public reason;

    function arm(address t, bytes calldata data) external {
        (target, again, armed, tried, entered) = (t, data, true, false, false);
    }

    function call(address[] calldata t, bytes[] calldata data) external {
        for (uint256 i; i < t.length; ++i) {
            (bool ok, bytes memory ret) = t[i].call(data[i]);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function onToken() external {
        if (!armed) return;
        armed = false;
        tried = true;
        bytes memory ret;
        (entered, ret) = target.call(again);
        if (!entered && ret.length > 68) {
            assembly {
                ret := add(ret, 4)
            }
            reason = abi.decode(ret, (string));
        }
    }
}
