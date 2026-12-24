import { useEffect, useMemo, useState } from 'react';
import { useScorePreferences } from '../context/ScorePreferencesContext';
import { useAuth } from '../context/AuthContext';
import { Country } from '../types/Country';
import { applyScoreToCountry } from '../utils/scoring';
import { createRequestCache } from '../utils/requestCache';

type UseCountriesOptions = {
  excludeVisitedCountries?: boolean;
};

function iso2ToFlagEmoji(iso2?: string) {
  if (!iso2 || iso2.length !== 2) return undefined;
  return iso2
    .toUpperCase()
    .split('')
    .map(char => String.fromCodePoint(127397 + char.charCodeAt(0)))
    .join('');
}

const publicCountryCache = createRequestCache<Country[]>(async () => {
  const res = await fetch('https://travel-scorer.vercel.app/api/countries', {
    headers: { Accept: 'application/json' },
  });
  if (!res.ok) throw new Error(`API error: ${res.status}`);
  const data = await res.json();
  if (!Array.isArray(data)) throw new Error('Invalid countries response');
  return data.map((c: Country) => ({
    ...c,
    iso2: c.iso2?.toUpperCase(),
    flagEmoji: iso2ToFlagEmoji(c.iso2?.toUpperCase()),
  }));
}, 60_000);

const EMPTY_COUNTRIES: Country[] = [];

export function useCountries(options: UseCountriesOptions = {}) {
  const { weights, selectedMonth, excludeVisitedCountries } = useScorePreferences();
  const { session, visitedIsoCodes } = useAuth();
  const scope = session?.user?.id ?? 'guest';
  const [state, setState] = useState(() => ({
    scope, countries: publicCountryCache.peek(scope) ?? EMPTY_COUNTRIES,
    loading: !publicCountryCache.peek(scope),
  }));
  const currentState = state.scope === scope ? state : undefined;
  const rawCountries = currentState?.countries ?? publicCountryCache.peek(scope) ?? EMPTY_COUNTRIES;
  const loading = currentState?.loading ?? rawCountries.length === 0;

  useEffect(() => {
    let active = true;
    const cached = publicCountryCache.peek(scope);
    setState(previous => previous.scope === scope && previous.countries === cached
      ? previous
      : { scope, countries: cached ?? EMPTY_COUNTRIES, loading: !cached });
    publicCountryCache.get(scope).then(
      countries => {
        if (active) setState(previous =>
          previous.scope === scope && previous.countries === countries && !previous.loading
            ? previous : { scope, countries, loading: false });
      },
      () => {
        if (active) setState({ scope, countries: cached ?? EMPTY_COUNTRIES, loading: false });
      }
    );
    return () => { active = false; };
  }, [scope]);

  const countries = useMemo(
    () => {
      const shouldExcludeVisited =
        options.excludeVisitedCountries && excludeVisitedCountries;
      const visitedSet = new Set(visitedIsoCodes.map(code => code.toUpperCase()));
      const baseCountries = shouldExcludeVisited
        ? rawCountries.filter(country => !visitedSet.has(country.iso2?.toUpperCase() ?? ''))
        : rawCountries;

      return baseCountries.map(country =>
        applyScoreToCountry(country, weights, selectedMonth)
      );
    },
    [
      excludeVisitedCountries,
      options.excludeVisitedCountries,
      rawCountries,
      selectedMonth,
      visitedIsoCodes,
      weights,
    ]
  );

  return { countries, loading };
}
