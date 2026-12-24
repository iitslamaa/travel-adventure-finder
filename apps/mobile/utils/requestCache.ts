// Small, memory-only cache for read-only public data. Requests for the same
// scope share a promise, and rejected requests never poison the cache.
export function createRequestCache<T>(load: (key: string) => Promise<T>, ttlMs: number, now = Date.now) {
  const entries = new Map<string, { value: T; expiresAt: number }>();
  const pending = new Map<string, Promise<T>>();

  return {
    peek(key: string): T | undefined {
      return entries.get(key)?.value;
    },
    get(key: string): Promise<T> {
      const cached = entries.get(key);
      if (cached && now() < cached.expiresAt) return Promise.resolve(cached.value);
      const existing = pending.get(key);
      if (existing) return existing;
      const request = Promise.resolve().then(() => load(key)).then(value => {
        entries.delete(key);
        entries.set(key, { value, expiresAt: now() + ttlMs });
        // Bound the memory even if multiple accounts are used on one device.
        if (entries.size > 4) entries.delete(entries.keys().next().value!);
        return value;
      }).finally(() => {
        if (pending.get(key) === request) pending.delete(key);
      });
      pending.set(key, request);
      return request;
    },
  };
}
