# Fanbase Staking

Staking pools for Fanbase. Anyone creates a pool in `FanbaseStakingFactory`, funds it with an ERC-20 reward, and stakers share the reward by stake and time.

## Contracts

- `FanbaseStakingFactory` creates pools as clones (OpenZeppelin `Clones`, EIP-1167) of three templates and holds the funding fee. Its owner is the Timelock; the owner can change only the funding fee (at most 5%).
- `FanbaseERC20Pool`: stake an ERC-20 token (WFNB, an LP token or any other). One unit is one share. The stake is counted by what the pool really received.
- `FanbaseERC721Pool`: stake NFTs of one ERC-721 collection. One NFT is one share.
- `FanbaseERC1155Pool`: stake chosen ids of one ERC-1155 collection. The creator lists 1 to 100 ids at creation; every unit of a listed id is one share, so list ids of equal value only.
- `FanbaseStakingPool`: the reward logic shared by the three pools.
- `FanbaseTimelock`: OpenZeppelin TimelockController 4.8.3 with no changes, only the Fanbase name.

## How a pool works

- The reward math is Synthetix StakingRewards: reward per second and a reward-per-share accumulator scaled by 1e18. As in Synthetix, amounts are rounded down: a reward smaller than its duration in seconds pays nothing, and low-decimal rewards on large stakes lose a few percent.
- `stake` and `unstake` never call the reward token, so a stake can always be taken back, even if the reward token is paused or broken.
- Vesting is GYSR ERC20FriendlyRewardModule vesting. Every stake keeps its time. Its reward is multiplied by a coefficient that grows linearly from `vestingStart` (share paid at once) to 100% over `vestingPeriod` (0 to 365 days), both set by the creator. The unvested part goes back to the remaining stakers. `claim` pays the vested reward and restarts the time of the stakes; `unstake` takes the last stakes first and keeps their vested reward until `claim`. As in GYSR, a stake cannot be unstaked or claimed in the second it was made (the check compares timestamps; on Arbitrum several blocks can share one), and a claim restakes, so unstaking right after a claim waits until the next second.
- The creator sets the reward duration when creating the pool (1 second to 5 years); it cannot be changed, as `rewardsDuration` in Synthetix. The creator calls `fund(amount)`: the reward is spread evenly over that duration from now; what is left of the current period is spread over the new one. The factory funding fee (3% at deploy) is taken from the received amount and sent to the treasury.
- As in Synthetix, reward of time when nobody staked stays in the pool.
- The pool name is set at creation and kept only in the `PoolCreated` event.
- Tokens whose balance changes by itself (rebasing) are not supported as stake.

## Build and test

```
git submodule update --init --recursive
forge build
forge test
```

solc 0.8.18, optimizer 10000 runs.

## License

MIT, see `LICENSE` and `NOTICE`.

## Deploy

`script/DeployFanbase.s.sol` deploys all Fanbase contracts of one network in one run and hands every right to `FanbaseTimelock` (OpenZeppelin TimelockController 4.8.3 with no changes, 2-day delay) run by the client Safe. Build `fanbase-nft-swap`, `fanbase-swap/core` and `fanbase-swap/periphery` first; they must sit next to this repo.

```
FANBASE_CHAIN_ID=... FANBASE_WETH=... FANBASE_SAFE=... FANBASE_TREASURY=... \
forge script script/DeployFanbase.s.sol --rpc-url <rpc> --account <keystore> --broadcast --slow
```

`--slow` sends each transaction only after the previous one succeeded. Before sending, the script checks the inputs (the Safe is a 2 of 3 Safe, WETH is WETH, no address in two roles) and the result in forge's simulation, and stops if any right stays with the deployer. It saves the addresses to `deployments/<chain id>.json`. After the transactions are mined, check the real chain with the same environment:

```
forge script script/DeployFanbase.s.sol --sig "verify()" --rpc-url <rpc>
```

`verify()` checks every right, the fees, and that the deployed code is this build.
