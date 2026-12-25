// The tail of each chain's queue: it settles once every call queued so far for that chain has settled
const queues = new Map<number, Promise<void>>();

/**
 * Run fn once every earlier call for the same chain has settled, so calls for one chain never overlap; calls for
 * different chains run at the same time. Every route signs with the one PRIVATE_KEY and ethers reads the pending nonce
 * for each send, so two routes sending on one chain at once could pick the same nonce.
 * A call that throws still frees the chain for the next one.
 * @param chainId The chain the transactions go to
 * @param fn The work to run alone on that chain
 * @returns What fn returns
 */
export async function withChainLock<T>(chainId: number, fn: () => Promise<T>): Promise<T> {
  const previous = queues.get(chainId) ?? Promise.resolve();
  let release!: () => void;
  const done = new Promise<void>((resolve) => (release = resolve));
  const tail = previous.then(() => done);
  queues.set(chainId, tail);
  await previous;
  try {
    return await fn();
  } finally {
    release();
    if (queues.get(chainId) === tail) queues.delete(chainId);
  }
}
