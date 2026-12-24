import gdpData from '@/data/sources/gdp_ppp.json';
import visaData from '@/data/sources/visa_us.json';
import seasonalityData from '@/data/sources/seasonality.json';
import directFlightData from '@/data/sources/direct_flight.json';
import infrastructureData from '@/data/sources/infrastructure.json';
import type { CountryFacts, VisaEase } from '@travel-af/shared';

// Minimal shape used from advisories; duplicated locally to avoid cross-importing route code
export type Advisory = {
  iso2?: string;
  level?: 1 | 2 | 3 | 4;
  summary?: string;
  url?: string;
};

// Numeric visa score expected by the scorer (0..100)
// We keep the original categorical value only internally for mapping.

type AdvisoryMap = Record<string, Advisory>;

// --- helpers ---------------------------------------------------------------


const clamp = (x: number, lo = 0, hi = 100) => Math.max(lo, Math.min(hi, x));

const advisoryToPct = (lvl?: 1 | 2 | 3 | 4) =>
  (!lvl ? undefined : clamp(((5 - lvl) / 4) * 100));

function visaCategoryToScore(v: VisaEase | undefined): number {
  switch (v) {
    case 'visa_free': return 100;
    case 'eta': return 85;
    case 'voa': return 70; // visa on arrival
    case 'visa_required': return 30;
    default: return 50; // unknown
  }
}

function affordabilityFromGdpMap(gdp: Record<string, number>, iso2: string, range: { min: number; max: number } | undefined): { afford?: number, raw?: number } {
  if (!range || range.min === range.max) return { afford: undefined };
  const { min, max } = range;
  const raw = gdp[iso2];
  if (!Number.isFinite(raw)) return { afford: undefined };
  // Normalize: higher GDP PPP => less affordable. Map to 0..100 where 100=cheapest
  const norm = (raw - min) / (max - min);
  const afford = clamp(100 * (1 - norm));
  return { afford, raw };
}

function seasonalityScoreForNow(entry: number | number[] | undefined, now = new Date()): number | undefined {
  if (entry == null) return undefined;
  if (Array.isArray(entry)) {
    const month = now.getMonth() + 1; // 1..12
    return entry.includes(month) ? 100 : 50;
  }
  // already a 0..100 score
  return clamp(entry);
}

// --- main loader -----------------------------------------------------------

export async function loadFacts(iso2List: string[], advisories: Advisory[]): Promise<Record<string, CountryFacts>> {
  // Advisory lookup by ISO2 (uppercased)
  const advByIso: AdvisoryMap = {};
  for (const a of advisories) {
    if (a.iso2) advByIso[a.iso2.toUpperCase()] = a;
  }

  // Import local datasets statically so serverless deployments always include
  // them. Previously a missing working-directory file silently returned {}.
  const gdp = gdpData as Record<string, number>;
  const visaRaw = visaData as Record<string, VisaEase>;
  const seasonalityRaw = seasonalityData as Record<string, number | number[]>;
  const directFlightRaw = directFlightData as Record<string, number | boolean>;
  const infrastructureRaw = infrastructureData as Record<string, number>;

  const gdpValues = Object.values(gdp).filter(Number.isFinite);
  const gdpRange = gdpValues.length < 2 ? undefined : {
    min: Math.min(...gdpValues),
    max: Math.max(...gdpValues),
  };
  const out: Record<string, CountryFacts> = {};

  for (const iso2Raw of iso2List) {
    const iso2 = iso2Raw.toUpperCase();
    const adv = advByIso[iso2];

    const { afford, raw } = affordabilityFromGdpMap(gdp, iso2, gdpRange);

    // seasonality normalization
    const season = seasonalityScoreForNow(seasonalityRaw[iso2]);

    // visa score
    const visaCat = (visaRaw[iso2] ?? 'unknown') as VisaEase;
    const visaScore = visaCategoryToScore(visaCat);

    // direct flight: accept boolean or numeric 0..100
    const dfVal = directFlightRaw[iso2];
    const directFlight = typeof dfVal === 'boolean'
      ? (dfVal ? 100 : 40)
      : (Number.isFinite(dfVal as number) ? clamp(dfVal as number) : undefined);

    const infra = Number.isFinite(infrastructureRaw[iso2]) ? clamp(infrastructureRaw[iso2]) : undefined;
    // compute advisory score safely
    const advisoryScore =
      adv?.level != null
        ? advisoryToPct(adv.level)
        : undefined;

    out[iso2] = {
      iso2,
      // advisory
      advisoryLevel: adv?.level ?? undefined,
      advisoryScore,
      advisorySummary: adv?.summary ?? undefined,
      advisoryUrl: adv?.url ?? undefined,

      // logistics & experience
      seasonality: season,
      visaEase: visaScore,
      affordability: afford,
      directFlight,
      infrastructure: infra,

      // raw references kept (handy for detail pages)
      // homicidesPer100k: Number.isFinite(homicides[iso2]) ? homicides[iso2] : undefined,
      // gdpPppPerCapita: raw,
      // englishProficiency: Number.isFinite(epi[iso2]) ? clamp(epi[iso2]) : undefined,
      // visaEaseUS: visaCat,
    };
  }
  return out;
}
