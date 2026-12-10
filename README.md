# Fanbase Staking

Staking pools for Fanbase, based on GYSR core v3.0.0 (https://github.com/gysr-io/core, tag `3.0.0`, audited by Dedaub in April 2023).

## Changes from GYSR v3.0.0

- `ERC20FriendlyRewardModule`: fix for leftover weighted shares after split unstakes with a GYSR bonus. Without it, rewards unlocked while a pool is empty stay locked in the module (comment "Fanbase fix SC-05").
- `ERC20FriendlyRewardModule`: rewards are computed from the same rounded-down weighted shares that are counted in the pool total. Without it, payouts could exceed the unlocked rewards, and after the funding ended the last unstake from a pool with few shares (NFT modules) reverted (comment "Fanbase fix SC-07").
- New `ERC1155StakingModule` and `ERC1155StakingModuleFactory`, modelled on the GYSR ERC721 module. One token id per call (`stakingdata = abi.encode(tokenId)`). Every unit earns the same number of shares. The module pulls tokens itself, so call `setApprovalForAll(module, true)` on the token first.

All other contracts are unchanged.

## Notes

- The GYSR bonus is paid in the token set as GYSR in `PoolFactory`, which for Fanbase is WFNB. The bonus formula is unchanged from GYSR v3.
- Only pools listed by the Fanbase `PoolFactory` are official. Anyone can deploy contracts with the same code outside the factory.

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

`script/DeployFanbase.s.sol` deploys all Fanbase contracts of one network in one run and hands every right to a TimelockController (2-day delay) run by the client Safe. Build `fanbase-nft-swap`, `fanbase-swap/core` and `fanbase-swap/periphery` first; they must sit next to this repo.

```
FANBASE_CHAIN_ID=... FANBASE_WFNB=... FANBASE_WETH=... FANBASE_SAFE=... FANBASE_TREASURY=... \
forge script script/DeployFanbase.s.sol --rpc-url <rpc> --account <keystore> --broadcast
```

The script stops if any right stays with the deployer.
