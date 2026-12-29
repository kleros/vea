<p align="center">
  <a href="https://vea.ninja">
    <img alt="Vea" src="https://user-images.githubusercontent.com/22213980/200396519-895ad6ed-2950-476f-89e9-2a648f0fdbce.png?raw=true" width="128">
  </a>
</p>

<p align="center">
  <b style="font-size: 32px;">VEA</b>
</p>

<p align="center">
  <a href="https://api.securityscorecards.dev/projects/github.com/kleros/vea"><img src="https://api.securityscorecards.dev/projects/github.com/kleros/vea/badge" alt="OpenSSF Scorecard"></a>
  </br>
  <img src="https://img.shields.io/badge/branch-dev-lightgrey">
  <a href="https://github.com/kleros/vea/actions/workflows/contracts-testing.yml"><img src="https://github.com/kleros/vea/actions/workflows/contracts-testing.yml/badge.svg?branch=dev" alt="Contracts Testing"></a>
  <a href="https://sonarcloud.io/summary/new_code?id=kleros_vea"><img src="https://sonarcloud.io/api/project_badges/measure?project=kleros_vea&branch=dev&metric=security_rating" alt="Security Rating"></a>
  <a href="https://sonarcloud.io/summary/new_code?id=kleros_vea"><img src="https://sonarcloud.io/api/project_badges/measure?project=kleros_vea&branch=dev&metric=alert_status" alt="Quality Gate Status"></a>
  <a href="https://sonarcloud.io/summary/new_code?id=kleros_vea"><img src="https://sonarcloud.io/api/project_badges/measure?project=kleros_vea&branch=dev&metric=bugs" alt="Bugs"></a>
  <a href="https://sonarcloud.io/summary/new_code?id=kleros_vea"><img src="https://sonarcloud.io/api/project_badges/measure?project=kleros_vea&branch=dev&metric=reliability_rating" alt="Reliability Rating"></a>
  <a href="https://sonarcloud.io/summary/new_code?id=kleros_vea"><img src="https://sonarcloud.io/api/project_badges/measure?project=kleros_vea&branch=dev&metric=sqale_rating" alt="Maintainability Rating"></a>
</p>

---

# Vea

Vea is a cross-chain message bridge which enables fast and secure interoperability specifically designed with optimistic rollups in mind.

This repository also contains Veashi, which sends a message through several independent bridges, Vea among them, using [Hashi](https://github.com/gnosis/hashi).

## About Vea

### What type of bridge is this?

A trust-minimized optimistically-verified bridge, open to any participant to fulfill the roles of Oracle, Challenger or Relayer. The [trust model](https://vitalik.eth.limo/general/2020/08/20/trust.html) requires only 1 live honest verifier, similar to optimistic rollups.

### How is this secure?

As an optimistic bridge, it is cheap and fast to use in the happy case, where an Oracle makes an unchallenged claim.
While in the unhappy case, it is no different than using the canonical bridges operated by a particular rollup or side-chain.
There is no need for any additional trust assumption on say a 3rd-party oracle or some slow governance mechanism or trusted DAO multisig to ensure that the message is relayed correctly.
As long as there is one honest participant running a working implementation of the light client specifications at any time, and anybody can take on this role.

## About Veashi

Veashi contains the bridge reporters and adapters that connect Hashi to LayerZero, Chainlink CCIP, deBridge, Axelar and Vea. Each bridge delivers the hash of a message separately, and the message can be executed on the destination chain once the required number of bridges have delivered the same hash.

The contracts and the route deployment guide are in [veashi-contracts](/veashi-contracts/README.md). To integrate, use the [SDK](/veashi-sdk/README.md).

## Learn more

##### 🌐 [Website](https://vea.ninja)

##### 📖 [Vea documentation](https://docs.vea.ninja)

##### 🕵️ [Security disclosures](/SECURITY.md)

## Deployments

| Contracts | Networks                                                                                                                                                 | Addresses                                                                                           | Explorer                                                                             |
| --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| Vea       | Testnets only: Arbitrum Sepolia to Sepolia and to Chiado                                                                                                 | [contracts](contracts/README.md#deployed-addresses)                                                 | [Veashi Scanner](https://veashi-scan.netlify.app/vea), [VeaScan](https://veascan.io) |
| Veashi    | Mainnets: Ethereum, Arbitrum One, Base, Story, Tempo, Robinhood Chain and Arc. Testnets: Sepolia, Arbitrum Sepolia, Base Sepolia, Chiado and Arc Testnet | [veashi-contracts/broadcast](veashi-contracts/broadcast), one file per source and destination chain | [Veashi Scanner](https://veashi-scan.netlify.app)                                    |

The bots and the Veashi Scanner read from the [Envio indexer](envio-indexer/README.md).

## Content

| Package                                                 | Description                                                                                      |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| **[contracts](/contracts)**                             | Smart contracts of the Vea bridge protocol.                                                      |
| **[validator-cli](/validator-cli)**                     | Validator implementation in TypeScript capable of fulfilling the roles of Oracle and Challenger. |
| **[relayer-cli](/relayer-cli)**                         | Bot relaying the messages of verified Vea state roots, and executing Veashi messages.            |
| **[veascan-web](/veascan-web)**                         | Explorer of snapshot and messages crossing the Vea bridge.                                       |
| **[veashi-contracts](/veashi-contracts)**               | Veashi reporters and adapters, and the scripts that deploy a route.                              |
| **[veashi-sdk](/veashi-sdk)**                           | `@kleros/veashi-sdk`: contracts, types and route addresses of Veashi.                            |
| **[veashi-scanner](/veashi-scanner)**                   | Explorer of the messages sent through Veashi and of the Vea epochs.                              |
| **[envio-indexer](/envio-indexer)**                     | Indexer of the Vea inboxes and outboxes and of the Veashi messages.                              |
| **[relayer-subgraph-inbox](/relayer-subgraph-inbox)**   | Former subgraph of the bridge inbox for the relayer, replaced by envio-indexer.                  |
| **[veascan-subgraph-inbox](/veascan-subgraph-inbox)**   | Indexing of the bridge inbox for retrieval by the Veascan frontend.                              |
| **[veascan-subgraph-outbox](/veascan-subgraph-outbox)** | Indexing of the bridge outbox for retrieval by the Veascan frontend.                             |
| **[services](/services)**                               | Supporting services such as a graph-node container.                                              |

## Toolchain:

- Solidity v0.8
- Hardhat (Vea) and Foundry (Veashi)
- Ethers v6
- Chai + Mocha
- Node v24
- Typescript
- Yarn Berry without [PlugnPlay](https://yarnpkg.com/getting-started/migration/#switching-to-plugnplay)

## Contributing

### Prerequisites

- Install Node.js 24, the version in [.nvmrc](/.nvmrc): `nvm install` reads that file, and [Volta](https://volta.sh) reads the same version from the root `package.json`.
- Enable Yarn: `corepack enable` (not needed with Volta). The version is pinned in the root `package.json`.
- Install [Foundry](https://getfoundry.sh) to work on `veashi-contracts`, and run `git submodule update --init --recursive` before its first build.
- Install [Docker Desktop](https://www.docker.com/products/docker-desktop/) to run the local graph node.
- Shell utilities: [jq](https://stedolan.github.io/jq/), [yq](https://mikefarah.gitbook.io/yq/)
  - on Red Hat Linux: `sudo dnf install jq yq`
  - on Ubuntu Linux: `sudo snap install jq yq`
  - on MacOS via [brew](https://brew.sh/): `brew install jq yq`

### Install the dependencies

```bash
$ yarn install
```

### Run the tests

```bash
$ yarn workspace @kleros/vea-contracts build # generates the types the bots import
$ yarn workspace @kleros/vea-contracts test
$ yarn workspace @kleros/vea-validator-cli test
```

The `relayer-cli` tests also need its `RPC_*` variables and `PRIVATE_KEY` to be set, to any value. Each package's README has its own setup.

### [Hardhat CLI auto-completion](https://v2.hardhat.org/hardhat-runner/docs/guides/command-line-completion) (optional)

```bash
$ npm i -g hardhat-shorthand

$ hardhat-completion install
✔ Which Shell do you use ? · bash
✔ We will install completion to ~/.bashrc, is it ok ? (y/N) · true

$ exec bash
```
