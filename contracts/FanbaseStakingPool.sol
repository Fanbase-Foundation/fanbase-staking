// SPDX-License-Identifier: MIT
// Fanbase staking pool: rewards shared by stake and time.
// Reward math as in Synthetix StakingRewards (MIT,
// https://github.com/Uniswap/liquidity-staker/blob/master/contracts/StakingRewards.sol, a copy of the
// Synthetix contract): reward per second, a reward-per-share accumulator, the leftover of
// the current period added to a new funding over the same fixed rewardsDuration, the balance check of
// notifyRewardAmount.
// Vesting as in GYSR ERC20FriendlyRewardModule (MIT, https://github.com/gysr-io/core): every stake keeps
// its time, its reward is multiplied by a coefficient that grows linearly from vestingStart to 100%
// over vestingPeriod, the unvested part goes back to the remaining stakers, a claim restarts the time,
// a stake cannot be redeemed in the block it was made.
// Fanbase changes: the owner funds with fund(amount), which pulls the tokens and pays the
// platform fee set in the factory; unstake never touches the reward token, the reward earned by the
// unstaked shares is kept until claim; the reward rate and the accumulator are scaled by 1e30 instead of
// whole units and 1e18, so rewards with few decimals are not rounded away; the reward of a period is
// capped and a period is at least a day, because here anyone can be the funder of a pool and an endless
// reward would overflow the math and lock the stakes.
pragma solidity 0.8.18;

import "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "./IFanbaseStakingFactory.sol";

abstract contract FanbaseStakingPool is Initializable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant FULL_VESTING = 1e18;
    uint256 public constant MIN_DURATION = 1 days;
    uint256 public constant MAX_DURATION = 5 * 365 days;
    uint256 public constant MAX_VESTING = 365 days;
    uint256 internal constant FEE_DENOMINATOR = 10000;
    uint256 public constant REWARD_SCALE = 1e30; // of rewardRate and rewardPerShareStored
    /// most reward units spread over one period, 5.19e33. The accumulator overflows after 2^256 / REWARD_SCALE
    /// units handed out: 2.2e13 full periods, or about 44 years of one-day periods at the cap when many
    /// accounts claim every second, so that the unvested reward is handed out again and again
    uint256 public constant MAX_REWARD = type(uint112).max;

    struct Stake {
        uint256 shares;
        uint256 rewardTally; // rewardPerShareStored when the stake was made or last claimed
        uint256 timestamp; // vesting time starts here
    }

    address public factory;
    address public owner;
    IERC20 public rewardToken;
    uint256 public rewardsDuration; // seconds every funding is spread over, fixed as in Synthetix
    uint256 public vestingStart; // part of the reward paid at once, of FULL_VESTING
    uint256 public vestingPeriod; // seconds until a stake earns its full reward

    uint256 public totalShares;
    mapping(address => uint256) public shares;
    mapping(address => Stake[]) internal stakes;

    uint256 public periodFinish;
    uint256 public rewardRate; // reward per second, times REWARD_SCALE
    uint256 public lastUpdate;
    uint256 public rewardPerShareStored; // times REWARD_SCALE
    uint256 public rewardDust; // unvested reward going back to the stakers at the next update
    mapping(address => uint256) public rewards; // reward of unstaked shares, paid by claim

    event Staked(address indexed user, uint256 shares);
    event Unstaked(address indexed user, uint256 shares);
    event Funded(uint256 amount, uint256 fee, uint256 duration);
    event Claimed(address indexed user, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        require(msg.sender == owner, "FSP: not owner");
        _;
    }

    /// templates are never initialized; pools are their clones
    constructor() {
        _disableInitializers();
    }

    function _initPool(
        address owner_,
        address rewardToken_,
        uint256 rewardsDuration_,
        uint256 vestingStart_,
        uint256 vestingPeriod_
    ) internal onlyInitializing {
        require(owner_ != address(0), "FSP: zero owner");
        require(rewardToken_.code.length > 0, "FSP: reward not a contract");
        require(rewardsDuration_ >= MIN_DURATION && rewardsDuration_ <= MAX_DURATION, "FSP: bad duration");
        require(vestingStart_ <= FULL_VESTING, "FSP: bad vesting start");
        require(vestingPeriod_ <= MAX_VESTING, "FSP: vesting too long");
        factory = msg.sender;
        owner = owner_;
        rewardToken = IERC20(rewardToken_);
        rewardsDuration = rewardsDuration_;
        vestingStart = vestingStart_;
        vestingPeriod = vestingPeriod_;
        emit OwnershipTransferred(address(0), owner_);
    }

    //
    // views
    //

    function lastTimeRewardApplicable() public view returns (uint256) {
        return Math.min(block.timestamp, periodFinish);
    }

    function rewardPerShare() public view returns (uint256) {
        if (totalShares == 0) {
            return rewardPerShareStored;
        }
        return
            rewardPerShareStored +
            ((lastTimeRewardApplicable() - lastUpdate) * rewardRate + rewardDust * REWARD_SCALE) /
            totalShares;
    }

    /// @return total what claim() pays `account` now: kept reward plus the vested reward of its stakes
    function earned(address account) external view returns (uint256 total) {
        uint256 rps = rewardPerShare();
        total = rewards[account];
        Stake[] storage s = stakes[account];
        for (uint256 i; i < s.length; ++i) {
            total += (_reward(s[i].shares, s[i].rewardTally, rps) * vestingCoefficient(s[i].timestamp)) / FULL_VESTING;
        }
    }

    /// @notice share of the reward a stake made at `time` gets now, of FULL_VESTING
    function vestingCoefficient(uint256 time) public view returns (uint256) {
        if (vestingPeriod == 0) return FULL_VESTING;
        uint256 age = block.timestamp - time;
        if (age > vestingPeriod) return FULL_VESTING;
        return vestingStart + (age * (FULL_VESTING - vestingStart)) / vestingPeriod;
    }

    function stakeCount(address account) external view returns (uint256) {
        return stakes[account].length;
    }

    function stakeAt(address account, uint256 index) external view returns (Stake memory) {
        return stakes[account][index];
    }

    //
    // staker
    //

    /**
     * @notice pays the kept reward and the vested reward of all stakes; the unvested part goes back
     * to the stakers and the vesting time of the stakes restarts, as in GYSR
     */
    function claim() external nonReentrant {
        _update();
        uint256 n = shares[msg.sender];
        if (n > 0) {
            rewards[msg.sender] += _redeem(msg.sender, n);
            stakes[msg.sender].push(Stake(n, rewardPerShareStored, block.timestamp));
        }
        uint256 reward = rewards[msg.sender];
        if (reward > 0) {
            rewards[msg.sender] = 0;
            rewardToken.safeTransfer(msg.sender, reward);
            emit Claimed(msg.sender, reward);
        }
    }

    //
    // owner
    //

    /**
     * @notice adds `amount` of reward spread evenly over rewardsDuration from now;
     * what is left of the current period is spread over the new one too, as in Synthetix
     */
    function fund(uint256 amount) external onlyOwner nonReentrant {
        uint256 duration = rewardsDuration;
        _update();

        uint256 before = rewardToken.balanceOf(address(this));
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        (address feeTo, uint256 fee) = IFanbaseStakingFactory(factory).fundingFeeInfo();
        uint256 feeAmount = ((rewardToken.balanceOf(address(this)) - before) * fee) / FEE_DENOMINATOR;
        if (feeAmount > 0) rewardToken.safeTransfer(feeTo, feeAmount);
        // what really stays in the pool, also for tokens that take a fee on transfer
        uint256 net = rewardToken.balanceOf(address(this)) - before;
        require(net > 0, "FSP: nothing funded");

        // a creator who mints its own reward token must not be able to overflow _update and lock the stakes
        require(net <= MAX_REWARD, "FSP: reward too large");
        uint256 total = net * REWARD_SCALE;
        if (block.timestamp < periodFinish) total += (periodFinish - block.timestamp) * rewardRate;
        require(total <= MAX_REWARD * REWARD_SCALE, "FSP: reward too large");
        // Synthetix: the reward of the period cannot exceed what the pool holds
        require(total / REWARD_SCALE <= rewardToken.balanceOf(address(this)), "FSP: reward too high");
        rewardRate = total / duration;

        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + duration;
        emit Funded(net, feeAmount, duration);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "FSP: zero owner");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    //
    // internal
    //

    /// @dev brings the accumulator to now and hands out the unvested reward; no token calls
    function _update() internal {
        rewardPerShareStored = rewardPerShare();
        lastUpdate = lastTimeRewardApplicable();
        if (totalShares > 0) rewardDust = 0;
    }

    function _reward(uint256 n, uint256 tally, uint256 rps) internal pure returns (uint256) {
        return ((rps - tally) * n) / REWARD_SCALE;
    }

    /// @dev takes `n` shares off the stakes of `account`, last in first out as in GYSR;
    /// returns their vested reward, the unvested part goes to rewardDust
    function _redeem(address account, uint256 n) internal returns (uint256 vested) {
        Stake[] storage s = stakes[account];
        while (n > 0) {
            Stake storage last = s[s.length - 1];
            require(last.timestamp < block.timestamp, "FSP: same block"); // GYSR frm3
            uint256 take = Math.min(n, last.shares);
            uint256 reward = _reward(take, last.rewardTally, rewardPerShareStored);
            uint256 v = (reward * vestingCoefficient(last.timestamp)) / FULL_VESTING;
            vested += v;
            rewardDust += reward - v;
            n -= take;
            if (take == last.shares) {
                s.pop();
            } else {
                last.shares -= take;
            }
        }
    }

    function _addShares(address account, uint256 amount) internal {
        require(amount > 0, "FSP: zero stake");
        stakes[account].push(Stake(amount, rewardPerShareStored, block.timestamp));
        shares[account] += amount;
        totalShares += amount;
        emit Staked(account, amount);
    }

    function _removeShares(address account, uint256 amount) internal {
        require(amount > 0, "FSP: zero unstake");
        require(shares[account] >= amount, "FSP: more than staked");
        rewards[account] += _redeem(account, amount);
        shares[account] -= amount;
        totalShares -= amount;
        emit Unstaked(account, amount);
    }
}
