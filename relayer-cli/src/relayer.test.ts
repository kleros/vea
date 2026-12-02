import { EventEmitter } from "events";
import { start } from "./relayer";
import { removeStaleLocks } from "./utils/lock";
import { runHashiExecutor } from "./utils/hashi";
import { relayBatch } from "./utils/relay";
import { sendHeartbeat } from "./utils/heartbeat";
import { BotEvents } from "./utils/botEvents";
import { delay, ShutdownManager, RelayerNetworkConfig } from "./utils/relayerHelpers";
import { Network } from "./consts/bridgeRoutes";

jest.mock("./utils/lock", () => ({
  ...jest.requireActual("./utils/lock"),
  removeStaleLocks: jest.fn().mockResolvedValue(undefined),
  releaseLock: jest.fn(),
}));
jest.mock("./utils/hashi", () => ({ runHashiExecutor: jest.fn().mockResolvedValue(undefined) }));
jest.mock("./utils/relay", () => ({ relayBatch: jest.fn(), relayAllFrom: jest.fn() }));
jest.mock("./utils/heartbeat", () => ({ sendHeartbeat: jest.fn().mockResolvedValue(undefined) }));
jest.mock("./utils/logger", () => ({ initialize: jest.fn() }));
jest.mock("./utils/relayerHelpers", () => ({
  ...jest.requireActual("./utils/relayerHelpers"),
  initialize: jest.fn().mockResolvedValue({ nonce: 0 }),
  updateStateFile: jest.fn().mockResolvedValue(undefined),
  setupExitHandlers: jest.fn().mockResolvedValue(undefined),
  delay: jest.fn(),
}));

type Deferred = { promise: Promise<void>; resolve: () => void };
const deferred = (): Deferred => {
  let resolve!: () => void;
  const promise = new Promise<void>((res) => (resolve = res));
  return { promise, resolve };
};
// Let every route loop take its next step: each wait (the mocked delay) ends on the next turn of the event loop
const nextTick = () => new Promise((resolve) => setImmediate(resolve));

const hashiRoute = (sourceChainId: number, targetChainId: number): RelayerNetworkConfig => ({
  sourceChainId,
  targetChainId,
  network: Network.TESTNET,
  senders: ["0x0000000000000000000000000000000000000000"],
  isHashi: true,
});
const veaRoute: RelayerNetworkConfig = {
  sourceChainId: 421614,
  targetChainId: 11155111,
  network: Network.TESTNET,
  senders: ["0x0000000000000000000000000000000000000000"],
};

const hashiTurns = (sourceChainId: number, targetChainId: number) =>
  (runHashiExecutor as jest.Mock).mock.calls.filter(
    ([args]) => args.sourceChainId === sourceChainId && args.targetChainId === targetChainId
  ).length;

describe("relayer", () => {
  describe("start", () => {
    let shutdownManager: ShutdownManager;
    let emitter: EventEmitter;

    beforeEach(() => {
      jest.clearAllMocks();
      shutdownManager = new ShutdownManager(false);
      emitter = new EventEmitter();
      (runHashiExecutor as jest.Mock).mockResolvedValue(undefined);
      (relayBatch as jest.Mock).mockResolvedValue(0);
      (delay as jest.Mock).mockImplementation(() => nextTick());
    });

    // Step the loops until the condition holds (or give up), then stop them
    const runUntil = async (condition: () => boolean, maxSteps = 200) => {
      for (let step = 0; step < maxSteps && !condition(); step++) {
        await nextTick();
      }
      shutdownManager.triggerShutdown();
    };

    it("removes stale locks once, before the first route is processed", async () => {
      const running = start({ networkConfigs: [hashiRoute(10200, 11155111)], shutdownManager, emitter });
      await runUntil(() => hashiTurns(10200, 11155111) >= 1);
      await running;

      expect(removeStaleLocks).toHaveBeenCalledTimes(1);
      expect(removeStaleLocks).toHaveBeenCalledWith(emitter);
      expect((removeStaleLocks as jest.Mock).mock.invocationCallOrder[0]).toBeLessThan(
        (runHashiExecutor as jest.Mock).mock.invocationCallOrder[0]
      );
    });

    it("keeps running the other routes and the Vea route while one route never finishes its turn", async () => {
      const stuck = deferred();
      (runHashiExecutor as jest.Mock).mockImplementation(async ({ sourceChainId }) => {
        if (sourceChainId === 4217) await stuck.promise; // e.g. an RPC that accepts the request and never answers
      });
      const networkConfigs = [veaRoute, hashiRoute(4217, 42161), hashiRoute(5042, 42161)];

      const running = start({ networkConfigs, shutdownManager, emitter });
      await runUntil(() => hashiTurns(5042, 42161) >= 5 && (relayBatch as jest.Mock).mock.calls.length >= 5);

      expect(hashiTurns(5042, 42161)).toBeGreaterThanOrEqual(5);
      expect((relayBatch as jest.Mock).mock.calls.length).toBeGreaterThanOrEqual(5);
      expect(hashiTurns(4217, 42161)).toBe(1);

      stuck.resolve();
      await running;
    });

    it("retries a failing route on its own and keeps the other routes running", async () => {
      (runHashiExecutor as jest.Mock).mockImplementation(async ({ sourceChainId }) => {
        if (sourceChainId === 4663) throw new Error("RPC down");
      });
      const failed: number[] = [];
      emitter.on(BotEvents.ROUTE_FAILED, (sourceChainId) => failed.push(sourceChainId));
      const networkConfigs = [hashiRoute(4663, 42161), hashiRoute(5042, 42161), veaRoute];

      const running = start({ networkConfigs, shutdownManager, emitter });
      await runUntil(() => hashiTurns(5042, 42161) >= 3 && hashiTurns(4663, 42161) >= 3);
      await running;

      expect(hashiTurns(4663, 42161)).toBeGreaterThanOrEqual(3);
      expect(hashiTurns(5042, 42161)).toBeGreaterThanOrEqual(3);
      expect((relayBatch as jest.Mock).mock.calls.length).toBeGreaterThanOrEqual(3);
      expect(failed.length).toBeGreaterThanOrEqual(3);
      expect(new Set(failed)).toEqual(new Set([4663]));
    });

    it("waits for each route's own next run: 5 minutes after a Hashi turn, after a failure, and the next epoch for Vea", async () => {
      (runHashiExecutor as jest.Mock).mockImplementation(async ({ sourceChainId }) => {
        if (sourceChainId === 4663) throw new Error("RPC down");
      });
      const waits: { [route: string]: number[] } = {};
      emitter.on(BotEvents.WAITING, (delayMs: number, route: string) => (waits[route] ??= []).push(delayMs));
      const networkConfigs = [hashiRoute(5042, 42161), hashiRoute(4663, 42161), veaRoute];

      const running = start({ networkConfigs, shutdownManager, emitter });
      await runUntil(() => Object.keys(waits).length === 3);
      await running;

      const fiveMinutes = 5 * 60 * 1000;
      expect(waits["5042->42161 Hashi"][0]).toBeGreaterThan(fiveMinutes - 1000);
      expect(waits["5042->42161 Hashi"][0]).toBeLessThanOrEqual(fiveMinutes);
      expect(waits["4663->42161 Hashi"][0]).toBeGreaterThan(fiveMinutes - 1000);
      expect(waits["4663->42161 Hashi"][0]).toBeLessThanOrEqual(fiveMinutes);
      // Sepolia's epoch is 7200 s: the Vea route waits for the next epoch plus 100 s
      expect(waits["421614->11155111 testnet"][0]).toBeGreaterThan(100 * 1000 - 1000);
      expect(waits["421614->11155111 testnet"][0]).toBeLessThanOrEqual((7200 + 100) * 1000);
    });

    it("sends the heartbeat every cycle while a route is stuck, and on stop", async () => {
      const stuck = deferred();
      (runHashiExecutor as jest.Mock).mockImplementation(() => stuck.promise);

      const running = start({ networkConfigs: [hashiRoute(4217, 42161)], shutdownManager, emitter });
      const heartbeats = () => (sendHeartbeat as jest.Mock).mock.calls.filter(([status]) => status === "running");
      await runUntil(() => heartbeats().length >= 3);
      stuck.resolve();
      await running;

      expect(heartbeats().length).toBeGreaterThanOrEqual(3);
      expect((delay as jest.Mock).mock.calls.some(([ms]) => ms === 5 * 60 * 1000)).toBe(true);
      const calls = (sendHeartbeat as jest.Mock).mock.calls;
      expect(calls[calls.length - 1][0]).toBe("stopped");
    });
  });
});
