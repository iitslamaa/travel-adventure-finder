# Native iOS reliability audit

## First-install country catalog

An anonymous request to the production `/api/countries` endpoint on December 24, 2026 returned 250 destinations with scores and seasonal metadata, but took approximately 9.5 seconds. A single observation is not a latency benchmark, and it does not independently reproduce every reported first-install failure. The native path also performed an authenticated session check before the public request. With no valid disk cache, timeout, a partial payload, or a provider failure could leave Discovery, country details, the map and seasonality empty.

- Load a bundled, public 250-destination snapshot immediately on a clean install or when the cached response is invalid. It was generated from the anonymous API and repository currency seeds with `scripts/generate-ios-country-bootstrap.py`. It carries curated month data, country metadata and estimated affordability only; no personal settings, live safety advisories, or visa advice. The preview is explicitly labeled as a limited score, and is replaced by a usable live catalog when available. Normal local score preferences continue to be applied.
- The public native request no longer requires an authenticated session. Retain a usable cached catalog on any failure; validate completeness, identifiers, and finite numeric scores before admitting a response; keep the conditional response validator consistent with the disk write. The bundled preview is not persisted as a successful server response.
- Bound optional server-side advisory, visa, GDP, FX, and preference lookups independently. Static imports ensure checked-in core facts/cost datasets are included in serverless deployments. The public endpoint adds the currency code. Guard malformed code points, duplicate advisory-only countries, and invalid month values.

## Other correctness fixes

- Preserve the visited-country exclusion when seasonal results refresh; reconcile an open country drawer against new results. Fix all-year seasonality grouping and score sort direction (descending remains the default, with missing scores last).
- Re-read the shared catalog in trip planning instead of freezing an empty lookup for the lifetime of the app.
- Currency presentation uses the actual converted value/currency pair; if the exchange rate is unavailable, display the original USD amount as USD instead of incorrectly labeling it in another currency. Existing expense entries, shares, and original currencies are not rewritten.
- Preserve a verified session during transient auth/network errors; still reject missing/invalid sessions. Align the notification extension's version/build with the parent target.
- Existing navigation, artwork, layout, and design choices are retained. The only added visible copy is a conditional localized preview status (33 catalog languages).

## Regression checks

- `python3 scripts/test-swift-country-catalog.py [optional path to anonymous API response JSON]` — real native model/decoder/cache validation, 250 destinations, all 12 months, currency coverage, preview isolation, malformed/partial/duplicate inputs, and localized status. Tested against both the bundled snapshot and the observed production response.
- `python3 scripts/test-swift-trip-expenses.py`, `python3 scripts/test-swift-page-refresh.py`, `python3 scripts/test-swift-performance.py`, `node scripts/test-app-performance.mjs` — existing suites plus missing-FX regression cases.
- `node scripts/test-country-provider-resilience.mjs` — independent provider timeouts, rejected promises, and successful responses.
- `cd apps/web && ./node_modules/.bin/tsc --noEmit --incremental false` — passed.
- Debug-only launch flag `-TravelAFTestColdOfflineCatalog` exercises the actual bundled fallback without clearing user sessions, expenses, or persistent caches. Disable the flag for normal QA; release builds ignore it. On iPhone 17 (iOS 26.1) and vish (iOS 17.5), verified the populated country list and scores, New Zealand detail including January seasonality, When to Go recommendations, and colored world map under forced cold/offline catalog conditions. Normal launches on both simulators also showed scores without the preview notice. Xcode logged successful remote HTTP 304 cache validation of 250 destinations on vish (3.3 s and 1.25 s) and iPhone 17 (1.5 s); these are individual observations, not performance benchmarks.

This is a targeted repository-wide pass over shared reliability dependencies and high-impact regressions, not an exhaustive test of every app screen or user flow. No backend deployment or user data migration is part of this PR. The bundled preview is not a substitute for a current travel advisory or personalized visa information.
