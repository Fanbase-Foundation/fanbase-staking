// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "forge-std/Test.sol";
import "../../contracts/ERC20FriendlyRewardModule.sol";
import "../../contracts/ERC20CompetitiveRewardModule.sol";
import "../../contracts/Configuration.sol";
import "../../contracts/test/TestERC20.sol";

/// Drives a reward module directly as its owner+controller. Any revert other than
/// the documented same-block guard (frm3/crm3) or too many fundings (rm3) is recorded.
contract RewardHandler is Test {
    IRewardModule public m;
    TestToken public token;
    bool public friendly;
    address public treasury = address(0x7EA5);
    uint256 public funded; // tokens that reached the module
    uint256 public unexpected;
    uint256 public okUnstake;
    uint256 public okClaim;
    uint256 public okFund;
    string public lastErr;
    uint256[4] public raw; // raw shares per user (mirror of the staking module)
    uint256[4] public lastStakeTs;

    constructor(IRewardModule m_, TestToken t_, bool friendly_) {
        m = m_;
        token = t_;
        friendly = friendly_;
    }

    function _acct(uint256 u) internal pure returns (bytes32) {
        return bytes32(u + 1);
    }

    function _usr(uint256 u) public pure returns (address) {
        return address(uint160(0x1000 + u));
    }

    function _scale(uint256 seed) internal pure returns (uint256) {
        // spread over NFT-sized (1e6) to big ERC20 positions (1e33)
        uint256 e = seed % 28;
        return bound(seed >> 8, 1, 1000) * (10 ** (6 + e));
    }

    function _gysrData(uint256 g) internal pure returns (bytes memory) {
        if (g % 3 == 0) return "";
        return abi.encode(bound(g, 0, 1000e18));
    }

    function _recordRevert(bytes memory err, bytes memory allowed) internal {
        if (keccak256(err) == keccak256(abi.encodeWithSignature("Error(string)", string(allowed)))) return;
        unexpected++;
        lastErr = string(err);
    }

    function stake(uint256 u, uint256 seed, uint256 g) external {
        u %= 4;
        uint256 s = _scale(seed);
        try m.stake(_acct(u), _usr(u), s, friendly ? _gysrData(g) : bytes("")) {
            raw[u] += s;
            lastStakeTs[u] = block.timestamp;
        } catch (bytes memory err) {
            unexpected++;
            lastErr = string(err);
        }
    }

    function unstake(uint256 u, uint256 frac, uint256 g) external {
        u %= 4;
        if (raw[u] == 0) return;
        uint256 s = bound(frac, 1, raw[u]);
        if (frac % 4 == 0) s = raw[u];
        try m.unstake(_acct(u), _usr(u), _usr(u), s, friendly ? bytes("") : _gysrData(g)) {
            raw[u] -= s;
            okUnstake++;
        } catch (bytes memory err) {
            _recordRevert(err, friendly ? bytes("frm3") : bytes("crm3"));
        }
    }

    function claim(uint256 u, uint256 frac, uint256 g) external {
        u %= 4;
        if (raw[u] == 0) return;
        uint256 s = bound(frac, 1, raw[u]);
        try m.claim(_acct(u), _usr(u), _usr(u), s, _gysrData(g)) {
            lastStakeTs[u] = block.timestamp;
            okClaim++;
        } catch (bytes memory err) {
            _recordRevert(err, friendly ? bytes("frm3") : bytes("crm3"));
        }
    }

    function fund(uint256 amt, uint256 dur, uint256 delay) external {
        amt = bound(amt, 1, 1_000_000e18);
        if (token.balanceOf(address(this)) < amt) return;
        dur = bound(dur, 0, 120 days);
        delay = bound(delay, 0, 30 days);
        token.approve(address(m), amt);
        uint256 b0 = token.balanceOf(address(m));
        (bool ok, bytes memory err) = address(m).call(
            abi.encodeWithSignature("fund(uint256,uint256,uint256)", amt, dur, block.timestamp + delay)
        );
        if (ok) { funded += token.balanceOf(address(m)) - b0; okFund++; }
        else _recordRevert(err, "rm3");
    }

    function warp(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1, 10 days));
    }

    function update() external {
        try m.update(bytes32(0), address(0), "") {} catch (bytes memory err) {
            unexpected++;
            lastErr = string(err);
        }
    }

    function clean() external {
        try m.clean("") {} catch (bytes memory err) {
            unexpected++;
            lastErr = string(err);
        }
    }

    function treasuryFees() external view returns (uint256) {
        return token.balanceOf(treasury);
    }

    function paid() public view returns (uint256 p) {
        for (uint256 u; u < 4; ++u) p += token.balanceOf(_usr(u));
        p += token.balanceOf(treasury);
    }

    function exitAll() external {
        vm.warp(block.timestamp + 200 days);
        for (uint256 u; u < 4; ++u) {
            if (raw[u] == 0) continue;
            try m.unstake(_acct(u), _usr(u), _usr(u), raw[u], "") {
                raw[u] = 0;
            } catch (bytes memory err) {
                unexpected++;
                lastErr = string(err);
            }
        }
    }
}

abstract contract RewardInvBase is Test {
    RewardHandler h;
    TestToken token;
    IRewardModule m;

    function _target() internal {
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = RewardHandler.stake.selector;
        sel[1] = RewardHandler.unstake.selector;
        sel[2] = RewardHandler.claim.selector;
        sel[3] = RewardHandler.fund.selector;
        sel[4] = RewardHandler.warp.selector;
        sel[5] = RewardHandler.update.selector;
        sel[6] = RewardHandler.clean.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    function invariant_noUnexpectedRevert() external {
        assertEq(h.unexpected(), 0, h.lastErr());
    }

    function invariant_conservation() external {
        // every token that entered the module is either still there or paid out
        assertEq(token.balanceOf(address(m)) + h.paid() - h.treasuryFees(), h.funded());
    }

    function afterInvariant() external {
        h.exitAll();
        emit log_named_uint("okUnstake", h.okUnstake());
        emit log_named_uint("okClaim", h.okClaim());
        emit log_named_uint("okFund", h.okFund());
        emit log_named_uint("funded", h.funded());
        emit log_named_uint("paid", h.paid() - h.treasuryFees());
        emit log_named_uint("left in module", token.balanceOf(address(m)));
        assertEq(h.unexpected(), 0, h.lastErr());
        assertLe(h.paid() - h.treasuryFees(), h.funded());
    }
}

contract FriendlyInvariants is RewardInvBase {
    function setUp() external {
        vm.warp(1_700_000_000);
        token = new TestToken();
        Configuration c = new Configuration();
        ERC20FriendlyRewardModule fm = new ERC20FriendlyRewardModule(
            address(token), 0.3e18, 14 days, address(c), address(this)
        );
        m = fm;
        h = new RewardHandler(m, token, true);
        // 2% funding fee to treasury via Configuration, as the timelock could set later
        c.setAddressUint96(keccak256("gysr.core.friendly.fund.fee"), h.treasury(), 0.02e18);
        fm.transferControl(address(h));
        fm.transferOwnership(address(h));
        token.transfer(address(h), token.balanceOf(address(this)));
        _target();
    }

    function invariant_friendlyBooks() external {
        ERC20FriendlyRewardModule fm = ERC20FriendlyRewardModule(address(m));
        assertGe(fm.totalStakingShares(), fm.totalRawStakingShares());
        uint256 r;
        for (uint256 u; u < 4; ++u) r += h.raw(u);
        assertEq(fm.totalRawStakingShares(), r);
        if (r == 0) assertEq(fm.totalStakingShares(), 0);
    }
}

contract CompetitiveInvariants is RewardInvBase {
    function setUp() external {
        vm.warp(1_700_000_000);
        token = new TestToken();
        Configuration c = new Configuration();
        ERC20CompetitiveRewardModule cm = new ERC20CompetitiveRewardModule(
            address(token), 0.5e18, 2e18, 30 days, address(c), address(this)
        );
        m = cm;
        h = new RewardHandler(m, token, false);
        c.setAddressUint96(keccak256("gysr.core.competitive.fund.fee"), h.treasury(), 0.02e18);
        cm.transferControl(address(h));
        cm.transferOwnership(address(h));
        token.transfer(address(h), token.balanceOf(address(this)));
        _target();
    }
}

