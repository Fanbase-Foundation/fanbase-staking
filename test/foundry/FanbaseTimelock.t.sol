// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "../../contracts/FanbaseTimelock.sol";

/// A setting owned by the Timelock, like a fee in a factory.
contract Setting {
    address public immutable owner;
    uint256 public value;

    constructor(address owner_) {
        owner = owner_;
    }

    function set(uint256 v) external {
        require(msg.sender == owner, "not owner");
        value = v;
    }
}

/// Full cycle of FanbaseTimelock set up the way DeployFanbase does it:
/// only the Safe proposes, executes and cancels; the Timelock is its own admin.
contract FanbaseTimelockTest is Test {
    uint256 constant DELAY = 2 days;

    FanbaseTimelock timelock;
    Setting setting;
    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");

    function setUp() public {
        address[] memory safeOnly = new address[](1);
        safeOnly[0] = safe;
        timelock = new FanbaseTimelock(DELAY, safeOnly, safeOnly, address(0));
        setting = new Setting(address(timelock));
    }

    function _call(uint256 v) internal view returns (bytes memory) {
        return abi.encodeCall(Setting.set, (v));
    }

    function _schedule(address target, bytes memory data, uint256 delay) internal returns (bytes32 id) {
        vm.prank(safe);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), delay);
        id = timelock.hashOperation(target, 0, data, bytes32(0), bytes32(0));
    }

    function _execute(address target, bytes memory data) internal {
        vm.prank(safe);
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    function test_proposeWaitExecute() public {
        bytes32 id = _schedule(address(setting), _call(7), DELAY);
        assertTrue(timelock.isOperationPending(id));

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(safe);
        vm.expectRevert("TimelockController: operation is not ready");
        timelock.execute(address(setting), 0, _call(7), bytes32(0), bytes32(0));

        vm.warp(block.timestamp + 1);
        _execute(address(setting), _call(7));
        assertEq(setting.value(), 7);
        assertTrue(timelock.isOperationDone(id));

        // an operation runs once
        vm.prank(safe);
        vm.expectRevert("TimelockController: operation is not ready");
        timelock.execute(address(setting), 0, _call(7), bytes32(0), bytes32(0));
    }

    function test_delayCannotBeShortened() public {
        vm.prank(safe);
        vm.expectRevert("TimelockController: insufficient delay");
        timelock.schedule(address(setting), 0, _call(7), bytes32(0), bytes32(0), DELAY - 1);
    }

    function test_safeCannotSkipTheTimelock() public {
        vm.prank(safe);
        vm.expectRevert("not owner");
        setting.set(7);
    }

    function test_cancel() public {
        bytes32 id = _schedule(address(setting), _call(7), DELAY);
        vm.prank(safe);
        timelock.cancel(id);
        assertFalse(timelock.isOperation(id));
        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        vm.expectRevert("TimelockController: operation is not ready");
        timelock.execute(address(setting), 0, _call(7), bytes32(0), bytes32(0));
    }

    function test_strangerCanDoNothing() public {
        bytes32 id = _schedule(address(setting), _call(7), DELAY);
        vm.warp(block.timestamp + DELAY);
        bytes32 proposer = timelock.PROPOSER_ROLE();

        vm.startPrank(stranger);
        vm.expectRevert();
        timelock.schedule(address(setting), 0, _call(8), bytes32(0), bytes32(0), DELAY);
        vm.expectRevert();
        timelock.execute(address(setting), 0, _call(7), bytes32(0), bytes32(0));
        vm.expectRevert();
        timelock.cancel(id);
        vm.expectRevert();
        timelock.grantRole(proposer, stranger);
        vm.stopPrank();
    }

    function test_delayAndRolesChangeOnlyThroughTheTimelock() public {
        // directly: refused even for the Safe
        vm.startPrank(safe);
        vm.expectRevert("TimelockController: caller must be timelock");
        timelock.updateDelay(1);
        bytes32 proposer = timelock.PROPOSER_ROLE();
        vm.expectRevert();
        timelock.grantRole(proposer, stranger);
        vm.stopPrank();

        // through the Timelock: after the full delay
        bytes memory upd = abi.encodeCall(TimelockController.updateDelay, (3 days));
        _schedule(address(timelock), upd, DELAY);
        vm.warp(block.timestamp + DELAY);
        _execute(address(timelock), upd);
        assertEq(timelock.getMinDelay(), 3 days);

        bytes memory grant = abi.encodeCall(IAccessControl.grantRole, (proposer, stranger));
        _schedule(address(timelock), grant, 3 days);
        vm.warp(block.timestamp + 3 days);
        _execute(address(timelock), grant);
        assertTrue(timelock.hasRole(proposer, stranger));
    }

    function test_batch() public {
        address[] memory targets = new address[](2);
        targets[0] = address(setting);
        targets[1] = address(setting);
        uint256[] memory values = new uint256[](2);
        bytes[] memory data = new bytes[](2);
        data[0] = _call(1);
        data[1] = _call(2);
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        timelock.executeBatch(targets, values, data, bytes32(0), bytes32(0));
        assertEq(setting.value(), 2);
    }
}
