// The catalog's curated seasonality and cost data must still be served
// when an optional upstream provider is slow or unavailable.
export async function optionalProvider<T>(name: string, work: Promise<T>, fallback: T, deadlineMs = 6_000): Promise<T> {
  let timeout: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      work,
      new Promise<T>((resolve) => {
        timeout = setTimeout(() => {
          console.warn(`[countries] ${name} timed out, using available data`);
          resolve(fallback);
        }, deadlineMs);
      }),
    ]);
  } catch (error) {
    console.warn(`[countries] ${name} unavailable, using available data`, error);
    return fallback;
  } finally {
    if (timeout) clearTimeout(timeout);
  }
}
