// apps/web/lib/providers/worldbank.ts
// Live GDP per capita (current US$) via World Bank API
// Indicator: NY.GDP.PCAP.CD
// Docs: https://datahelpdesk.worldbank.org/knowledgebase/articles/889392-api-documentation


// Type the global cache to silence TS on globalThis property access
declare global {
  // eslint-disable-next-line no-var
  var __wbGdpCache__: Map<string, { value?: number; ts: number }> | undefined;
}

const TTL_MS = 12 * 60 * 60 * 1000; // 12h cache

// Simple in-memory cache (per server instance)
type CacheEntry = { value?: number; ts: number };
type CacheMap = Map<string, CacheEntry>;
const g = globalThis as unknown as { __wbGdpCache__?: CacheMap };
const gdpCache: CacheMap = g.__wbGdpCache__ ?? new Map();
g.__wbGdpCache__ = gdpCache;

function normIso2(iso2: string) {
  return (iso2 || '').trim().toUpperCase();
}

async function fetchJson<T>(url: string): Promise<T> {
  const res = await fetch(url, { cache: 'no-store', signal: AbortSignal.timeout(5_000) });
  if (!res.ok) throw new Error(`WB fetch failed ${res.status} for ${url}`);
  return (await res.json()) as T;
}

type WbMeta = { page: number; pages: number; per_page: string; total: number };
// The data array contains points ordered by year desc in most cases
type WbPoint = { country: { id: string; value: string }; date: string; value: number | null };

/**
 * Get latest non-null GDP per capita (current US$) for a single ISO2 country.
 * Returns `undefined` when not available.
 */
export async function gdpPerCapitaUSD(iso2: string): Promise<number | undefined> {
  const key = normIso2(iso2);
  if (!key) return undefined;

  const now = Date.now();
  const cached = gdpCache.get(key);
  if (cached && now - cached.ts < TTL_MS) return cached.value;

  try {
    // pull enough years to find a recent non-null value
    const url = `https://api.worldbank.org/v2/country/${key}/indicator/NY.GDP.PCAP.CD?format=json&per_page=70`;
    const json = await fetchJson<[WbMeta, WbPoint[]]>(url);
    const points = Array.isArray(json?.[1]) ? (json[1] as WbPoint[]) : [];
    // Find the most recent non-null value
    let latest: number | undefined = undefined;
    for (const p of points) {
      if (p.value != null) { latest = Number(p.value); break; }
    }
    gdpCache.set(key, { value: latest, ts: now });
    return latest;
  } catch (e) {
    // cache the miss briefly to avoid hammering
    gdpCache.set(key, { value: undefined, ts: now });
    return undefined;
  }
}

// Public, non-personal data only. Coalesce simultaneous cold requests and
// use World Bank's documented most-recent-non-empty-values query.
let allCountriesInFlight: Promise<void> | undefined;
let allCountriesFetchedAt = 0;
let allCountriesRetryAfter = 0;

function refreshAllCountries(): Promise<void> {
  if (allCountriesInFlight) return allCountriesInFlight;
  const request = (async () => {
    const url = 'https://api.worldbank.org/v2/country/all/indicator/NY.GDP.PCAP.CD?format=json&mrnev=1&per_page=1000';
    const first = await fetchJson<[WbMeta, WbPoint[]]>(url);
    if (!first?.[0] || !Array.isArray(first[1])) throw new Error('Invalid World Bank response');
    const points = [...first[1]];
    const pages = Number(first[0].pages);
    if (!Number.isInteger(pages) || pages < 1 || pages > 10) throw new Error('Invalid World Bank page count');
    for (let page = 2; page <= pages; page++) {
      const next = await fetchJson<[WbMeta, WbPoint[]]>(`${url}&page=${page}`);
      if (!Array.isArray(next?.[1])) throw new Error('Invalid World Bank page');
      points.push(...next[1]);
    }
    const latest = new Map<string, WbPoint>();
    for (const point of points) {
      const iso = normIso2(point.country?.id ?? '');
      if (!/^[A-Z]{2}$/.test(iso) || point.value == null || !Number.isFinite(Number(point.value))) continue;
      const previous = latest.get(iso);
      if (!previous || Number(point.date) > Number(previous.date)) latest.set(iso, point);
    }
    const ts = Date.now();
    for (const [iso, point] of latest) gdpCache.set(iso, { value: Number(point.value), ts });
    allCountriesFetchedAt = ts;
  })().finally(() => { allCountriesInFlight = undefined; });
  allCountriesInFlight = request;
  return request;
}

/**
 * Batch helper: one paginated public dataset query instead of a request per
 * country. If the provider is down, use previously cached observations;
 * do not fan out hundreds of fallback requests during an outage.
 */
export async function gdpPerCapitaMap(iso2s: string[]): Promise<Record<string, number>> {
  const out: Record<string, number> = {};
  const unique = Array.from(new Set(iso2s.map(normIso2))).filter(Boolean);
  if (!unique.length) return out;
  if (unique.length === 1) {
    const value = await gdpPerCapitaUSD(unique[0]);
    if (typeof value === 'number' && Number.isFinite(value)) out[unique[0]] = value;
    return out;
  }
  const now = Date.now();
  if (now >= allCountriesRetryAfter && now - allCountriesFetchedAt >= TTL_MS &&
      unique.some(iso => !gdpCache.has(iso) || now - gdpCache.get(iso)!.ts >= TTL_MS)) {
    try { await refreshAllCountries(); } catch {
      // Avoid immediately retrying a failed provider for every visitor.
      allCountriesRetryAfter = Date.now() + 30_000;
    }
  }
  for (const iso of unique) {
    const value = gdpCache.get(iso)?.value;
    if (typeof value === 'number' && Number.isFinite(value)) out[iso] = value;
  }
  return out;
}

// Back-compat / clearer name used by the route
export async function gdpPerCapitaUSDMap(
  iso2s: string[]
): Promise<Record<string, number>> {
  return gdpPerCapitaMap(iso2s);
}
