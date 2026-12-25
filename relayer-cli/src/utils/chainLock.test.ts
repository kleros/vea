import { withChainLock } from "./chainLock";

type Deferred = { promise: Promise<void>; resolve: () => void; reject: (error: Error) => void };
const deferred = (): Deferred => {
  let resolve!: () => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<void>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
};
const settle = () => new Promise((resolve) => setImmediate(resolve));

describe("withChainLock", () => {
  it("runs calls for the same chain one after the other, in call order", async () => {
    const first = deferred();
    const started: string[] = [];
    const a = withChainLock(42161, async () => {
      started.push("a");
      await first.promise;
      return "a";
    });
    const b = withChainLock(42161, async () => {
      started.push("b");
      return "b";
    });

    await settle();
    expect(started).toEqual(["a"]);

    first.resolve();
    await expect(a).resolves.toBe("a");
    await expect(b).resolves.toBe("b");
    expect(started).toEqual(["a", "b"]);
  });

  it("runs calls for different chains at the same time", async () => {
    const held = deferred();
    const started: number[] = [];
    const a = withChainLock(42161, async () => {
      started.push(42161);
      await held.promise;
    });
    const b = withChainLock(1, async () => {
      started.push(1);
    });

    await b;
    expect(started).toEqual([42161, 1]);

    held.resolve();
    await a;
  });

  it("frees the chain for the next call when a call throws, and passes the error on", async () => {
    const failing = deferred();
    const a = withChainLock(8453, async () => failing.promise);
    const b = withChainLock(8453, async () => "after");

    failing.reject(new Error("send failed"));

    await expect(a).rejects.toThrow("send failed");
    await expect(b).resolves.toBe("after");
  });

  it("frees the chain when a call throws synchronously", async () => {
    const a = withChainLock(4217, () => {
      throw new Error("bad input");
    });

    await expect(a).rejects.toThrow("bad input");
    await expect(withChainLock(4217, async () => "next")).resolves.toBe("next");
  });
});
