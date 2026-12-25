import * as fs from "fs";
import * as path from "path";
import { parse } from "dotenv";
import { ROUTES, getYaho, getHashi } from "@kleros/veashi-sdk";
import { getHashiBridgeConfig } from "./bridgeRoutes";
import { SDK_ROUTES, SDK_ROUTE_ADDRESSES, RPC_ENV_BY_CHAIN_ID, routeChainIds } from "../../tests/hashi/sdkRoutes";

const envDist = parse(fs.readFileSync(path.join(__dirname, "../../../.env.dist")));
const rpcVariables = Object.values(RPC_ENV_BY_CHAIN_ID);

describe("getHashiBridgeConfig", () => {
  const savedEnv = { ...process.env };

  beforeEach(() => {
    for (const name of rpcVariables) {
      delete process.env[name];
    }
  });

  afterEach(() => {
    process.env = { ...savedEnv };
  });

  it("the SDK has exactly the routes the relayer runs", () => {
    expect(Object.keys(ROUTES).sort()).toEqual(SDK_ROUTES);
  });

  it("has the 0.1.1 addresses where 0.1.0 was wrong", () => {
    // 0.1.0 had Yaho 0x2EB77941... on 42161-4663 and Hashi 0x48800eBE... (no checkHashWithThresholdFromAdapters) on Sepolia
    expect(getYaho(42161, 4663)).toBe("0xd578fa969579CB7b560446D486C8451cd454C8cd");
    expect(getHashi(421614, 11155111)).toBe("0x78E4ae687De18B3B71Ccd0e8a3A76Fed49a02A02");
  });

  it.each(SDK_ROUTES)("returns the route's own Yaho, Yaru and Hashi and the RPCs of both chains for %s", (route) => {
    const [sourceChainId, targetChainId] = routeChainIds(route);
    for (const name of rpcVariables) {
      process.env[name] = `https://${name.toLowerCase()}.test, https://${name.toLowerCase()}-backup.test`;
    }
    const sourceVariable = RPC_ENV_BY_CHAIN_ID[sourceChainId].toLowerCase();
    const targetVariable = RPC_ENV_BY_CHAIN_ID[targetChainId].toLowerCase();
    const { yaho, yaru, hashi } = SDK_ROUTE_ADDRESSES[route];

    expect(getHashiBridgeConfig(sourceChainId, targetChainId)).toEqual({
      sourceChainId,
      targetChainId,
      sourceRPC: [`https://${sourceVariable}.test`, `https://${sourceVariable}-backup.test`],
      targetRPC: [`https://${targetVariable}.test`, `https://${targetVariable}-backup.test`],
      yahoAddress: yaho,
      yaruAddress: yaru,
      hashiAddress: hashi,
    });
  });

  it("has both RPCs on every route when only the RPC variables of .env.dist are set", () => {
    for (const name of Object.keys(envDist).filter((key) => key.startsWith("RPC_"))) {
      process.env[name] = "https://rpc.test";
    }
    const missing = SDK_ROUTES.filter((route) => {
      const config = getHashiBridgeConfig(...routeChainIds(route));
      return !config?.sourceRPC || !config?.targetRPC;
    });
    expect(missing).toEqual([]);
  });

  it("returns undefined for a route the SDK does not have", () => {
    process.env.RPC_ETH = "https://rpc.test";
    process.env.RPC_CHIADO = "https://rpc.test";
    expect(getHashiBridgeConfig(1, 10200)).toBeUndefined();
    expect(getHashiBridgeConfig(10200, 421614)).toBeUndefined();
  });
});

describe(".env.dist", () => {
  it("HASHI_CHAINS lists every SDK route", () => {
    expect(envDist.HASHI_CHAINS.split(",")).toEqual(SDK_ROUTES);
  });
});

describe("state/", () => {
  // Without a state file a route starts scanning at block 0, which takes days to reach the head
  it.each(SDK_ROUTES)("has a Hashi checkpoint for %s", (route) => {
    const [sourceChainId, targetChainId] = routeChainIds(route);
    const stateFile = path.join(__dirname, "../../../state", `hashi_${sourceChainId}_${targetChainId}.json`);
    const state = JSON.parse(fs.readFileSync(stateFile, "utf8"));

    expect(Number.isInteger(state.hashiBlockNumber) && state.hashiBlockNumber > 0).toBe(true);
    expect(state.hashiMessages).toEqual(expect.any(Array));
  });
});
