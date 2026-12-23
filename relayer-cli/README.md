# Vea Relayer Bot

Relays messages from VeaInbox contracts on source chains to VeaOutbox contracts on destination chains. Supports both standard Vea relay and Hashi-based message execution.

## How it works

Each configured route runs in its own loop:

1. **Standard relay** — reads the latest snapshot root from the subgraph, batches unrelayed messages, and submits them via `TransactionBatcher`. A testnet route runs again after the next epoch, a devnet route after 2 minutes.
2. **Hashi executor** — scans `MessageDispatched` logs on the source chain, checks threshold via the Hashi contract, and executes eligible messages on the target chain via the Yaru contract. It runs again 5 minutes after each turn.

Hashi pairs are configured separately (see `HASHI_CHAINS` below). A route whose turn fails is retried 5 minutes later.

Routes run at the same time, so a route that is slow, stuck on an RPC or failing does not delay the others. Only sending waits: every route signs with `PRIVATE_KEY`, so routes that send on the same chain take turns (a Vea relay and the Hashi routes that target Sepolia, for example), and one route's transaction (up to 5 minutes for its confirmation) can hold the next route's send on that chain.

### Hashi checkpoints

Each Hashi route keeps its last scanned source block in `STATE_DIR/hashi_<source>_<target>.json`. The next scan starts one block above it, so a message dispatched at or below that block is never seen. Without the file the route scans from block 0, at most 1,000,000 blocks per cycle.

`state/` has a file for every route in `.env.dist`. Each one starts at the source chain's finalized head of the day it was written, or lower, just before an older message that the relayer should still execute (threshold met and not executed yet, or dispatched within the week before).

A fresh Docker `relayer-state` volume is filled from `state/`; a volume that already exists is not. To add routes to an existing volume, stop the relayer and copy in the `state/` file of every route that has not run on that volume yet, replacing an old file of that route if one is there. Keep the files of the routes that are already running (they hold the live checkpoints), and never copy the `*.pid` lock files. A route far behind its head catches up 1,000,000 blocks per cycle; set `RELAYER_ENVIO_YAHO` to read the messages from the Envio indexer instead.

## Environment variables

### Required

| Variable                               | Description                                                                     |
| -------------------------------------- | ------------------------------------------------------------------------------- |
| `PRIVATE_KEY`                          | Wallet private key used to sign relay transactions                              |
| `ENVIO_URL`                            | GraphQL endpoint of the merged Envio indexer (envio-indexer)                    |
| `STATE_DIR`                            | Absolute path to the directory where state files are stored (must end with `/`) |
| `TRANSACTION_BATCHER_CONTRACT_SEPOLIA` | TransactionBatcher address on Sepolia                                           |
| `TRANSACTION_BATCHER_CONTRACT_CHIADO`  | TransactionBatcher address on Chiado                                            |
| `RPC_SEPOLIA`                          | Comma-separated RPC URL(s) for Sepolia                                          |
| `RPC_CHIADO`                           | Comma-separated RPC URL(s) for Chiado                                           |
| `RPC_ARBITRUM_SEPOLIA`                 | Comma-separated RPC URL(s) for Arbitrum Sepolia                                 |

### Hashi route RPCs

Each chain on a configured `HASHI_CHAINS` pair needs its RPC variable set (comma-separated URL(s); the next URL is tried when a request fails in transport, not when the RPC answers with a JSON-RPC error). The Hashi executor derives the Yaho/Yaru/Hashi addresses for the pair from `@kleros/veashi-sdk`; only the RPC wiring lives in the relayer.

| Variable               | Chain            | Chain ID |
| ---------------------- | ---------------- | -------- |
| `RPC_ETH`              | Ethereum         | 1        |
| `RPC_STORY`            | Story            | 1514     |
| `RPC_TEMPO`            | Tempo            | 4217     |
| `RPC_ROBINHOOD`        | Robinhood Chain  | 4663     |
| `RPC_ARC`              | Arc              | 5042     |
| `RPC_BASE`             | Base             | 8453     |
| `RPC_CHIADO`           | Chiado           | 10200    |
| `RPC_ARBITRUM_ONE`     | Arbitrum One     | 42161    |
| `RPC_BASE_SEPOLIA`     | Base Sepolia     | 84532    |
| `RPC_ARBITRUM_SEPOLIA` | Arbitrum Sepolia | 421614   |
| `RPC_ARC_TESTNET`      | Arc Testnet      | 5042002  |
| `RPC_SEPOLIA`          | Sepolia          | 11155111 |

### Chain selection

| Variable       | Description                                                                                                                         |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `VEA_CHAINS`   | Comma-separated `sourceChainId-targetChainId` pairs to relay messages on (e.g. `421614-11155111,421614-10200`)                      |
| `HASHI_CHAINS` | Comma-separated `sourceChainId-targetChainId` pairs for Hashi execution; `.env.dist` lists every route in `@kleros/veashi-sdk` (27) |

### Sender filtering

Each network type is enabled by setting its sender list. Use `0x0000000000000000000000000000000000000000` (zero address) to relay for all senders. Leave unset to disable that network.

| Variable                   | Description                                                         |
| -------------------------- | ------------------------------------------------------------------- |
| `SENDER_ADDRESSES_DEVNET`  | Comma-separated sender addresses for devnet                         |
| `SENDER_ADDRESSES_TESTNET` | Comma-separated sender addresses for testnet                        |
| `SENDER_ADDRESSES_HASHI`   | Any value enables the Hashi executor (it does not filter by sender) |

### Optional

| Variable             | Description                                                                                                                    |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `HEARTBEAT_URL`      | URL to ping on start, every 5 minutes while running, and on stop                                                               |
| `LOCAL_DEPLOY`       | Set to `true` to enable pino-pretty coloured log output                                                                        |
| `RELAYER_ENVIO_YAHO` | Envio GraphQL endpoint with the Yaho `MessageDispatched` events (envio-indexer); unset, the Hashi executor scans logs over RPC |

## Running locally

Generate contract types(from root):

```bash
yarn install
cd contracts
yarn build
```

Run relayer:

```bash
cp .env.dist .env      # fill in your values
yarn start-relayer
```

## Docker

Create the env file first — both compose files declare it as required, so they
fail immediately without it. From the repo root:

```bash
cp relayer-cli/.env.dist relayer-cli/.env
```

Run the image published to GHCR (from the repo root). Compose pulls `:latest`, the newest
release; `:dev` follows the `dev` branch and `:<version>` (e.g. `:0.4.0`) pins a release.

```bash
docker compose up relayer
```

Or build it from this working tree instead:

```bash
docker compose -f docker-compose.build.yml build relayer
docker compose -f docker-compose.build.yml up relayer
```

Both compose files set `STATE_DIR` to the in-container state directory and
persist it in the `relayer-state` volume; the `STATE_DIR` value in `.env` is
used only when running the relayer outside Docker.

## Tests

Generate contract types before running tests if not generated :

```bash
yarn test                          # all tests
yarn test src/utils/relay.test.ts  # specific file
yarn test --coverage               # with coverage report
```
