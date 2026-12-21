# 7SALE Contracts

## Project Name and Description

**7SALE Contracts** is the on-chain contract suite for the 7SALE token-launch Dapp. It supports token launches with bonding-curve sales, optional presales, PancakeSwap V2 graduation with liquidity locking, and Merkle-based token airdrop campaigns.

This repository contains the Solidity source units used by the deployed factory artifacts and the OpenZeppelin dependency sources needed to compile them. It does not contain the Dapp backend, deployment secrets, or environment configuration.

Official links: [Website](https://7sale.online) · [X](https://x.com/7sale_online)

## Technology Stack

- Solidity 0.8.19
- Foundry
- OpenZeppelin Contracts v4.9.6 (pinned source revision in foundry.lock)

Compiler settings: optimizer enabled (200 runs), EVM version paris, IPFS metadata hash.

## Supported Networks and Chain IDs

| Network | Chain ID |
|---|---:|
| BNB Smart Chain Mainnet | 56 |

Only the mainnet deployments listed below are included. No testnet deployment is claimed here.

## Contract Addresses

| Contract | Address | BscScan | Source verification status |
|---|---|---|---|
| SevenSaleFactory | 0x3dadD04e73b796a059B7007A928eaBcDEdF020F9 | [Verified source on BscScan](https://bscscan.com/address/0x3dadD04e73b796a059B7007A928eaBcDEdF020F9#code) | Verified |
| SevenSaleAirdropFactory | 0xb6EEBF227083E8e1579d158Ad8e289d7808EA3D3 | [View code](https://bscscan.com/address/0xb6EEBF227083E8e1579d158Ad8e289d7808EA3D3#code) | Unverified |

SevenSaleFactory was manually verified on BscScan. Its confirmed creation transaction is [0xd488539976a4ecf58d3f5ade53f16eb6d5f865b84e3a1d025c54dc41c82e3020](https://bscscan.com/tx/0xd488539976a4ecf58d3f5ade53f16eb6d5f865b84e3a1d025c54dc41c82e3020). SevenSaleAirdropFactory source is unverified.

## Features

- Deploys 7SALE token and bonding-curve implementations, then uses minimal clones for launches.
- Supports direct launches and relayer-authorized launches.
- Supports optional presales with allocation, pricing, contribution limits, and start/end times.
- Supports owner-configured PancakeSwap V2 liquidity graduation and LP deposit locking.
- Creates Merkle-proof airdrop campaigns with token escrow and scheduled start/end times.

SevenSaleFactory controls launch configuration and DEX graduation; SevenSaleAirdropFactory creates campaign contracts for registered launches. No additional chains or features are represented here beyond those implemented in the included source.

## License

MIT. See [LICENSE](./LICENSE).
