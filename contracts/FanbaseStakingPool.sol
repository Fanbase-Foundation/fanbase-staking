// SPDX-License-Identifier: MIT
// Fanbase staking pool: rewards shared by stake and time.
// The reward math follows Synthetix StakingRewards (MIT,
// https://github.com/Synthetixio/synthetix/blob/develop/contracts/StakingRewards.sol):
// a "reward per share" accumulator, stake and unstake never touch the reward token,
// rewards are claimed separately. Fanbase changes to that model:
// - the accumulator is scaled by 1e36 and may wrap around like Uniswap V3 feeGrowthGlobal,
//   so tokens with 0 to 18 decimals lose nothing and the math cannot overflow;
// - rewards of time when nobody staked, and rounding remainders, are kept for the creator;
// - fractions of a token unit are carried, not dropped: a staker gets them once they add up
//   to a whole unit, so tokens with 0 decimals pay out fairly too;
// - funding pays a platform fee set in the factory;
// - optional linear vesting of claimed rewards, set by the creator at creation.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "./IFanbaseStakingFactory.sol";

abstract contract FanbaseStakingPool is Initializable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant PRECISION = 1e36;
    uint256 public constant MAX_DURATION = 5 * 365 days;
    uint256 public constant MAX_VESTING = 365 days;
    uint256 internal constant FEE_DENOMINATOR = 10000;

    struct Vesting {
        uint256 locked; // claimed reward not paid yet
        uint256 start; // last release
        uint256 end; // everything is released at this time
    }

    address public factory;
    address public owner;
    IERC20 public rewardToken;
    uint256 public vestingPeriod;

    uint256 public totalShares;
    mapping(address => uint256) public shares;

    uint256 public periodFinish;
    uint256 public rewardRate; // reward per second, times PRECISION
    uint256 public lastUpdate;
    uint256 public rewardPerShareStored; // times PRECISION, wraps around
    uint256 public unallocated; // reward nobody earned, kept for the owner
    uint256 public unallocatedDust; // fraction of a token unit for the owner, times PRECISION, below PRECISION
    mapping(address => uint256) public rewardPerSharePaid;
    mapping(address => uint256) public rewards; // earned and not claimed yet
    mapping(address => uint256) public rewardsDust; // fraction of a token unit, times PRECISION, below PRECISION
    mapping(address => Vesting) public vesting;

    event Staked(address indexed user, uint256 shares);
    event Unstaked(address indexed user, uint256 shares);
    event Funded(uint256 amount, uint256 fee, uint256 duration);
    event Claimed(address indexed user, uint256 amount);
    event Vested(address indexed user, uint256 amount, uint256 end);
    event UnallocatedWithdrawn(address indexed owner, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        require(msg.sender == owner, "FSP: not owner");
        _;
    }

    /// templates are never initialized; pools are their clones
    constructor() {
        _disableInitializers();
    }

    function _initPool(address owner_, address rewardToken_, uint256 vestingPeriod_) internal onlyInitializing {
        require(owner_ != address(0), "FSP: zero owner");
        require(rewardToken_.code.length > 0, "FSP: reward not a contract");
        require(vestingPeriod_ <= MAX_VESTING, "FSP: vesting too long");
        factory = msg.sender;
        owner = owner_;
        rewardToken = IERC20(rewardToken_);
        vestingPeriod = vestingPeriod_;
        emit OwnershipTransferred(address(0), owner_);
    }

    //
    // views
    //

    function lastTimeRewardApplicable() public view returns (uint256) {
        return Math.min(block.timestamp, periodFinish);
    }

    function rewardPerShare() public view returns (uint256 rps) {
        rps = rewardPerShareStored;
        if (totalShares > 0) {
            uint256 accrued = (lastTimeRewardApplicable() - lastUpdate) * rewardRate;
            unchecked {
                rps += accrued / totalShares;
            }
        }
    }

    /// @return amount reward earned by `account` and not claimed yet, whole token units
    function earned(address account) public view returns (uint256 amount) {
        (amount, ) = _earned(account);
    }

    /// @return vested reward of `account` that a claim pays now
    function releasable(address account) public view returns (uint256) {
        Vesting memory v = vesting[account];
        if (v.locked == 0) return 0;
        if (block.timestamp >= v.end) return v.locked;
        return (v.locked * (block.timestamp - v.start)) / (v.end - v.start);
    }

    //
    // staker
    //

    /**
     * @notice pays the earned reward; with vesting, moves it into vesting and pays what is released
     */
    function claim() external nonReentrant {
        _update(msg.sender);
        uint256 reward = rewards[msg.sender];
        rewards[msg.sender] = 0;

        uint256 pay;
        if (vestingPeriod == 0) {
            pay = reward;
        } else {
            Vesting storage v = vesting[msg.sender];
            pay = releasable(msg.sender);
            v.locked -= pay;
            v.start = block.timestamp;
            if (reward > 0) {
                // the end moves to the weighted average of the old end and a full new period
                uint256 newEnd = block.timestamp + vestingPeriod;
                if (v.locked > 0) newEnd = (v.locked * v.end + reward * newEnd) / (v.locked + reward);
                v.locked += reward;
                v.end = newEnd;
                emit Vested(msg.sender, reward, newEnd);
            }
        }

        if (pay > 0) {
            rewardToken.safeTransfer(msg.sender, pay);
            emit Claimed(msg.sender, pay);
        }
    }

    //
    // owner
    //

    /**
     * @notice adds `amount` of reward spread evenly over `duration` seconds from now;
     * what is left of the current period is spread over the new one too
     */
    function fund(uint256 amount, uint256 duration) external onlyOwner nonReentrant {
        require(duration > 0 && duration <= MAX_DURATION, "FSP: bad duration");
        _update(address(0));

        uint256 before = rewardToken.balanceOf(address(this));
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        (address feeTo, uint256 fee) = IFanbaseStakingFactory(factory).fundingFeeInfo();
        uint256 feeAmount = ((rewardToken.balanceOf(address(this)) - before) * fee) / FEE_DENOMINATOR;
        if (feeAmount > 0) rewardToken.safeTransfer(feeTo, feeAmount);
        // what really stays in the pool, also for tokens that take a fee on transfer
        uint256 net = rewardToken.balanceOf(address(this)) - before;
        require(net > 0, "FSP: nothing funded");

        uint256 total = net * PRECISION;
        if (block.timestamp < periodFinish) total += (periodFinish - block.timestamp) * rewardRate;
        rewardRate = total / duration;
        _addUnallocated(total % duration);
        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + duration;

        emit Funded(net, feeAmount, duration);
    }

    /// @notice sends the owner the reward nobody earned: time with no stake and rounding remainders
    function withdrawUnallocated() external onlyOwner nonReentrant {
        _update(address(0));
        uint256 amount = unallocated;
        require(amount > 0, "FSP: nothing to withdraw");
        unallocated = 0;
        rewardToken.safeTransfer(msg.sender, amount);
        emit UnallocatedWithdrawn(msg.sender, amount);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "FSP: zero owner");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    //
    // internal
    //

    /// @dev brings the accumulator to now and, for `account`, saves what it earned; no token calls
    function _update(address account) internal {
        uint256 applicable = lastTimeRewardApplicable();
        uint256 accrued = (applicable - lastUpdate) * rewardRate;
        if (accrued > 0) {
            if (totalShares == 0) {
                _addUnallocated(accrued);
            } else {
                unchecked {
                    rewardPerShareStored += accrued / totalShares;
                }
                _addUnallocated(accrued % totalShares);
            }
        }
        lastUpdate = applicable;

        if (account != address(0)) {
            (rewards[account], rewardsDust[account]) = _earned(account);
            rewardPerSharePaid[account] = rewardPerShareStored;
        }
    }

    /// @dev whole token units and the carried fraction (times PRECISION) earned by `account`
    function _earned(address account) internal view returns (uint256 amount, uint256 dust) {
        uint256 delta;
        unchecked {
            delta = rewardPerShare() - rewardPerSharePaid[account];
        }
        uint256 s = shares[account];
        amount = rewards[account] + Math.mulDiv(s, delta, PRECISION);
        dust = rewardsDust[account] + mulmod(s, delta, PRECISION);
        if (dust >= PRECISION) {
            dust -= PRECISION;
            amount += 1;
        }
    }

    /// @dev `scaled` is times PRECISION; whole units and the fraction are kept apart so neither can overflow
    function _addUnallocated(uint256 scaled) internal {
        uint256 dust = unallocatedDust + (scaled % PRECISION);
        uint256 whole = scaled / PRECISION;
        if (dust >= PRECISION) {
            dust -= PRECISION;
            whole += 1;
        }
        unallocatedDust = dust;
        unallocated += whole;
    }

    function _addShares(address account, uint256 amount) internal {
        require(amount > 0, "FSP: zero stake");
        shares[account] += amount;
        totalShares += amount;
        emit Staked(account, amount);
    }

    function _removeShares(address account, uint256 amount) internal {
        require(amount > 0, "FSP: zero unstake");
        require(shares[account] >= amount, "FSP: more than staked");
        shares[account] -= amount;
        totalShares -= amount;
        emit Unstaked(account, amount);
    }
}
