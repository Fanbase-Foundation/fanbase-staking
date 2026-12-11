# Fanbase Staking

Staking pools for Fanbase, based on GYSR core v3.0.0 (https://github.com/gysr-io/core, tag `3.0.0`, audited by Dedaub in April 2023).

## Changes from GYSR v3.0.0

- `ERC20FriendlyRewardModule`: fix for leftover weighted shares after split unstakes with a GYSR bonus. Without it, rewards unlocked while a pool is empty stay locked in the module (comment "Fanbase fix SC-05").
- `ERC20FriendlyRewardModule`: rewards are computed from the same rounded-down weighted shares that are counted in the pool total. Without it, payouts could exceed the unlocked rewards, and after the funding ended the last unstake from a pool with few shares (NFT modules) reverted (comment "Fanbase fix SC-07").
- `ERC20FriendlyRewardModule`: the remainder lost to integer division when rewards unlock is carried over to the next update instead of being dropped. Before, frequent `update` calls (open to anyone) could leave unlocked rewards credited to nobody, for example with a 6-decimal reward token (comment "Fanbase fix A3-01").
- `ERC20BaseRewardModule`: a funding whose end does not fit in uint64 is rejected (`rm4`). Before, it froze the pool and the staked tokens forever, or a too long duration was silently cut to 0 (comment "Fanbase fix A3-02").
- New `ERC1155StakingModule` and `ERC1155StakingModuleFactory`, modelled on the GYSR ERC721 module. One token id per call (`stakingdata = abi.encode(tokenId)`). The module pulls tokens itself, so call `setApprovalForAll(module, true)` on the token first.
  - Module data: `abi.encode(address token, uint256[] ids)`. Only the listed ids (1 to 100, no duplicates) can be staked. Every unit of a listed id earns the same number of shares, so list ids of equal value only. A cheap id, or the LP tokens of an NFT exchange (also ERC-1155), would otherwise take most rewards.
  - At most 1e24 units in one module (`MAX_TOTAL_STAKED`), so a freely mintable token cannot overflow the reward math and lock a pool.

All other contracts are unchanged.

## Notes

- The GYSR bonus is paid in the token set as GYSR in `PoolFactory`, which for Fanbase is WFNB. The bonus formula is unchanged from GYSR v3.
- Only pools listed by the Fanbase `PoolFactory` are official. Anyone can deploy contracts with the same code outside the factory.
- Rewards that unlock while a pool has no stakes go to the first staker who enters, whatever the stake size (GYSR design). The pool creator should stake before the funding starts.

## Build and test

```
git submodule update --init --recursive
forge build
forge test
```

The compiler settings (solc 0.8.18, optimizer 10000 runs) match the upstream `hardhat.config.js`.

## License

MIT, see `LICENSE` and `NOTICE`.

## Deploy

`script/DeployFanbase.s.sol` deploys all Fanbase contracts of one network in one run and hands every right to `FanbaseTimelock` (OpenZeppelin TimelockController 4.8.3 with no changes, 2-day delay) run by the client Safe. Build `fanbase-nft-swap`, `fanbase-swap/core` and `fanbase-swap/periphery` first; they must sit next to this repo.

```
FANBASE_CHAIN_ID=... FANBASE_WFNB=... FANBASE_WETH=... FANBASE_SAFE=... FANBASE_TREASURY=... \
forge script script/DeployFanbase.s.sol --rpc-url <rpc> --account <keystore> --broadcast --slow
```

`--slow` sends each transaction only after the previous one succeeded. Before sending, the script checks the inputs (the Safe is a 2 of 3 Safe, WETH is WETH, no address in two roles) and the result in forge's simulation, and stops if any right stays with the deployer. It saves the addresses to `deployments/<chain id>.json`. After the transactions are mined, check the real chain with the same environment:

```
forge script script/DeployFanbase.s.sol --sig "verify()" --rpc-url <rpc>
```

`verify()` checks every right, the fees, and that the deployed code is this build.
