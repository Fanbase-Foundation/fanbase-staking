# Fanbase Staking

Fanbase Staking lets anyone open a staking pool and reward its stakers with any ERC-20 token. Stakers share the reward by the size and the time of their stakes. Pools accept ERC-20 tokens, ERC-721 collections or chosen ids of an ERC-1155 collection.

## Contracts

- [`FanbaseStakingFactory`](contracts/FanbaseStakingFactory.sol) creates pools and holds the funding fee, at most 5%.
- [`FanbaseERC20Pool`](contracts/FanbaseERC20Pool.sol) takes stakes of an ERC-20 token.
- [`FanbaseERC721Pool`](contracts/FanbaseERC721Pool.sol) takes NFTs of one collection; every NFT counts the same.
- [`FanbaseERC1155Pool`](contracts/FanbaseERC1155Pool.sol) takes up to 100 chosen ids of one collection; every unit counts the same.
- [`FanbaseStakingPool`](contracts/FanbaseStakingPool.sol) is the reward logic shared by the pools.
- [`FanbaseTimelock`](contracts/FanbaseTimelock.sol) is the OpenZeppelin `TimelockController`, made to own the Fanbase contracts so that changes of settings wait for a delay.

## How it works

1. The creator opens a pool with a reward token and a reward duration of 1 day to 5 years, then funds it. The reward is paid out evenly over that duration. New funding starts the duration again and spreads what is left over it.
2. Stakers earn every second in proportion to their stakes, as in Synthetix `StakingRewards`.
3. The creator can make the reward vest over up to 365 days, as in GYSR. A staker who claims early gives up the unvested part, and it goes to the remaining stakers.
4. A stake can be withdrawn at any time, except in the same second it was made or its reward was claimed. Withdrawing does not depend on the reward token.

Neither the creator of a pool nor the owner of the factory can take stakes or funded rewards.

## Good to know

- Tokens that rebase are not supported as stakes.
- The reward for time when nobody is staking stays in the pool.
- Tokens sent to a pool directly, without `stake` or `fund`, cannot be recovered.

## Testnet deployments

These contracts are deployed for testing only, on Arbitrum Sepolia. There is no mainnet deployment yet.

| Contract | Address |
|---|---|
| FanbaseStakingFactory | [`0xba0d60390966DB6124440c05b889A20279a04821`](https://sepolia.arbiscan.io/address/0xba0d60390966DB6124440c05b889A20279a04821) |
| FanbaseTimelock | [`0xDE4597BCFa1C52DC67A74aE2484CE7E4dF34Ff7e`](https://sepolia.arbiscan.io/address/0xDE4597BCFa1C52DC67A74aE2484CE7E4dF34Ff7e) |

## Build and test

Requires [Foundry](https://book.getfoundry.sh).

```
git submodule update --init --recursive
forge build
forge test
```

The deployment tests also use the builds of `fanbase-swap` and `fanbase-nft-swap`, which must be next to this repository.

## License

MIT, see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
