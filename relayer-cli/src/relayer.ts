require("dotenv").config();
import { EventEmitter } from "node:events";
import { ethers } from "ethers";
import { relayBatch, relayAllFrom } from "./utils/relay";
import {
  initialize as initializeNonces,
  updateStateFile,
  delay,
  setupExitHandlers,
  ShutdownManager,
  getNetworkConfig,
  RelayerNetworkConfig,
} from "./utils/relayerHelpers";
import { initialize as initializeEmitter } from "./utils/logger";
import { BotEvents } from "./utils/botEvents";
import { getEpochPeriod, Network } from "./consts/bridgeRoutes";
import { runHashiExecutor } from "./utils/hashi";
import { sendHeartbeat } from "./utils/heartbeat";
import { releaseLock, LockfileExistsError, removeStaleLocks } from "./utils/lock";

interface RelayerConfig {
  networkConfigs: RelayerNetworkConfig[];
  shutdownManager: ShutdownManager;
  emitter: EventEmitter;
}

const HASHI_CYCLE_TIME_MS = 5 * 60 * 1000; // 5 minutes

/**
 * Start the relayer. Each route runs its own loop, so a route that is slow, stuck or failing never delays another route
 * or the Vea routes. Only transactions wait for each other: routes sending on the same chain take turns (chainLock).
 * @param config.networkConfigs The network configurations retrieved from the env.
 * @param config.shutdownManager The shutdown manager
 * @param config.emitter The event emitter
 */
export async function start({ networkConfigs, shutdownManager, emitter }: RelayerConfig) {
  const HEARTBEAT_URL = process.env.HEARTBEAT_URL;
  await sendHeartbeat("started", HEARTBEAT_URL!);
  initializeEmitter(emitter);
  // A process killed without its exit handlers (SIGKILL, OOM) leaves its locks behind; clear them before any route runs
  await removeStaleLocks(emitter);
  await setupExitHandlers(shutdownManager, emitter);
  await Promise.all([
    sendHeartbeats(shutdownManager, HEARTBEAT_URL!),
    ...networkConfigs.map((networkConfig) => runRoute(networkConfig, shutdownManager, emitter)),
  ]);
  await sendHeartbeat("stopped", HEARTBEAT_URL!);
}

/**
 * Ping the heartbeat URL every cycle until shutdown.
 */
async function sendHeartbeats(shutdownManager: ShutdownManager, heartbeatURL: string) {
  while (!shutdownManager.getIsShuttingDown()) {
    await sendHeartbeat("running", heartbeatURL);
    await delay(HASHI_CYCLE_TIME_MS);
  }
}

/**
 * Run one route until shutdown: process it, then wait until it is due again. A failing route is retried next cycle.
 * @param networkConfig The route
 * @param shutdownManager The shutdown manager
 * @param emitter The event emitter
 */
async function runRoute(networkConfig: RelayerNetworkConfig, shutdownManager: ShutdownManager, emitter: EventEmitter) {
  while (!shutdownManager.getIsShuttingDown()) {
    let nextRun: number;
    try {
      nextRun = await processNetworkConfig(networkConfig, emitter);
    } catch (e) {
      const { sourceChainId, targetChainId, network } = networkConfig;
      emitter.emit(BotEvents.ROUTE_FAILED, sourceChainId, targetChainId, network, e);
      nextRun = Date.now() + HASHI_CYCLE_TIME_MS;
    }
    const delayMs = Math.max(0, nextRun - Date.now());
    emitter.emit(BotEvents.WAITING, delayMs, routeLabel(networkConfig));
    await delay(delayMs);
  }
}

const routeLabel = ({ sourceChainId, targetChainId, network, isHashi }: RelayerNetworkConfig) =>
  `${sourceChainId}->${targetChainId} ${isHashi ? "Hashi" : network}`;

/**
 * Process the network configuration
 * @param networkConfig The network configuration
 * @param shutdownManager The shutdown manager
 * @param emitter The event emitter
 * @param currentDelay The current delay
 * @returns The new delay
 */
async function processNetworkConfig(networkConfig: RelayerNetworkConfig, emitter: EventEmitter): Promise<number> {
  const { sourceChainId, targetChainId, network, senders, isHashi } = networkConfig;
  const logNetwork = isHashi ? `${sourceChainId}->${targetChainId} Hashi` : network;
  emitter.emit(BotEvents.STARTED, targetChainId, logNetwork);
  const maxBatchSize = 10; // 10 messages per batch
  try {
    if (isHashi) {
      await runHashiExecutor({
        sourceChainId,
        targetChainId,
        network,
        emitter,
      });
      return Date.now() + HASHI_CYCLE_TIME_MS;
    }

    let { nonce } = await initializeNonces(sourceChainId, targetChainId, network, emitter);
    const toRelayAll = senders[0] === ethers.ZeroAddress;
    nonce = toRelayAll
      ? await relayBatch({ targetChainId, network, nonce, maxBatchSize, emitter })
      : await relayAllFrom(targetChainId, network, nonce, senders, emitter);

    await updateStateFile(sourceChainId, targetChainId, Math.floor(Date.now() / 1000), nonce, network, emitter);

    if (network === Network.DEVNET) {
      return Date.now() + 1000 * 60 * 2; // 2 min for devnet
    } else {
      const currentTS = Math.floor(Date.now() / 1000);
      const epochPeriod = getEpochPeriod(targetChainId);
      const timeLeft = (epochPeriod - (currentTS % epochPeriod)) * 1000 + 100 * 1000;
      return Date.now() + timeLeft;
    }
  } catch (e) {
    emitter.emit(BotEvents.ERROR_CONTEXT, sourceChainId + "->" + targetChainId, network);
    // Release this run's lock so the next cycle can retry; a LockfileExistsError means another process holds it
    if (!(e instanceof LockfileExistsError)) {
      releaseLock(isHashi ? "hashi" : network, sourceChainId, targetChainId);
      emitter.emit(BotEvents.LOCK_RELEASED);
    }
    throw e;
  }
}

if (require.main === module) {
  const emitter = new EventEmitter();
  const shutdownManager = new ShutdownManager(false);
  const networkConfigs = getNetworkConfig();
  const testnetRelayerConfig: RelayerConfig = {
    networkConfigs,
    shutdownManager,
    emitter,
  };
  start(testnetRelayerConfig).catch((error) => {
    console.error(error);
    process.exit(1);
  });
}
